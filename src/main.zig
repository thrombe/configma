const std = @import("std");
const utils = @import("utils");

const autostart = @import("autostart.zig");
const config = @import("config.zig");
const flake = @import("flake.zig");
const profile_mod = @import("profile.zig");
const util = @import("util.zig");

pub const Error = error{
    InsufficientPrivilege,
};

pub fn isInsufficientPrivilege(err: anyerror) bool {
    return err == error.InsufficientPrivilege;
}

// TODO: edit readme to remove stuff about a single file + other stuff
pub const Cli = struct {
    /// Specify a custom config directory
    config_dir: ?[]const u8 = null,

    command: Command,

    pub const options = .{
        .config_dir = .{ .sh = 'c' },
        .command = .{ .inlined = true },
    };

    pub const Parser = utils.CliParser(@This());
};

pub const Command = union(enum) {
    /// Add entry to module
    add: struct {
        src: []const []const u8,
        module: ?[]const u8 = null,

        pub const description = "Add entry to module";

        pub const options = .{
            .src = .{ .positional = true },
            .module = .{ .sh = 'm' },
        };
    },

    /// Remove entry from module
    remove: struct {
        src: []const []const u8,

        // specify module to remove the entry from
        module: ?[]const u8 = null,

        // remove entry from the active module with highest precedence
        active: bool = false,

        // remove entry from default module
        default: bool = false,
        // TODO: choose module with fzf
        // choose: bool = true,

        pub const description = "Remove entry from module";

        pub const options = .{
            .src = .{ .positional = true },
            .module = .{ .sh = 'm' },
            .active = .{ .sh = 'a' },
            .default = .{ .sh = 'd' },
        };
    },

    /// Create a new profile
    @"new-profile": struct {
        /// Name of the new profile
        name: []const u8,

        pub const description = "Create a new profile";

        pub const options = .{
            .name = .{ .positional = true },
        };
    },

    /// Switch to a different profile
    @"switch-profile": struct {
        name: []const u8,

        /// overwrite files
        force: bool = false,

        pub const description = "Switch to a different profile";

        pub const options = .{
            .name = .{ .positional = true },
            .force = .{ .sh = 'f' },
        };
    },

    /// Check and apply the config (if edited)
    sync: struct {
        /// overwrite files
        force: bool = false,

        pub const description = "Check and apply the config (if edited)";

        pub const options = .{
            .force = .{ .sh = 'f' },
        };
    },

    /// Manage nix flake inputs
    flake: struct {
        command: flake.FlakeCommand,

        pub const description = "Manage nix flake inputs";

        pub const options = .{
            .command = .{ .inlined = true },
        };
    },

    /// Manage session autostart entries
    autostart: struct {
        command: autostart.AutostartCommand,

        pub const description = "Manage session autostart entries";

        pub const options = .{
            .command = .{ .inlined = true },
        };
    },
};

