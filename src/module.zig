const std = @import("std");

const config = @import("config.zig");
const entry = @import("entry.zig");
const util = @import("util.zig");

pub const Module = struct {
    name: []const u8,
    module_dir: []const u8,
    home_entries: std.StringHashMapUnmanaged(void),
    non_home_entries: std.StringHashMapUnmanaged(void),

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        name: []const u8,
        repo: []const u8,
    ) !Module {
        if (!util.exists(io, repo)) {
            return error.PathDoesNotExist;
        }
        const module_dir = try std.fs.path.join(alloc, &.{ repo, name });

        if (!util.exists(io, module_dir)) {
            return error.PathDoesNotExist;
        }

        const home = try std.fs.path.join(alloc, &.{ module_dir, entry.HOME });
        if (!util.exists(io, home)) {
            try std.Io.Dir.cwd().createDirPath(io, home);
        }

        const home_entries = try entry.generateEntrySet(alloc, io, home);

        var entries: std.StringHashMapUnmanaged(void) = .empty;

        var d = try std.Io.Dir.cwd().openDir(io, module_dir, .{ .iterate = true });
        defer d.close(io);

        var it = d.iterate();
        while (try it.next(io)) |e| {
            const path = try std.fs.path.join(alloc, &.{ module_dir, e.name });

            if (std.mem.eql(u8, entry.name(path), entry.HOME)) {
                continue;
            }

            if (util.isFile(io, path)) {
                try entries.put(alloc, try alloc.dupe(u8, e.name), {});
            } else if (util.isDir(io, path)) {
                const dir_entries = try entry.generateEntrySet(alloc, io, path);
                var di = dir_entries.keyIterator();
                while (di.next()) |p| {
                    const joined = try std.fs.path.join(alloc, &.{ e.name, p.* });
                    try entries.put(alloc, joined, {});
                }
            } else {
                util.eprint(io, "ignoring unhandlable path: {s}\n", .{path});
            }
        }

        return .{
            .name = name,
            .module_dir = module_dir,
            .home_entries = home_entries,
            .non_home_entries = entries,
        };
    }

    pub fn contains(self: *const Module, e: *const entry.Entry) bool {
        return switch (e.relative) {
            .home => |p| self.home_entries.contains(p),
            .non_home => |p| self.non_home_entries.contains(p),
        };
    }

    pub fn unlinkAll(self: *const Module, ignore_non_links: bool, ctx: *config.Ctx) !void {
        var hi = self.home_entries.keyIterator();
        while (hi.next()) |p| {
            const e = try self.entryFromRelative(ctx.alloc, &.{ .home = p.* }, ctx);
            try self.unlinkEntry(&e, ignore_non_links, ctx);
        }

        var ni = self.non_home_entries.keyIterator();
        while (ni.next()) |p| {
            const e = try self.entryFromRelative(ctx.alloc, &.{ .non_home = p.* }, ctx);
            try self.unlinkEntry(&e, ignore_non_links, ctx);
        }
    }

    fn unlinkEntry(
        self: *const Module,
        e: *const entry.Entry,
        ignore_non_links: bool,
        ctx: *config.Ctx,
    ) !void {
        _ = self;
        const io = ctx.io;

        if (util.isSymlink(io, e.src)) {
            const target = try std.Io.Dir.cwd().realPathFileAlloc(io, e.src, ctx.alloc);
            if (!std.mem.eql(u8, target, e.dest)) {
                if (ignore_non_links) return;
                return error.BadEntry;
            }
        } else {
            if (ignore_non_links) return;
            return error.BadEntry;
        }

        util.print(io, "deleting symlink: {s}\n\n", .{e.src});
        e.rmSrcFile(ctx) catch |err| {
            if (err == error.InsufficientPrivilege) {
                util.eprint(
                    io,
                    "Error: insufficient privilege to remove symlink '{s}': root permissions required. Skipping...\n",
                    .{e.src},
                );
                return;
            }
            return err;
        };
    }

    pub fn resolvePath(
        self: *const Module,
        alloc: std.mem.Allocator,
        path: []const u8,
        ctx: *config.Ctx,
    ) ![]const u8 {
        _ = self;
        const io = ctx.io;

        const filename = try util.expandTilde(alloc, ctx.canon_home_dir, path);

        const canon_parent = if (std.fs.path.dirname(filename)) |p|
            if (p.len == 0)
                try std.Io.Dir.cwd().realPathFileAlloc(io, "./", alloc)
            else
                try std.Io.Dir.cwd().realPathFileAlloc(io, p, alloc)
        else
            try std.Io.Dir.cwd().realPathFileAlloc(io, "./", alloc);

        return std.fs.path.join(alloc, &.{ canon_parent, std.fs.path.basename(filename) });
    }

    pub fn entryFromDest(
        self: *const Module,
        dest: []const u8,
        ctx: *config.Ctx,
    ) !entry.Entry {
        if (util.stripPrefix(dest, ctx.canon_repo) == null) {
            return error.OutsideRepo;
        }

        const relative = util.stripPrefix(dest, self.module_dir) orelse return error.NotInModule;

        if (util.stripPrefix(relative, entry.HOME)) |stripped| {
            return .{
                .src = try std.fs.path.join(ctx.alloc, &.{ ctx.canon_home_dir, stripped }),
                .relative = .{ .home = stripped },
                .dest = dest,
            };
        }

        return .{
            .src = try std.fmt.allocPrint(ctx.alloc, "/{s}", .{relative}),
            .relative = .{ .non_home = relative },
            .dest = dest,
        };
    }

    pub fn entryFromSrc(
        self: *const Module,
        src: []const u8,
        ctx: *config.Ctx,
    ) !entry.Entry {
        if (util.stripPrefix(src, ctx.canon_repo) != null) {
            return error.InRepo;
        }

        if (util.stripPrefix(src, ctx.canon_home_dir)) |stripped| {
            return .{
                .src = src,
                .relative = .{ .home = stripped },
                .dest = try std.fs.path.join(ctx.alloc, &.{ self.module_dir, entry.HOME, stripped }),
            };
        }

        const stripped = util.stripPrefix(src, "/") orelse src;
        return .{
            .src = src,
            .relative = .{ .non_home = stripped },
            .dest = try std.fs.path.join(ctx.alloc, &.{ self.module_dir, stripped }),
        };
    }

    pub fn entryFromRelative(
        self: *const Module,
        alloc: std.mem.Allocator,
        rel: *const entry.RelativePath,
        ctx: *config.Ctx,
    ) !entry.Entry {
        return switch (rel.*) {
            .home => |p| .{
                .src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, p }),
                .relative = .{ .home = p },
                .dest = try std.fs.path.join(alloc, &.{ self.module_dir, entry.HOME, p }),
            },
            .non_home => |p| .{
                .src = try std.fmt.allocPrint(alloc, "/{s}", .{p}),
                .relative = .{ .non_home = p },
                .dest = try std.fs.path.join(alloc, &.{ self.module_dir, p }),
            },
        };
    }

    pub fn entryFor(self: *const Module, path_str: []const u8, ctx: *config.Ctx) !entry.Entry {
        const path = try self.resolvePath(ctx.alloc, path_str, ctx);

        return self.entryFromDest(path, ctx) catch |err| switch (err) {
            error.OutsideRepo => return self.entryFromSrc(path, ctx),
            else => return err,
        };
    }
};
