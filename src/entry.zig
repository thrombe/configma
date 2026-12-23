const std = @import("std");

const config = @import("config.zig");
const util = @import("util.zig");

pub const STUB = ".configma.stub";
pub const HOME = "home";

/// guard that drops effective privileges when it goes out of scope.
pub const Privilege = struct {
    ctx: *config.Ctx,

    pub fn deinit(self: Privilege) void {
        util.setEgid(self.ctx.non_root_user.gid) catch @panic("could not drop privileges");
        util.setEuid(self.ctx.non_root_user.uid) catch @panic("could not drop privileges");
    }
};

pub const RelativePath = union(enum) {
    home: []const u8,
    non_home: []const u8,

    pub fn relative(self: RelativePath, alloc: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .home => |p| try std.fs.path.join(alloc, &.{ HOME, p }),
            .non_home => |p| p,
        };
    }

    pub fn path(self: RelativePath) []const u8 {
        return switch (self) {
            .home => |p| p,
            .non_home => |p| p,
        };
    }
};

pub const Entry = struct {
    src: []const u8,
    relative: RelativePath,
    dest: []const u8,

    pub fn getPriv(self: *const Entry, ctx: *config.Ctx) !?Privilege {
        if (try self.needsPriv(ctx)) {
            return try ctx.escalatePrivileges();
        }
        return null;
    }

    pub fn needsPriv(self: *const Entry, ctx: *config.Ctx) !bool {
        switch (self.relative) {
            .home => return false,
            .non_home => {},
        }

        // if the parent of the file/dir is root - then escalate privileges
        var it: []const u8 = self.src;
        while (std.fs.path.dirname(it)) |parent| {
            it = parent;
            if (util.exists(ctx.io, it)) {
                const st = try util.stat(ctx.alloc, it);
                return st.uid == 0;
            }
        }
        return error.SomeAncestorMustExist;
    }

    pub fn dump(self: *const Entry, ctx: *config.Ctx) !void {
        const alloc = ctx.alloc;
        const io = ctx.io;
        const cwd = std.Io.Dir.cwd();

        const relative = try self.relative.relative(alloc);
        const dump_to = try std.fs.path.join(alloc, &.{ ctx.dump_dir, relative });
        try cwd.createDirPath(io, std.fs.path.dirname(dump_to).?);

        const src_meta = try util.stat(alloc, std.fs.path.dirname(self.src).?);
        const dest_meta = try util.stat(alloc, std.fs.path.dirname(dump_to).?);
        const same_dev = src_meta.dev == dest_meta.dev;
        const needs_priv = try self.needsPriv(ctx);

        if (util.isFile(io, self.src) or util.isSymlink(io, self.src)) {
            if (util.isSymlink(io, self.src)) {
                const to = try util.readLinkAlloc(alloc, io, self.src);
                try cwd.symLink(io, to, dump_to, .{});

                const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
                defer if (p) |x| x.deinit();
                try cwd.deleteFile(io, self.src);
            } else if (same_dev and !needs_priv) {
                try cwd.rename(self.src, cwd, dump_to, io);
            } else {
                // needs read perms on src
                cwd.copyFile(self.src, cwd, dump_to, io, .{
                    .make_path = true,
                    .replace = true,
                }) catch |err| {
                    if (util.exists(io, dump_to)) cwd.deleteFile(io, dump_to) catch {};
                    return err;
                };

                const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
                defer if (p) |x| x.deinit();
                try cwd.deleteFile(io, self.src);
            }
        } else if (util.isDir(io, self.src)) {
            if (same_dev and !needs_priv) {
                try cwd.rename(self.src, cwd, dump_to, io);
            } else {
                // needs read perms on src
                util.copyDirContents(alloc, io, self.src, dump_to) catch |err| {
                    if (util.exists(io, dump_to)) cwd.deleteTree(io, dump_to) catch {};
                    return err;
                };

                const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
                defer if (p) |x| x.deinit();
                try cwd.deleteTree(io, self.src);
            }
        } else {
            return error.UnhandledFileType;
        }

        const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
        defer if (p) |x| x.deinit();
        try cwd.symLink(io, self.dest, self.src, .{});
    }

    pub fn add(self: *const Entry, ctx: *config.Ctx) !void {
        const alloc = ctx.alloc;
        const io = ctx.io;
        const cwd = std.Io.Dir.cwd();

        try cwd.createDirPath(io, std.fs.path.dirname(self.dest).?);

        const src_meta = try util.stat(alloc, std.fs.path.dirname(self.src).?);
        const dest_meta = try util.stat(alloc, std.fs.path.dirname(self.dest).?);
        const same_dev = src_meta.dev == dest_meta.dev;
        const needs_priv = try self.needsPriv(ctx);

        if (util.isFile(io, self.src)) {
            if (same_dev and !needs_priv) {
                try cwd.rename(self.src, cwd, self.dest, io);
            } else {
                // needs read perms on src
                cwd.copyFile(self.src, cwd, self.dest, io, .{
                    .make_path = true,
                    .replace = true,
                }) catch |err| {
                    if (util.exists(io, self.dest)) cwd.deleteFile(io, self.dest) catch {};
                    return err;
                };

                const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
                defer if (p) |x| x.deinit();
                try cwd.deleteFile(io, self.src);
            }
        } else if (util.isDir(io, self.src)) {
            if (same_dev and !needs_priv) {
                try cwd.rename(self.src, cwd, self.dest, io);
            } else {
                // needs read perms on src
                util.copyDirContents(alloc, io, self.src, self.dest) catch |err| {
                    if (util.exists(io, self.dest)) cwd.deleteTree(io, self.dest) catch {};
                    return err;
                };

                const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
                defer if (p) |x| x.deinit();
                try cwd.deleteTree(io, self.src);
            }

            const stub = try std.fs.path.join(alloc, &.{ self.dest, STUB });
            var f = try cwd.createFile(io, stub, .{ .truncate = true });
            f.close(io);
        } else {
            return error.UnhandledFileType;
        }

        const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
        defer if (p) |x| x.deinit();
        try cwd.symLink(io, self.dest, self.src, .{});
    }

    pub fn remove(self: *const Entry, ctx: *config.Ctx) !void {
        const alloc = ctx.alloc;
        const io = ctx.io;
        const cwd = std.Io.Dir.cwd();

        const src_meta = try util.stat(alloc, std.fs.path.dirname(self.src).?);
        const dest_meta = try util.stat(alloc, std.fs.path.dirname(self.dest).?);
        const same_dev = src_meta.dev == dest_meta.dev;
        const needs_priv = try self.needsPriv(ctx);

        {
            const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
            defer if (p) |x| x.deinit();
            try cwd.deleteFile(io, self.src);
        }

        if (util.isDir(io, self.dest)) {
            const stub = try std.fs.path.join(alloc, &.{ self.dest, STUB });
            try cwd.deleteFile(io, stub);

            if (same_dev and !needs_priv) {
                try cwd.rename(self.dest, cwd, self.src, io);
            } else {
                {
                    const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
                    defer if (p) |x| x.deinit();

                    try cwd.createDirPath(io, self.src);
                    util.copyDirContents(alloc, io, self.dest, self.src) catch |err| {
                        if (util.exists(io, self.src)) {
                            cwd.deleteTree(io, self.src) catch {};
                        }
                        cwd.symLink(io, self.dest, self.src, .{}) catch {};
                        return err;
                    };
                }

                try cwd.deleteTree(io, self.dest);
            }
        } else if (util.isFile(io, self.dest)) {
            if (same_dev and !needs_priv) {
                try cwd.rename(self.dest, cwd, self.src, io);
            } else {
                {
                    const p: ?Privilege = if (needs_priv) try ctx.escalatePrivileges() else null;
                    defer if (p) |x| x.deinit();

                    cwd.copyFile(self.dest, cwd, self.src, io, .{
                        .make_path = true,
                        .replace = true,
                    }) catch |err| {
                        if (util.exists(io, self.src)) {
                            cwd.deleteFile(io, self.src) catch {};
                        }
                        cwd.symLink(io, self.dest, self.src, .{}) catch {};
                        return err;
                    };
                }

                try cwd.deleteFile(io, self.dest);
            }
        } else {
            return error.UnhandledFileType;
        }
    }

    pub fn rmSrcFile(self: *const Entry, ctx: *config.Ctx) !void {
        const p = try self.getPriv(ctx);
        defer if (p) |x| x.deinit();

        try std.Io.Dir.cwd().deleteFile(ctx.io, self.src);
    }

    pub fn symlinkToSrc(self: *const Entry, ctx: *config.Ctx) !void {
        const p = try self.getPriv(ctx);
        defer if (p) |x| x.deinit();

        try std.Io.Dir.cwd().symLink(ctx.io, self.dest, self.src, .{});
    }
};

