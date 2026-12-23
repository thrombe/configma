const std = @import("std");
const builtin = @import("builtin");

const util = @import("util.zig");
const entry = @import("entry.zig");

// NOTE: the original rust config used serde + toml. the zig rewrite uses ZON
// (std.zon), which fits the project and needs no external parser.
pub const Config = struct {
    repo: []const u8,
    default_module: ?[]const u8 = null,
    profiles: []const ProfileDesc = &.{},
    modules: []const ModuleDesc = &.{},

    pub fn parse(alloc: std.mem.Allocator, source: []const u8) !Config {
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        return std.zon.parse.fromSlice(Config, .{
            .gpa = alloc,
            .arena = alloc,
            .source = try alloc.dupeSentinel(u8, source, 0),
            .diagnostics = &diagnostics,
        }) catch |err| switch (err) {
            error.ParseZon => {
                // NOTE: the test runner treats err-level logs as failures, even
                // for tests that intentionally feed invalid input.
                if (!builtin.is_test) diagnostics.log("config.zon");
                return err;
            },
            else => return err,
        };
    }
};

pub const ProfileDesc = struct {
    name: []const u8,
    modules: []const []const u8 = &.{},

    pub fn parse(alloc: std.mem.Allocator, source: []const u8) !ProfileDesc {
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        return std.zon.parse.fromSlice(ProfileDesc, .{
            .gpa = alloc,
            .arena = alloc,
            .source = try alloc.dupeSentinel(u8, source, 0),
            .diagnostics = &diagnostics,
        }) catch |err| switch (err) {
            error.ParseZon => {
                if (!builtin.is_test) diagnostics.log("profile.active.zon");
                return err;
            },
            else => return err,
        };
    }

    pub fn write(self: ProfileDesc, alloc: std.mem.Allocator) ![]const u8 {
        var buf: std.Io.Writer.Allocating = .init(alloc);
        try std.zon.stringify.serialize(self, .{ .whitespace = true }, &buf.writer);
        return buf.written();
    }
};

pub const ModuleDesc = struct {
    name: []const u8,
    path: ?[]const u8 = null,
};

pub const User = struct {
    name: []const u8,
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
    home: []const u8,

    pub fn byName(alloc: std.mem.Allocator, name: []const u8) !User {
        const name_z = try alloc.dupeSentinel(u8, name, 0);
        const pw = std.c.getpwnam(name_z.ptr) orelse return error.UserNotFound;
        return .{
            .name = try alloc.dupe(u8, std.mem.span(pw.name orelse return error.UserNotFound)),
            .uid = pw.uid,
            .gid = pw.gid,
            .home = try alloc.dupe(u8, std.mem.span(pw.dir orelse return error.UserNotFound)),
        };
    }
};

pub const Ctx = struct {
    alloc: std.mem.Allocator,
    io: std.Io,

    non_root_user: User,
    root_user: ?User,

    home_dir: []const u8,
    canon_home_dir: []const u8,

    conf: Config,
    config_dir: []const u8,
    dump_dir: []const u8,
    profile_file: []const u8,

    repo: []const u8,
    canon_repo: []const u8,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        config_dir_arg: ?[]const u8,
        root_user: ?User,
        non_root_user: User,
    ) !Ctx {
        const home_dir = non_root_user.home;

        const config_dir: []const u8 = blk: {
            const default = try std.fs.path.join(alloc, &.{ home_dir, ".config/configma" });

            if (config_dir_arg == null and !util.exists(io, default)) {
                try std.Io.Dir.cwd().createDir(io, default, @fromBackingInt(@intCast(0o755)));
            }

            if (config_dir_arg) |p| {
                const expanded = try util.expandTilde(alloc, home_dir, p);
                break :blk try std.Io.Dir.cwd().realPathFileAlloc(io, expanded, alloc);
            }
            break :blk default;
        };

        const config_file_path = try std.fs.path.join(alloc, &.{ config_dir, "config.zon" });
        if (!util.exists(io, config_file_path)) {
            return error.ConfigNotFound;
        }
        const contents = try std.Io.Dir.cwd().readFileAlloc(io, config_file_path, alloc, .unlimited);
        const conf = try Config.parse(alloc, contents);

        const repo = try util.expandTilde(alloc, home_dir, conf.repo);

        const now = std.Io.Timestamp.now(io, .real);
        const millis = @divTrunc(now.nanoseconds, std.time.ns_per_ms);
        const dump_dir = try std.fmt.allocPrint(alloc, "{s}/dumps/{d}", .{ config_dir, millis });

        const profile_file = try std.fs.path.join(alloc, &.{ config_dir, "profile.active.zon" });

        return .{
            .alloc = alloc,
            .io = io,
            .non_root_user = non_root_user,
            .root_user = root_user,
            .home_dir = home_dir,
            .canon_home_dir = try std.Io.Dir.cwd().realPathFileAlloc(io, home_dir, alloc),
            .conf = conf,
            .config_dir = config_dir,
            .dump_dir = dump_dir,
            .profile_file = profile_file,
            .repo = repo,
            .canon_repo = try std.Io.Dir.cwd().realPathFileAlloc(io, repo, alloc),
        };
    }

    pub fn escalatePrivileges(self: *Ctx) !entry.Privilege {
        const root = self.root_user orelse return error.InsufficientPrivilege;
        try util.setEgid(root.gid);
        try util.setEuid(root.uid);
        return .{ .ctx = self };
    }
};
