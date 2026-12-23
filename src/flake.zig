const std = @import("std");

const config = @import("config.zig");
const util = @import("util.zig");

pub const FlakeCommand = union(enum) {
    /// Remember a flake as a source of inputs
    remember: struct {
        /// Path to the flake directory (defaults to ".")
        path: []const u8 = ".",
        /// Choose a single input to remember using fzf
        one: bool = false,

        pub const description = "Remember a flake as a source of inputs";
    },
    /// Update an input from remembered sources or auto update via nix
    update: struct {
        /// Interactively pick an input to auto update via nix flake update
        auto: bool = false,

        pub const description = "Update an input from remembered sources or auto update via nix";
    },
};

pub const FlakeSource = struct {
    path: []const u8,
    inputs: []const []const u8,
};

pub const FlakeSourcesConfig = struct {
    sources: []const FlakeSource = &.{},

    pub fn load(alloc: std.mem.Allocator, io: std.Io, config_path: []const u8) !FlakeSourcesConfig {
        const content = std.Io.Dir.cwd().readFileAlloc(io, config_path, alloc, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        if (std.mem.trim(u8, content, " \t\r\n").len == 0) {
            return .{};
        }
        return std.json.parseFromSliceLeaky(FlakeSourcesConfig, alloc, content, .{
            .ignore_unknown_fields = true,
        });
    }

    pub fn save(self: FlakeSourcesConfig, alloc: std.mem.Allocator, io: std.Io, config_path: []const u8) !void {
        if (std.fs.path.dirname(config_path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }

        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();

        try std.json.fmt(self, .{ .whitespace = .indent_2 }).format(&buf.writer);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = buf.written() });
    }
};

pub fn run(ctx: *config.Ctx, cmd: FlakeCommand) !void {
    const sources_json_path = try std.fs.path.join(ctx.alloc, &.{ ctx.config_dir, "flake-sources.json" });

    switch (cmd) {
        .remember => |v| try remember(ctx.alloc, ctx.io, v.path, v.one, sources_json_path),
        .update => |v| try update(ctx.alloc, ctx.io, v.auto, sources_json_path),
    }
}