pub fn generateEntrySet(
    alloc: std.mem.Allocator,
    io: std.Io,
    parent_dir: []const u8,
) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;

    var dir_buff: std.ArrayList([]const u8) = .empty;
    defer dir_buff.deinit(alloc);
    var dir_buff_iter: std.ArrayList([]const u8) = .empty;
    defer dir_buff_iter.deinit(alloc);
    try dir_buff_iter.append(alloc, parent_dir);

    while (dir_buff_iter.items.len > 0) {
        for (dir_buff_iter.items) |dir| {
            var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
            defer d.close(io);

            var it = d.iterate();
            while (try it.next(io)) |e| {
                const p = try std.fs.path.join(alloc, &.{ dir, e.name });
                const rel_path = util.stripPrefix(p, parent_dir) orelse p;

                switch (e.kind) {
                    .file => try set.put(alloc, rel_path, {}),
                    .directory => {
                        const stub = try std.fs.path.join(alloc, &.{ p, STUB });
                        if (util.exists(io, stub)) {
                            try set.put(alloc, rel_path, {});
                        } else {
                            try dir_buff.append(alloc, p);
                        }
                    },
                    .sym_link => {
                        util.eprint(io, "Warning: ignoring symlink: {s}\n\n", .{p});
                    },
                    else => {
                        util.eprint(io, "ignoring path: {s}\n\n", .{p});
                    },
                }
            }
        }

        dir_buff_iter.clearRetainingCapacity();
        const tmp = dir_buff;
        dir_buff = dir_buff_iter;
        dir_buff_iter = tmp;
    }

    return set;
}

/// convenience from rust: `path.name()` (file name of a path)
pub fn name(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}
