const std = @import("std");

const config = @import("config.zig");
const entry = @import("entry.zig");
const module = @import("module.zig");
const util = @import("util.zig");

pub const Profile = struct {
    modules: std.StringHashMapUnmanaged(module.Module),

    active_conf: config.ProfileDesc,
    required_conf: config.ProfileDesc,

    pub fn init(
        active: config.ProfileDesc,
        required: config.ProfileDesc,
        ctx: *config.Ctx,
    ) !Profile {
        const alloc = ctx.alloc;
        const io = ctx.io;
        const cwd = std.Io.Dir.cwd();

        // get modules.
        // any modules that are in the main repo
        // modules mentioned in the config (probably from some other source)
        var modules: std.StringHashMapUnmanaged(module.Module) = .empty;

        var d = try cwd.openDir(io, ctx.canon_repo, .{ .iterate = true });
        defer d.close(io);

        var it = d.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .directory) {
                continue;
            }
            // NOTE: the iterator's name buffer is reused, so copy it (rust got an owned String)
            const name = try alloc.dupe(u8, e.name);
            const m = try module.Module.init(alloc, io, name, ctx.canon_repo);
            try modules.put(alloc, name, m);
        }

        for (ctx.conf.modules) |e| {
            if (e.path) |p| {
                const expanded = try util.expandTilde(alloc, ctx.canon_home_dir, p);
                const canon = try cwd.realPathFileAlloc(io, expanded, alloc);
                const m = try module.Module.init(alloc, io, e.name, canon);
                try modules.put(alloc, e.name, m);
            } else {
                if (!modules.contains(e.name)) {
                    return error.ModuleNotFound;
                }
            }
        }

        for (active.modules) |name| {
            if (!modules.contains(name)) {
                return error.ActiveModuleNotFound;
            }
        }
        for (required.modules) |name| {
            if (!modules.contains(name)) {
                return error.RequiredModuleNotFound;
            }
        }

        return .{
            .modules = modules,
            .active_conf = active,
            .required_conf = required,
        };
    }

    /// creates new symlinks for any entry that does not have a symlink
    pub fn sync(self: *Profile, force: bool, ctx: *config.Ctx) !void {
        const alloc = ctx.alloc;
        const io = ctx.io;

        // Rust did a HashSet difference, which also deduplicates the active list.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (self.active_conf.modules) |name| {
            if (containsStr(self.required_conf.modules, name)) {
                continue;
            }
            if (seen.contains(name)) {
                continue;
            }
            try seen.put(alloc, name, {});

            const m = self.modules.getPtr(name).?;
            try m.unlinkAll(force, ctx);
        }

        var synced: std.StringHashMapUnmanaged(void) = .empty;

        var i: usize = self.required_conf.modules.len;
        while (i > 0) {
            i -= 1;
            const name = self.required_conf.modules[i];
            const m = self.modules.getPtr(name).?;

            var hi = m.home_entries.keyIterator();
            while (hi.next()) |p| {
                const e = try m.entryFromRelative(alloc, &.{ .home = p.* }, ctx);
                try self.syncOne(&e, force, &synced, ctx);
            }

            var ni = m.non_home_entries.keyIterator();
            while (ni.next()) |p| {
                const e = try m.entryFromRelative(alloc, &.{ .non_home = p.* }, ctx);
                try self.syncOne(&e, force, &synced, ctx);
            }
        }

        const bytes = try self.required_conf.write(alloc);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ctx.profile_file, .data = bytes });
    }

    fn syncOne(
        self: *Profile,
        e: *const entry.Entry,
        force: bool,
        synced: *std.StringHashMapUnmanaged(void),
        ctx: *config.Ctx,
    ) !void {
        // ignore if already synced by a module with higher precedence
        if (synced.contains(e.src)) {
            return;
        }
        try synced.put(ctx.alloc, e.src, {});

        self.syncEntry(e, force, ctx) catch |err| {
            if (err == error.InsufficientPrivilege) {
                util.eprint(
                    ctx.io,
                    "Error: insufficient privilege for '{s}': root permissions required. Skipping...\n",
                    .{e.src},
                );
            } else {
                util.eprint(ctx.io, "Error syncing '{s}': {s}. Skipping...\n", .{ e.src, @errorName(err) });
            }
        };
    }

    fn syncEntry(self: *Profile, e: *const entry.Entry, force: bool, ctx: *config.Ctx) !void {
        _ = self;
        const alloc = ctx.alloc;
        const io = ctx.io;
        const cwd = std.Io.Dir.cwd();

        if (util.isSymlink(io, e.src)) {
            if (cwd.realPathFileAlloc(io, e.src, alloc)) |target| {
                if (std.mem.eql(u8, target, e.dest)) {
                    return;
                }
            } else |_| {}
        }

        if (std.fs.path.dirname(e.src)) |parent| {
            if (!util.exists(io, parent)) {
                const priv: ?entry.Privilege = if (try e.needsPriv(ctx)) try ctx.escalatePrivileges() else null;
                defer if (priv) |x| x.deinit();
                try cwd.createDirPath(io, parent);
            }
        }

        if (!util.exists(io, e.src) and !util.isSymlink(io, e.src)) {
            util.print(io, "creating symlink\n  src: {s}\n  dst: {s}\n", .{ e.src, e.dest });
            try e.symlinkToSrc(ctx);
            return;
        }

        util.print(io, "creating symlink\n  src: {s}\n  dst: {s}\n", .{ e.src, e.dest });

        if (!force) {
            return error.FileAlreadyExists;
        }

        util.print(io, "moving contents to dump\n  src: {s}\n  dump: {s}\n", .{ e.src, ctx.dump_dir });

        try e.dump(ctx);
        util.print(io, "\n", .{});
    }

    // NOTE: rust's validate() did not take any context; zig's fs api needs io.
    pub fn validateEntries(self: *Profile, ctx: *config.Ctx) !void {
        const io = ctx.io;
        const alloc = ctx.alloc;

        const home = "home";
        var dirs: std.StringHashMapUnmanaged([]const u8) = .empty;

        var mi = self.modules.iterator();
        while (mi.next()) |kv| {
            const m = kv.value_ptr;

            var hi = m.home_entries.keyIterator();
            while (hi.next()) |p| {
                // NOTE: rust checked the cwd-relative path here, which almost
                // never matched. check where the entry actually lives.
                const real = try std.fs.path.join(alloc, &.{ m.module_dir, home, p.* });
                if (util.isDir(io, real)) {
                    const full = try std.fs.path.join(alloc, &.{ home, p.* });
                    try dirs.put(alloc, full, m.name);
                }
            }

            var ni = m.non_home_entries.keyIterator();
            while (ni.next()) |p| {
                const real = try std.fs.path.join(alloc, &.{ m.module_dir, p.* });
                if (util.isDir(io, real)) {
                    try dirs.put(alloc, p.*, m.name);
                }
            }
        }

        var mi2 = self.modules.iterator();
        while (mi2.next()) |kv| {
            const m = kv.value_ptr;

            var hi = m.home_entries.keyIterator();
            while (hi.next()) |p| {
                var path: []const u8 = try std.fs.path.join(alloc, &.{ home, p.* });
                while (std.fs.path.dirname(path)) |parent| {
                    path = parent;
                    if (dirs.get(path)) |other| {
                        util.eprint(io, "path {s} from module {s} contains {s} from module {s}\n", .{
                            path, other, p.*, m.name,
                        });
                        return error.PathConflict;
                    }
                }
            }

            var ni = m.non_home_entries.keyIterator();
            while (ni.next()) |p| {
                var path: []const u8 = p.*;
                while (std.fs.path.dirname(path)) |parent| {
                    path = parent;
                    if (dirs.get(path)) |other| {
                        util.eprint(io, "path {s} from module {s} contains {s} from module {s}\n", .{
                            path, other, p.*, m.name,
                        });
                        return error.PathConflict;
                    }
                }
            }
        }
    }

    pub fn add(self: *Profile, src: []const u8, ctx: *config.Ctx, dest: []const u8) !void {
        const alloc = ctx.alloc;
        const io = ctx.io;

        const pos = indexOfStr(self.active_conf.modules, dest) orelse return error.ModuleNotActive;
        const dest_module = self.modules.getPtr(dest).?;

        const resolved = try dest_module.resolvePath(alloc, src, ctx);
        const e = dest_module.entryFromSrc(resolved, ctx) catch |err| switch (err) {
            error.InRepo => {
                util.print(io, "the path {s} is already in the repo.\n", .{src});
                return;
            },
            else => return err,
        };

        // give error when trying to add something to a module but other module already has the thing (only if other has higher precedence)
        for (self.active_conf.modules[pos + 1 ..]) |name| {
            const m = self.modules.getPtr(name).?;
            if (m.home_entries.contains(e.relative.path()) or
                m.non_home_entries.contains(e.relative.path()))
            {
                util.eprint(
                    io,
                    "path '{s}' is already in module '{s}' which has higher precedence than destination module '{s}'\n",
                    .{ src, m.name, dest },
                );
                return error.AlreadyInHigherPrecedence;
            }
        }

        var p: []const u8 = dest_module.module_dir;
        const rel = try e.relative.relative(alloc);
        if (std.fs.path.dirname(rel)) |parent| {
            var it = std.mem.tokenizeScalar(u8, parent, '/');
            while (it.next()) |c| {
                p = try std.fs.path.join(alloc, &.{ p, c });
                const stub = try std.fs.path.join(alloc, &.{ p, entry.STUB });
                if (util.exists(io, stub)) {
                    util.eprint(
                        io,
                        "path is already in a directory managed by configma\n  src: {s}\n  dir: {s}\n\n",
                        .{ src, stub },
                    );
                    return error.PathAlreadyManaged;
                }
            }
        }

        if (dest_module.contains(&e)) {
            util.print(io, "path is already maintained by configma: {s}\n\n", .{src});
            return;
        }

        util.print(io, "moving path\n  src: {s}\n  dst: {s}\n\n", .{ e.src, e.dest });

        try e.add(ctx);

        const dm = self.modules.getPtr(dest).?;
        switch (e.relative) {
            .home => |pp| _ = try dm.home_entries.put(alloc, pp, {}),
            .non_home => |pp| _ = try dm.non_home_entries.put(alloc, pp, {}),
        }
    }

    pub fn removeFromActive(self: *Profile, src: []const u8, ctx: *config.Ctx) !void {
        var pos: ?usize = null;
        var i = self.active_conf.modules.len;
        while (i > 0) {
            i -= 1;
            const m = self.modules.getPtr(self.active_conf.modules[i]).?;
            const e = try m.entryFor(src, ctx);
            if (m.contains(&e)) {
                pos = i;
                break;
            }
        }
        const found = pos orelse return error.NoActiveModuleContains;

        const m = self.modules.getPtr(self.active_conf.modules[found]).?;
        const e = try m.entryFor(src, ctx);
        try self.removeEntry(&e, ctx, m);

        const m2 = self.modules.getPtr(self.active_conf.modules[found]).?;
        switch (e.relative) {
            .home => |p| _ = m2.home_entries.remove(p),
            .non_home => |p| _ = m2.non_home_entries.remove(p),
        }

        try self.syncActive(src, ctx);
    }

    // find module using whatever user picked
    // move file from module repo to dump
    // delete entry from module in memory (just for consistency)
    // check if any other module has the same entry
    // either simlink the other module's entry, or restore entry from dump to the required location
    pub fn remove(self: *Profile, src: []const u8, ctx: *config.Ctx, name: []const u8) !void {
        if (indexOfStr(self.active_conf.modules, name) == null) {
            return error.ModuleNotActive;
        }
        const m = self.modules.getPtr(name).?;

        const e = try m.entryFor(src, ctx);
        try self.removeEntry(&e, ctx, m);

        const m2 = self.modules.getPtr(name).?;
        switch (e.relative) {
            .home => |p| _ = m2.home_entries.remove(p),
            .non_home => |p| _ = m2.non_home_entries.remove(p),
        }

        try self.syncActive(src, ctx);
    }

    fn syncActive(self: *Profile, src: []const u8, ctx: *config.Ctx) !void {
        var i = self.active_conf.modules.len;
        while (i > 0) {
            i -= 1;
            const m = self.modules.getPtr(self.active_conf.modules[i]).?;
            const e = try m.entryFor(src, ctx);
            if (m.contains(&e)) {
                try self.syncEntry(&e, true, ctx);
                return;
            }
        }
    }

    fn removeEntry(self: *Profile, e: *const entry.Entry, ctx: *config.Ctx, m: *module.Module) !void {
        _ = self;
        const io = ctx.io;
        const alloc = ctx.alloc;

        if (!m.contains(e)) {
            util.eprint(io, "file '{s}' not in module '{s}'\n", .{ e.src, m.name });
            return error.FileNotInModule;
        }

        util.print(io, "restoring path\n  src: {s}\n  dst: {s}\n\n", .{ e.src, e.dest });

        try e.remove(ctx);

        // remove empty parent dirs
        var parent = try e.relative.relative(alloc);
        while (std.fs.path.dirname(parent)) |d| {
            parent = d;
            if (parent.len == 0) break;

            const p = try std.fs.path.join(alloc, &.{ m.module_dir, parent });

            var dir = try std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true });
            var it = dir.iterate();
            var count: usize = 0;
            while (try it.next(io)) |_| count += 1;
            dir.close(io);

            if (count == 0) {
                try std.Io.Dir.cwd().deleteDir(io, p);
            } else {
                break;
            }
        }
    }
};

fn containsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn indexOfStr(haystack: []const []const u8, needle: []const u8) ?usize {
    for (haystack, 0..) |item, i| {
        if (std.mem.eql(u8, item, needle)) return i;
    }
    return null;
}