fn runFzf(
    alloc: std.mem.Allocator,
    io: std.Io,
    items: []const []const u8,
    prompt: []const u8,
) ![]const u8 {
    const prompt_arg = try std.fmt.allocPrint(alloc, "--prompt={s}", .{prompt});

    var child = std.process.spawn(io, .{
        .argv = &.{ "fzf", prompt_arg },
        .stdin = .pipe,
        .stdout = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => {
            util.eprint(io, "Failed to execute fzf. Please ensure fzf is installed and in your PATH.\n", .{});
            return error.FzfNotInstalled;
        },
        else => return err,
    };

    {
        const stdin = child.stdin.?;
        var buf: [4096]u8 = undefined;
        var w = stdin.writer(io, &buf);
        for (items) |item| {
            try w.interface.print("{s}\n", .{item});
        }
        try w.flush();
        stdin.close(io);
        child.stdin = null;
    }

    // read the selection before waiting so a full pipe can not deadlock
    const stdout = child.stdout.?;
    var rbuf: [4096]u8 = undefined;
    var r = stdout.reader(io, &rbuf);
    const output = try r.interface.allocRemaining(alloc, .unlimited);
    stdout.close(io);
    child.stdout = null;

    const term = try child.wait(io);
    if (!term.success()) {
        return error.FzfCancelled;
    }

    const selected = std.mem.trim(u8, output, " \t\r\n");
    if (selected.len == 0) {
        return error.NoSelection;
    }
    return selected;
}

fn getRootInputs(lock_val: std.json.Value) []const []const u8 {
    const nodes = getIndex(lock_val, "nodes") orelse return &.{};
    const root = getIndex(nodes, "root") orelse return &.{};
    const inputs = getIndex(root, "inputs") orelse return &.{};
    const obj = asObject(inputs) orelse return &.{};
    return obj.keys();
}

fn formatFlakeRef(alloc: std.mem.Allocator, node: std.json.Value) ![]const u8 {
    const original = getIndex(node, "original");
    const locked = getIndex(node, "locked");

    const flake_type = objStr(original, "type") orelse objStr(locked, "type") orelse "unknown";

    if (std.mem.eql(u8, flake_type, "github") or
        std.mem.eql(u8, flake_type, "gitlab") or
        std.mem.eql(u8, flake_type, "sourcehut") or
        std.mem.eql(u8, flake_type, "git"))
    {
        const owner = objStr(original, "owner") orelse objStr(locked, "owner") orelse "";
        const repo = objStr(original, "repo") orelse objStr(locked, "repo") orelse "";
        const ref_str = objStr(original, "ref") orelse objStr(locked, "ref");

        if (owner.len == 0 and repo.len == 0) {
            return std.fmt.allocPrint(alloc, "{s}:unknown", .{flake_type});
        } else if (ref_str) |r| {
            return std.fmt.allocPrint(alloc, "{s}:{s}/{s}/{s}", .{ flake_type, owner, repo, r });
        } else {
            return std.fmt.allocPrint(alloc, "{s}:{s}/{s}", .{ flake_type, owner, repo });
        }
    }

    if (std.mem.eql(u8, flake_type, "path")) {
        const path = objStr(original, "path") orelse objStr(locked, "path") orelse "";
        return std.fmt.allocPrint(alloc, "path:{s}", .{path});
    }

    if (std.mem.eql(u8, flake_type, "indirect")) {
        const id = objStr(original, "id") orelse objStr(locked, "id") orelse "";
        return std.fmt.allocPrint(alloc, "flake:{s}", .{id});
    }

    if (objStr(original, "url") orelse objStr(locked, "url")) |url| {
        return alloc.dupe(u8, url);
    }
    return std.fmt.allocPrint(alloc, "{s}:unknown", .{flake_type});
}

fn remember(
    alloc: std.mem.Allocator,
    io: std.Io,
    path_str: []const u8,
    one: bool,
    sources_json_path: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const canon_path = cwd.realPathFileAlloc(io, path_str, alloc) catch |err| {
        util.eprint(io, "Failed to canonicalize path: {s}\n", .{path_str});
        return err;
    };

    const lock_path = try std.fs.path.join(alloc, &.{ canon_path, "flake.lock" });
    if (!util.exists(io, lock_path)) {
        util.eprint(io, "No flake.lock found at {s}\n", .{lock_path});
        return error.NoFlakeLock;
    }

    const lock_content = try cwd.readFileAlloc(io, lock_path, alloc, .unlimited);
    const lock_val = std.json.parseFromSliceLeaky(std.json.Value, alloc, lock_content, .{}) catch |err| {
        util.eprint(io, "Failed to parse JSON in {s}\n", .{lock_path});
        return err;
    };

    const root_inputs = getRootInputs(lock_val);
    if (root_inputs.len == 0) {
        util.eprint(io, "No root inputs found in {s}\n", .{lock_path});
        return error.NoRootInputs;
    }

    const inputs_to_remember: []const []const u8 = if (one)
        try alloc.dupe([]const u8, &.{try runFzf(alloc, io, root_inputs, "Select input to remember > ")})
    else
        root_inputs;

    var sources_config = try FlakeSourcesConfig.load(alloc, io, sources_json_path);
    const canon_str = canon_path;

    // Check if source already exists; if so, update inputs. Otherwise append at low priority.
    var existing_index: ?usize = null;
    for (sources_config.sources, 0..) |existing, i| {
        if (std.mem.eql(u8, existing.path, canon_str)) {
            existing_index = i;
            break;
        }
    }

    if (existing_index) |index| {
        const existing = sources_config.sources[index];

        var new_inputs = existing.inputs;
        for (inputs_to_remember) |inp| {
            if (!containsStr(new_inputs, inp)) {
                new_inputs = try appendItem([]const u8, alloc, new_inputs, inp);
            }
        }

        sources_config.sources = try replaceItem(
            FlakeSource,
            alloc,
            sources_config.sources,
            index,
            .{ .path = existing.path, .inputs = new_inputs },
        );
    } else {
        const new_source: FlakeSource = .{
            .path = canon_str,
            .inputs = inputs_to_remember,
        };
        sources_config.sources = try appendItem(FlakeSource, alloc, sources_config.sources, new_source);
    }

    try sources_config.save(alloc, io, sources_json_path);
    util.print(io, "Remembered inputs [", .{});
    for (inputs_to_remember, 0..) |inp, i| {
        util.print(io, "{s}{s}", .{ if (i > 0) ", " else "", inp });
    }
    util.print(io, "] from flake at {s}\n", .{canon_str});
}

fn update(
    alloc: std.mem.Allocator,
    io: std.Io,
    auto: bool,
    sources_json_path: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const current_lock_path = "flake.lock";
    if (!util.exists(io, current_lock_path)) {
        util.eprint(io, "No flake.lock found in current directory\n", .{});
        return error.NoFlakeLock;
    }

    const lock_content = try cwd.readFileAlloc(io, current_lock_path, alloc, .unlimited);
    var current_lock_val = std.json.parseFromSliceLeaky(std.json.Value, alloc, lock_content, .{}) catch |err| {
        util.eprint(io, "Failed to parse current flake.lock\n", .{});
        return err;
    };

    const root_inputs = getRootInputs(current_lock_val);
    if (root_inputs.len == 0) {
        util.eprint(io, "No root inputs found in current flake.lock\n", .{});
        return error.NoRootInputs;
    }

    const chosen_input = try runFzf(alloc, io, root_inputs, "Select input to update > ");

    if (auto) {
        util.print(io, "Auto-updating input '{s}' via nix flake update...\n", .{chosen_input});
        var child = std.process.spawn(io, .{
            .argv = &.{ "nix", "flake", "update", chosen_input },
        }) catch |err| {
            util.eprint(io, "Failed to run `nix flake update`\n", .{});
            return err;
        };
        const term = try child.wait(io);
        if (!term.success()) {
            return error.NixFlakeUpdateFailed;
        }
        util.print(io, "Successfully updated input '{s}'\n", .{chosen_input});
        return;
    }

    // Standard update: list all saved inputs from flake-sources.json formatted as:
    // "nixpkgs github:nixos/nixpkgs/nixos-unstable /repo/path"
    const sources_config = try FlakeSourcesConfig.load(alloc, io, sources_json_path);

    const Candidate = struct {
        source_path: []const u8,
        source_input_name: []const u8,
        source_lock: std.json.Value,
        source_node_key: []const u8,
        display: []const u8,
    };

    var candidates: std.ArrayList(Candidate) = .empty;
    defer candidates.deinit(alloc);

    for (sources_config.sources) |src| {
        const src_lock_path = try std.fs.path.join(alloc, &.{ src.path, "flake.lock" });
        if (!util.exists(io, src_lock_path)) {
            continue;
        }

        const src_lock_str = cwd.readFileAlloc(io, src_lock_path, alloc, .unlimited) catch continue;
        const src_lock_val = std.json.parseFromSliceLeaky(std.json.Value, alloc, src_lock_str, .{}) catch continue;

        const inputs_to_check = if (src.inputs.len == 0) getRootInputs(src_lock_val) else src.inputs;

        for (inputs_to_check) |inp_name| {
            const node_key = getInputNodeKey(src_lock_val, inp_name) orelse continue;

            if (getNode(src_lock_val, node_key)) |node| {
                const ref_str = try formatFlakeRef(alloc, node);
                const display = try std.fmt.allocPrint(alloc, "{s} {s} {s}", .{ inp_name, ref_str, src.path });

                try candidates.append(alloc, .{
                    .source_path = src.path,
                    .source_input_name = inp_name,
                    .source_lock = src_lock_val,
                    .source_node_key = node_key,
                    .display = display,
                });
            }
        }
    }

    if (candidates.items.len == 0) {
        util.eprint(io, "No saved sources found in flake-sources.json\n", .{});
        return error.NoSavedSources;
    }

    const displays = try alloc.alloc([]const u8, candidates.items.len);
    for (candidates.items, 0..) |c, i| displays[i] = c.display;

    const selected_display = try runFzf(alloc, io, displays, "Select saved input to copy > ");

    var selected: ?*const Candidate = null;
    for (candidates.items) |*c| {
        if (std.mem.eql(u8, c.display, selected_display)) {
            selected = c;
            break;
        }
    }
    const candidate = selected orelse {
        util.eprint(io, "Failed to match selected candidate\n", .{});
        return error.CandidateNotFound;
    };

    // Copy locked information from selected candidate into current_lock_val under chosen_input
    const target_node_key = getInputNodeKey(current_lock_val, chosen_input) orelse chosen_input;

    const source_node = getNode(candidate.source_lock, candidate.source_node_key) orelse {
        util.eprint(io, "Source node key missing in source flake.lock\n", .{});
        return error.SourceNodeMissing;
    };

    const target_nodes = try getNodesMap(&current_lock_val);

    // Copy node into target_nodes under target_node_key
    if (target_nodes.getPtr(target_node_key)) |target_node| {
        var obj = switch (target_node.*) {
            .object => |*o| o,
            else => return error.InvalidLock,
        };
        if (getIndex(source_node, "locked")) |locked| {
            try obj.put(alloc, "locked", locked);
        }
        if (getIndex(source_node, "original")) |orig| {
            try obj.put(alloc, "original", orig);
        }
    } else {
        try target_nodes.put(alloc, target_node_key, source_node);
    }

    // Recursively copy referenced child nodes if present
    try copyChildNodes(alloc, candidate.source_node_key, candidate.source_lock, target_nodes);

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try std.json.fmt(current_lock_val, .{ .whitespace = .indent_2 }).format(&buf.writer);
    try cwd.writeFile(io, .{ .sub_path = current_lock_path, .data = buf.written() });

    util.print(
        io,
        "Successfully updated input '{s}' in flake.lock from {s} ({s})\n",
        .{ chosen_input, candidate.source_path, candidate.source_input_name },
    );
}

fn copyChildNodes(
    alloc: std.mem.Allocator,
    parent_node_key: []const u8,
    source_lock: std.json.Value,
    target_nodes: *std.json.ObjectMap,
) !void {
    const parent_node = getNode(source_lock, parent_node_key) orelse return;
    const inputs = getIndex(parent_node, "inputs") orelse return;
    const obj = asObject(inputs) orelse return;

    var it = obj.iterator();
    while (it.next()) |kv| {
        const child_key: ?[]const u8 = switch (kv.value_ptr.*) {
            .string => |s| s,
            .array => |arr| if (arr.items.len > 0) switch (arr.items[0]) {
                .string => |s| s,
                else => null,
            } else null,
            else => null,
        };
        if (child_key) |ck| {
            if (getNode(source_lock, ck)) |cnode| {
                try target_nodes.put(alloc, ck, cnode);
                try copyChildNodes(alloc, ck, source_lock, target_nodes);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// json helpers

fn asObject(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn getIndex(v: std.json.Value, key: []const u8) ?std.json.Value {
    const obj = asObject(v) orelse return null;
    return obj.get(key);
}

fn objStr(v: ?std.json.Value, key: []const u8) ?[]const u8 {
    const val = v orelse return null;
    const found = getIndex(val, key) orelse return null;
    return switch (found) {
        .string => |s| s,
        else => null,
    };
}

fn getNode(lock_val: std.json.Value, key: []const u8) ?std.json.Value {
    const nodes = getIndex(lock_val, "nodes") orelse return null;
    return getIndex(nodes, key);
}

fn getInputNodeKey(lock_val: std.json.Value, name: []const u8) ?[]const u8 {
    const nodes = getIndex(lock_val, "nodes") orelse return null;
    const root = getIndex(nodes, "root") orelse return null;
    const inputs = getIndex(root, "inputs") orelse return null;
    const v = getIndex(inputs, name) orelse return null;
    return switch (v) {
        .string => |s| s,
        .array => |arr| if (arr.items.len > 0) switch (arr.items[0]) {
            .string => |s| s,
            else => null,
        } else null,
        else => null,
    };
}

fn getNodesMap(lock_val: *std.json.Value) !*std.json.ObjectMap {
    const obj = switch (lock_val.*) {
        .object => |*o| o,
        else => return error.InvalidLock,
    };
    const nodes = obj.getPtr("nodes") orelse return error.InvalidLock;
    return switch (nodes.*) {
        .object => |*o| o,
        else => return error.InvalidLock,
    };
}

fn containsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn appendItem(
    comptime T: type,
    alloc: std.mem.Allocator,
    slice: []const T,
    item: T,
) ![]T {
    const out = try alloc.alloc(T, slice.len + 1);
    @memcpy(out[0..slice.len], slice);
    out[slice.len] = item;
    return out;
}

fn replaceItem(
    comptime T: type,
    alloc: std.mem.Allocator,
    slice: []const T,
    index: usize,
    item: T,
) ![]T {
    const out = try alloc.alloc(T, slice.len);
    @memcpy(out, slice);
    out[index] = item;
    return out;
}