fn containsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn findProfile(profiles: []const config.ProfileDesc, name: []const u8) ?config.ProfileDesc {
    for (profiles) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

fn writeProfileFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, prof: config.ProfileDesc) !void {
    const bytes = try prof.write(alloc);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        // expected failures get a short message instead of a zig error trace
        util.eprint(init.io, "error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;

    var root_user: ?config.User = null;
    const non_root_user: config.User = if (std.c.geteuid() == 0) blk: {
        const non_root_name = env.get("SUDO_USER") orelse return error.SudoUserNotSet;
        const non_root = try config.User.byName(alloc, non_root_name);

        const root = try config.User.byName(alloc, env.get("USER") orelse return error.UserNotSet);

        // drop effective privileges until required
        try util.setEgid(non_root.gid);
        try util.setEuid(non_root.uid);

        root_user = root;
        break :blk non_root;
    } else blk: {
        break :blk try config.User.byName(alloc, env.get("USER") orelse return error.UserNotSet);
    };

    var pargs = try utils.CliArgs.init(alloc, init.minimal.args);
    defer pargs.deinit();

    if (try Cli.Parser.handleCompletionRequest(alloc, io, pargs.args, .{
        .show_long_when_empty = true,
        .show_short_when_empty = true,
        .show_long_when_single_dash = true,
        .show_inlined_as_options = true,
        .show_type_in_description = true,
    })) return;

    var parser = Cli.Parser.init();
    const args_it = Cli.Parser.ArgsIterator.from(pargs.args);
    const cli = parser.parse_leaky(alloc, args_it) catch |err| switch (err) {
        error.HelpRequested => {
            // print help to stdout (the parser's print_help logs to stderr)
            var buf: [4096]u8 = undefined;
            var w = std.Io.File.stdout().writer(io, &buf);
            parser.print_help_to(&w.interface) catch {};
            w.flush() catch {};
            return;
        },
        else => {
            parser.print_help(alloc, err) catch {};
            std.process.exit(1);
        },
    };

    var ctx = try config.Ctx.init(alloc, io, cli.config_dir, root_user, non_root_user);

    if (cli.command == .flake) {
        return flake.run(&ctx, cli.command.flake.command);
    }

    if (cli.command == .autostart) {
        autostart.run(&ctx, env, cli.command.autostart.command) catch |err| {
            util.eprint(io, "autostart: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        return;
    }

    if (!util.exists(io, ctx.profile_file)) {
        switch (cli.command) {
            .@"new-profile" => |c| {
                const dir = try std.fs.path.join(alloc, &.{ ctx.repo, c.name });
                try std.Io.Dir.cwd().createDir(io, dir, @fromBackingInt(@intCast(0o755)));

                const prof = config.ProfileDesc{ .name = c.name, .modules = &.{} };
                try writeProfileFile(alloc, io, ctx.profile_file, prof);
                return;
            },
            .@"switch-profile" => |c| {
                if (findProfile(ctx.conf.profiles, c.name) == null) {
                    util.eprint(io, "profile with name: '{s}' does not exist.\n", .{c.name});
                    return error.ProfileNotFound;
                }
                const prof = config.ProfileDesc{ .name = c.name, .modules = &.{} };
                try writeProfileFile(alloc, io, ctx.profile_file, prof);
            },
            else => {
                util.eprint(io, "Set a profile with switch-profile.\n", .{});
                return error.NoProfileSet;
            },
        }
    }

    const active_str = try std.Io.Dir.cwd().readFileAlloc(io, ctx.profile_file, alloc, .unlimited);
    const active_conf = try config.ProfileDesc.parse(alloc, active_str);

    var prof = switch (cli.command) {
        .@"switch-profile" => |c| blk: {
            const required = findProfile(ctx.conf.profiles, c.name) orelse {
                util.eprint(io, "profile with name: '{s}' not found in configs.\n", .{active_conf.name});
                return error.ProfileNotFound;
            };
            break :blk try profile_mod.Profile.init(active_conf, required, &ctx);
        },

        .add, .remove, .@"new-profile", .sync => blk: {
            const required = findProfile(ctx.conf.profiles, active_conf.name) orelse {
                util.eprint(io, "profile with name: '{s}' not found in configs.\n", .{active_conf.name});
                return error.ProfileNotFound;
            };
            break :blk try profile_mod.Profile.init(active_conf, required, &ctx);
        },

        .flake, .autostart => unreachable,
    };

    if (ctx.conf.default_module) |m| {
        if (!containsStr(prof.required_conf.modules, m)) {
            util.eprint(io, "profile must contain the default module.\n", .{});
            return error.DefaultModuleMissing;
        }
    }

    switch (cli.command) {
        .@"new-profile" => {},

        .@"switch-profile" => |c| {
            try prof.validateEntries(&ctx);
            try prof.sync(c.force, &ctx);
        },

        .sync => |c| {
            try prof.validateEntries(&ctx);
            try prof.sync(c.force, &ctx);
        },

        .remove => |c| {
            var count: usize = 0;
            if (c.module != null) count += 1;
            if (c.active) count += 1;
            if (c.default) count += 1;
            if (count != 1) {
                util.eprint(io, "specify exactly one of -m, -a or -d\n", .{});
                return error.InvalidRemoveArgs;
            }

            for (c.src) |src| {
                if (c.module) |name| {
                    try prof.remove(src, &ctx, name);
                } else if (c.default) {
                    const name = ctx.conf.default_module orelse {
                        util.eprint(io, "no module specified. set default_module in configs or use -m flag\n", .{});
                        return error.NoModuleSpecified;
                    };
                    try prof.remove(src, &ctx, name);
                } else if (c.active) {
                    try prof.removeFromActive(src, &ctx);
                }
            }
        },

        .add => |c| {
            const name = c.module orelse ctx.conf.default_module orelse {
                util.eprint(io, "no module specified. set default_module in configs or use -m flag\n", .{});
                return error.NoModuleSpecified;
            };
            for (c.src) |src| {
                try prof.add(src, &ctx, name);
            }
        },

        .flake, .autostart => unreachable,
    }
}
