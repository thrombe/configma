const std = @import("std");
const builtin = @import("builtin");

pub const Allocator = std.mem.Allocator;

// NOTE: small helpers shared by the modules. kept here so the translation of the
// original files stays close to their rust structure.

/// print to stdout (mirrors rust's println!)
pub fn print(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    // NOTE: `zig test --listen=-` uses stdout for its protocol with the build
    // runner. writing raw output there corrupts the stream and deadlocks the
    // build, so during tests everything goes to stderr instead.
    if (builtin.is_test) {
        std.debug.print(fmt, args);
        return;
    }

    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.flush() catch {};
}

/// print to stderr (mirrors rust's eprintln!)
pub fn eprint(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.flush() catch {};
}

/// mirrors `Path::exists()` (any error means "not there")
pub fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// mirrors `Path::is_dir()` (follows symlinks)
pub fn isDir(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

/// mirrors `Path::is_file()` (follows symlinks)
pub fn isFile(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// mirrors `Path::is_symlink()`
pub fn isSymlink(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
}

/// the bits of stat(2) that std's high level api does not expose
pub const Stat = struct {
    dev: u64,
    uid: u32,
};

pub fn stat(alloc: Allocator, path: []const u8) !Stat {
    const path_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_z);

    var stx: std.os.linux.Statx = undefined;
    const rc = std.c.statx(std.posix.AT.FDCWD, path_z.ptr, 0, std.os.linux.STATX.BASIC_STATS, &stx);
    switch (std.c.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        else => return error.StatFailed,
    }

    return .{
        // only ever compared for equality, so a consistent encoding is enough
        .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor,
        .uid = stx.uid,
    };
}

pub fn setEuid(uid: std.posix.uid_t) !void {
    if (std.c.seteuid(uid) != 0) return error.SetEuidFailed;
}

pub fn setEgid(gid: std.posix.gid_t) !void {
    if (std.c.setegid(gid) != 0) return error.SetEgidFailed;
}

/// mirrors shellexpand::tilde_with_context: expands a leading `~`
pub fn expandTilde(alloc: Allocator, home: []const u8, path: []const u8) ![]const u8 {
    if (path.len == 0 or path[0] != '~') return path;
    if (path.len == 1) return home;
    if (path[1] != '/') return path; // `~user` is not supported
    return std.fs.path.join(alloc, &.{ home, path[2..] });
}

/// mirrors `Path::strip_prefix` (component aware enough for our use)
pub fn stripPrefix(path: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    if (path.len == prefix.len) return "";
    if (prefix.len == 0) return path;

    var rest = path[prefix.len..];
    if (prefix[prefix.len - 1] != '/' and (rest.len == 0 or rest[0] != '/')) return null;
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    return rest;
}

pub fn readLinkAlloc(alloc: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().readLink(io, path, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

/// recursive copy of the *contents* of `from` into `to`
/// (mirrors fs_extra::dir::copy with content_only(true))
pub fn copyDirContents(
    alloc: Allocator,
    io: std.Io,
    from: []const u8,
    to: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, to);

    var from_dir = try cwd.openDir(io, from, .{ .iterate = true });
    defer from_dir.close(io);

    var walker = try from_dir.walk(alloc);
    defer walker.deinit();

    while (try walker.next(io)) |e| {
        const src = try std.fs.path.join(alloc, &.{ from, e.path });
        const dst = try std.fs.path.join(alloc, &.{ to, e.path });

        switch (e.kind) {
            .directory => try cwd.createDirPath(io, dst),
            .file => try cwd.copyFile(src, cwd, dst, io, .{
                .make_path = true,
                .replace = true,
            }),
            .sym_link => {
                const target = try readLinkAlloc(alloc, io, src);
                try cwd.symLink(io, target, dst, .{});
            },
            else => {},
        }
    }
}
