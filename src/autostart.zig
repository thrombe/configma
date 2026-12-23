const std = @import("std");

const config = @import("config.zig");
const util = @import("util.zig");

// NOTE: the environment is captured once at the start of `run` (the Environ.Map
// that the runtime already built) and the same snapshot is handed to every
// spawned command. nothing reads env vars in the middle of the run.

pub const AutoStartConfig = struct {
    entries: []const Entry = &.{},
};

pub const Kind = enum {
    oneshot,
    daemon,
};

pub const WaitFor = struct {
    cmd: []const []const u8,
    timeout_ms: u64 = 5000,
};

pub const Entry = struct {
    name: []const u8,
    cmd: []const []const u8 = &.{},
    shell: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    /// extra environment variables as "KEY=VALUE" strings
    env: []const []const u8 = &.{},
    kind: Kind = .oneshot,
    wait_for: ?WaitFor = null,
    delay_ms: ?u64 = null,
    singleton: bool = true,
    restart: bool = false,
    daemonizes: bool = false,
};

pub const RunOptions = struct {
    @"dry-run": bool = false,
    only: ?[]const u8 = null,
    force: bool = false,

    pub const description = "Run the configured autostart entries";
};

pub const StopOptions = struct {
    name: ?[]const u8 = null,
    all: bool = false,

    pub const description = "Stop autostart daemons";
};

pub const RestartOptions = struct {
    name: ?[]const u8 = null,
    all: bool = false,

    pub const description = "Restart autostart daemons";
};

pub const LogsOptions = struct {
    name: ?[]const u8 = null,
    lines: usize = 50,

    pub const description = "Show logs of the latest run";
};

pub const ListOptions = struct {
    pub const description = "List autostart entries";
};

pub const StatusOptions = struct {
    pub const description = "Show the state of daemons started by configma";
};

pub const EditOptions = struct {
    pub const description = "Edit autostart.zon";
};

pub const InitOptions = struct {
    pub const description = "Create an empty autostart.zon";
};

pub const AutostartCommand = union(enum) {
    run: RunOptions,
    list: ListOptions,
    status: StatusOptions,
    stop: StopOptions,
    restart: RestartOptions,
    logs: LogsOptions,
    edit: EditOptions,
    init: InitOptions,
};

pub fn run(
    ctx: *config.Ctx,
    environ: *std.process.Environ.Map,
    cmd: AutostartCommand,
) !void {
    var session = try Session.init(ctx, environ);

    switch (cmd) {
        .run => |opts| try runAll(&session, opts),
        .list => try list(&session),
        .status => try showStatus(&session),
        .stop => |opts| try stop(&session, opts, false),
        .restart => |opts| try stop(&session, .{ .name = opts.name, .all = opts.all }, true),
        .logs => |opts| try logs(&session, opts),
        .edit => try edit(&session),
        .init => try init(&session),
    }
}

// ---------------------------------------------------------------------------
// session

const Session = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    environ: *std.process.Environ.Map,

    home: []const u8,
    config_path: []const u8,
    state_dir: []const u8,
    runtime_dir: []const u8,

    fn init(ctx: *config.Ctx, environ: *std.process.Environ.Map) !Session {
        const alloc = ctx.alloc;

        const state_home = environ.get("XDG_STATE_HOME") orelse
            try std.fs.path.join(alloc, &.{ ctx.home_dir, ".local/state" });
        const state_dir = try std.fs.path.join(alloc, &.{ state_home, "configma", "autostart" });

        const runtime_base = environ.get("XDG_RUNTIME_DIR") orelse state_dir;
        const runtime_dir = try std.fs.path.join(alloc, &.{ runtime_base, "configma", "autostart" });

        return .{
            .alloc = alloc,
            .io = ctx.io,
            .environ = environ,
            .home = ctx.home_dir,
            .config_path = try std.fs.path.join(alloc, &.{ ctx.config_dir, "autostart.zon" }),
            .state_dir = state_dir,
            .runtime_dir = runtime_dir,
        };
    }

    fn loadConfig(self: *Session) !AutoStartConfig {
        const io = self.io;
        const alloc = self.alloc;

        const contents = std.Io.Dir.cwd().readFileAlloc(io, self.config_path, alloc, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };

        var diagnostics: std.zon.parse.Diagnostics = undefined;
        return std.zon.parse.fromSlice(AutoStartConfig, .{
            .gpa = alloc,
            .arena = alloc,
            .source = try alloc.dupeSentinel(u8, contents, 0),
            .diagnostics = &diagnostics,
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.ParseZon => {
                diagnostics.log(self.config_path);
                return err;
            },
            else => return err,
        };
    }

    fn validate(self: *Session, entries: []const Entry) !void {
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |e| {
            if (e.name.len == 0) return error.EmptyEntryName;
            if (names.contains(e.name)) return error.DuplicateEntryName;
            try names.put(self.alloc, e.name, {});

            if (e.cmd.len == 0 and e.shell == null) return error.MissingCommand;
            if (e.cmd.len > 0 and e.shell != null) return error.ConflictingCommand;

            for (e.env) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return error.InvalidEnv;
                if (eq == 0) return error.InvalidEnv;
            }

            if (e.wait_for) |wf| {
                if (wf.cmd.len == 0) return error.InvalidWaitFor;
                if (wf.timeout_ms == 0) return error.InvalidWaitFor;
            }
        }
    }

    fn makeRunDir(self: *Session) ![]const u8 {
        const io = self.io;
        const alloc = self.alloc;

        const stamp = try timestamp(alloc, io);
        const run_dir = try std.fs.path.join(alloc, &.{ self.state_dir, stamp });
        try std.Io.Dir.cwd().createDirPath(io, run_dir);

        const latest = try std.fs.path.join(alloc, &.{ self.state_dir, "latest" });
        std.Io.Dir.cwd().deleteFile(io, latest) catch {};
        try std.Io.Dir.cwd().symLink(io, run_dir, latest, .{});

        return run_dir;
    }

    fn entryLogPath(self: *Session, run_dir: []const u8, index: usize, name: []const u8) ![]const u8 {
        const safe = try sanitizeName(self.alloc, name);
        const file = try std.fmt.allocPrint(self.alloc, "{d:0>2}-{s}.log", .{ index, safe });
        return std.fs.path.join(self.alloc, &.{ run_dir, file });
    }

    fn pidPath(self: *Session, name: []const u8) ![]const u8 {
        const safe = try sanitizeName(self.alloc, name);
        const file = try std.fmt.allocPrint(self.alloc, "{s}.pid", .{safe});
        return std.fs.path.join(self.alloc, &.{ self.runtime_dir, file });
    }

    fn writePid(self: *Session, path: []const u8, pid: std.posix.pid_t) !void {
        const io = self.io;
        if (std.fs.path.dirname(path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        const text = try std.fmt.allocPrint(self.alloc, "{d}\n", .{pid});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    }

    fn readPid(self: *Session, path: []const u8) ?std.posix.pid_t {
        const contents = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .unlimited) catch return null;
        const trimmed = std.mem.trim(u8, contents, " \t\r\n");
        return std.fmt.parseInt(std.posix.pid_t, trimmed, 10) catch null;
    }

    fn removePid(self: *Session, path: []const u8) void {
        std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
    }

    fn isAlive(pid: std.posix.pid_t) bool {
        // signal 0 only checks that the process exists
        return std.c.kill(pid, @fromBackingInt(@intCast(0))) == 0;
    }

    fn stopPid(self: *Session, pid: std.posix.pid_t) void {
        std.posix.kill(pid, .TERM) catch return;

        var i: usize = 0;
        while (i < 30) : (i += 1) {
            std.Io.sleep(self.io, .{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake) catch {};
            if (!isAlive(pid)) return;
        }

        std.posix.kill(pid, .KILL) catch {};
    }

    /// polls waitpid(WNOHANG). returns the raw wait status if the child is gone.
    fn pollExit(pid: std.posix.pid_t) ?u32 {
        var status: c_int = 0;
        const rc = std.c.waitpid(pid, &status, @intCast(std.posix.W.NOHANG));
        if (rc == pid) return @bitCast(status);
        return null;
    }

    fn writeHeader(self: *Session, file: std.Io.File, e: Entry) !void {
        var buf: [4096]u8 = undefined;
        // NOTE: streaming (not positional) writes, so the child process inherits
        // the same file offset and its output lands after the header.
        var w = file.writerStreaming(self.io, &buf);
        const display = try displayCommand(self.alloc, e);
        try w.interface.print(
            "# configma autostart\n# entry:   {s}\n# kind:    {t}\n# command: {s}\n# started: {s}\n\n",
            .{ e.name, e.kind, display, try timestamp(self.alloc, self.io) },
        );
        try w.flush();
    }

    fn writeFooter(self: *Session, file: std.Io.File, comptime fmt: []const u8, args: anytype) !void {
        var buf: [4096]u8 = undefined;
        var w = file.writerStreaming(self.io, &buf);
        try w.interface.print("\n# " ++ fmt ++ "\n", args);
        try w.flush();
    }

    fn waitFor(
        self: *Session,
        wf: WaitFor,
        cwd: ?[]const u8,
        environ: *const std.process.Environ.Map,
        log_file: std.Io.File,
    ) !bool {
        const io = self.io;
        const start = std.Io.Timestamp.now(io, .awake);

        var attempt: usize = 0;
        while (true) {
            attempt += 1;

            var child = std.process.spawn(io, .{
                .argv = wf.cmd,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
                .cwd = if (cwd) |p| .{ .path = p } else .inherit,
                .environ_map = environ,
            }) catch |err| {
                try self.writeFooter(log_file, "wait_for: failed to spawn probe: {s}", .{@errorName(err)});
                return false;
            };

            const term = child.wait(io) catch |err| {
                try self.writeFooter(log_file, "wait_for: probe wait failed: {s}", .{@errorName(err)});
                return false;
            };

            if (term.success()) {
                try self.writeFooter(log_file, "wait_for: ready after {d} attempt(s)", .{attempt});
                return true;
            }

            const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
            const elapsed_ms: u64 = @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms));
            if (elapsed_ms >= wf.timeout_ms) {
                try self.writeFooter(log_file, "wait_for: timed out after {d}ms ({d} attempts)", .{ elapsed_ms, attempt });
                return false;
            }

            std.Io.sleep(io, .{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake) catch {};
        }
    }
};

// ---------------------------------------------------------------------------
// run

const Status = enum {
    started,
    already_running,
    ok,
    failed,
    spawn_failed,
    wait_for_failed,
    dry_run,
};

const Result = struct {
    name: []const u8,
    status: Status,
    detail: []const u8 = "",
};

fn runAll(s: *Session, opts: RunOptions) !void {
    const io = s.io;
    const alloc = s.alloc;

    const cfg = try s.loadConfig();
    try s.validate(cfg.entries);

    if (cfg.entries.len == 0) {
        util.print(io, "no autostart entries configured in {s}\n", .{s.config_path});
        return;
    }

    if (opts.only) |only| {
        var found = false;
        for (cfg.entries) |e| {
            if (std.mem.eql(u8, e.name, only)) found = true;
        }
        if (!found) return error.EntryNotFound;
    }

    var run_dir: []const u8 = "";
    if (!opts.@"dry-run") {
        run_dir = try s.makeRunDir();
        util.print(io, "autostart run: {s}\n", .{run_dir});
    }

    var results: std.ArrayList(Result) = .empty;
    defer results.deinit(alloc);

    for (cfg.entries, 0..) |e, i| {
        if (opts.only) |only| {
            if (!std.mem.eql(u8, e.name, only)) continue;
        }

        if (opts.@"dry-run") {
            const display = try displayCommand(alloc, e);
            util.print(io, "[dry-run] {s:<16} {s}\n", .{ e.name, display });
            try results.append(alloc, .{ .name = e.name, .status = .dry_run });
            continue;
        }

        const result = runEntry(s, run_dir, e, i, opts.force) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                // by default any failure is ignored and the next entry runs
                util.eprint(io, "{s}: {s}\n", .{ e.name, @errorName(err) });
                break :blk Result{ .name = e.name, .status = .failed, .detail = @errorName(err) };
            },
        };
        try results.append(alloc, result);
    }

    if (!opts.@"dry-run") {
        try writeSummary(s, run_dir, results.items);
    }
}

fn runEntry(
    s: *Session,
    run_dir: []const u8,
    e: Entry,
    index: usize,
    force: bool,
) !Result {
    const io = s.io;
    const alloc = s.alloc;
    const cwd = std.Io.Dir.cwd();

    const log_path = try s.entryLogPath(run_dir, index, e.name);
    var log_file = try cwd.createFile(io, log_path, .{ .truncate = true });
    errdefer log_file.close(io);

    try s.writeHeader(log_file, e);

    const entry_cwd: ?[]const u8 = if (e.cwd) |p| try util.expandTilde(alloc, s.home, p) else null;

    var env_map: std.process.Environ.Map = undefined;
    var environ: *const std.process.Environ.Map = s.environ;
    if (e.env.len > 0) {
        env_map = try s.environ.clone(alloc);
        for (e.env) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=').?;
            try env_map.put(kv[0..eq], kv[eq + 1 ..]);
        }
        environ = &env_map;
    }

    // wait for a readiness probe before doing anything else
    if (e.wait_for) |wf| {
        const ready = try s.waitFor(wf, entry_cwd, environ, log_file);
        if (!ready) {
            try s.writeFooter(log_file, "result: wait_for failed", .{});
            log_file.close(io);
            return .{ .name = e.name, .status = .wait_for_failed, .detail = "wait_for" };
        }
    }

    // daemons are singletons unless configured otherwise
    var pid_path: []const u8 = "";
    if (e.kind == .daemon) {
        pid_path = try s.pidPath(e.name);

        if (s.readPid(pid_path)) |old_pid| {
            if (Session.isAlive(old_pid)) {
                if (force or e.restart) {
                    try s.writeFooter(log_file, "restarting old process (pid {d})", .{old_pid});
                    s.stopPid(old_pid);
                    s.removePid(pid_path);
                } else if (e.singleton) {
                    try s.writeFooter(log_file, "already running (pid {d}); skipping", .{old_pid});
                    log_file.close(io);
                    return .{ .name = e.name, .status = .already_running, .detail = "already running" };
                }
            } else {
                s.removePid(pid_path);
            }
        }
    }

    const argv: []const []const u8 = if (e.shell) |sh|
        &.{ "sh", "-c", sh }
    else
        try expandArgv(alloc, s.home, e.cmd);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
        .cwd = if (entry_cwd) |p| .{ .path = p } else .inherit,
        .environ_map = environ,
    }) catch |err| {
        try s.writeFooter(log_file, "result: failed to spawn: {s}", .{@errorName(err)});
        log_file.close(io);
        return .{ .name = e.name, .status = .spawn_failed, .detail = @errorName(err) };
    };

    const pid = child.id.?;

    switch (e.kind) {
        .oneshot => {
            const term = child.wait(io) catch |err| {
                try s.writeFooter(log_file, "result: wait failed: {s}", .{@errorName(err)});
                log_file.close(io);
                return .{ .name = e.name, .status = .failed, .detail = @errorName(err) };
            };

            const ok = term.success();
            try s.writeFooter(log_file, "result: {s}", .{try termDescription(alloc, term)});
            log_file.close(io);

            return .{
                .name = e.name,
                .status = if (ok) .ok else .failed,
                .detail = if (ok) "" else try termDescription(alloc, term),
            };
        },

        .daemon => {
            // give it a moment so an immediately-crashing daemon is reported
            std.Io.sleep(io, .{ .nanoseconds = 200 * std.time.ns_per_ms }, .awake) catch {};

            if (Session.pollExit(pid)) |status| {
                const detail = try waitStatusDescription(alloc, status);
                if (e.daemonizes) {
                    try s.writeFooter(log_file, "result: forked ({s})", .{detail});
                    log_file.close(io);
                    return .{ .name = e.name, .status = .ok, .detail = "forked" };
                }
                try s.writeFooter(log_file, "result: exited early ({s})", .{detail});
                log_file.close(io);
                return .{ .name = e.name, .status = .failed, .detail = detail };
            }

            if (!e.daemonizes) {
                try s.writePid(pid_path, pid);
            }
            try s.writeFooter(log_file, "result: running (pid {d})", .{pid});
            log_file.close(io);

            if (e.delay_ms) |ms| {
                std.Io.sleep(io, .{ .nanoseconds = @as(i96, @intCast(ms)) * std.time.ns_per_ms }, .awake) catch {};
            }

            return .{ .name = e.name, .status = .started, .detail = "running" };
        },
    }
}

fn writeSummary(s: *Session, run_dir: []const u8, results: []const Result) !void {
    const io = s.io;

    const path = try std.fs.path.join(s.alloc, &.{ run_dir, "summary.log" });
    var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);

    var buf: [4096]u8 = undefined;
    var w = f.writer(io, &buf);

    try w.interface.print("configma autostart summary\n\n", .{});
    for (results) |r| {
        try w.interface.print("{s:<15} {s:<20} {s}\n", .{ @tagName(r.status), r.name, r.detail });
        util.print(io, "{s:<15} {s:<20} {s}\n", .{ @tagName(r.status), r.name, r.detail });
    }
    try w.flush();
}

// ---------------------------------------------------------------------------
// other commands

fn list(s: *Session) !void {
    const cfg = try s.loadConfig();
    try s.validate(cfg.entries);

    for (cfg.entries, 0..) |e, i| {
        const display = try displayCommand(s.alloc, e);
        util.print(s.io, "{d: >2}  {s:<16} {s:<8} {s}\n", .{ i, e.name, @tagName(e.kind), display });
    }
}

fn showStatus(s: *Session) !void {
    const cfg = try s.loadConfig();
    try s.validate(cfg.entries);

    for (cfg.entries) |e| {
        if (e.kind != .daemon) continue;

        const pid_path = try s.pidPath(e.name);
        const pid = s.readPid(pid_path);
        if (pid) |p| {
            if (Session.isAlive(p)) {
                util.print(s.io, "{s:<16} running (pid {d})\n", .{ e.name, p });
            } else {
                util.print(s.io, "{s:<16} dead (stale pid {d})\n", .{ e.name, p });
            }
        } else {
            util.print(s.io, "{s:<16} not running\n", .{e.name});
        }
    }
}

fn stop(s: *Session, opts: StopOptions, then_restart: bool) !void {
    const io = s.io;

    if (opts.name == null and !opts.all) {
        return error.NothingSelected;
    }

    if (opts.name) |name| {
        const pid_path = try s.pidPath(name);
        if (s.readPid(pid_path)) |pid| {
            util.print(io, "stopping {s} (pid {d})\n", .{ name, pid });
            s.stopPid(pid);
            s.removePid(pid_path);
        } else {
            util.print(io, "{s} is not running\n", .{name});
        }

        if (then_restart) {
            try runAll(s, .{ .only = name, .force = true });
        }
        return;
    }

    // --all: iterate the pidfiles
    var dir = std.Io.Dir.cwd().openDir(io, s.runtime_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".pid")) continue;
        const pid_path = try std.fs.path.join(s.alloc, &.{ s.runtime_dir, e.name });
        if (s.readPid(pid_path)) |pid| {
            util.print(io, "stopping {s} (pid {d})\n", .{ e.name[0 .. e.name.len - 4], pid });
            s.stopPid(pid);
            s.removePid(pid_path);
        }
    }

    if (then_restart) {
        try runAll(s, .{ .force = true });
    }
}

fn logs(s: *Session, opts: LogsOptions) !void {
    const io = s.io;
    const alloc = s.alloc;

    const latest = try std.fs.path.join(alloc, &.{ s.state_dir, "latest" });
    const run_dir = util.readLinkAlloc(alloc, io, latest) catch {
        util.print(io, "no autostart logs yet\n", .{});
        return;
    };

    if (opts.name) |name| {
        const safe = try sanitizeName(alloc, name);
        const suffix = try std.fmt.allocPrint(alloc, "-{s}.log", .{safe});

        var dir = try std.Io.Dir.cwd().openDir(io, run_dir, .{ .iterate = true });
        defer dir.close(io);

        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, suffix)) continue;

            const path = try std.fs.path.join(alloc, &.{ run_dir, e.name });
            util.print(io, "==> {s} <==\n", .{path});
            try printLastLines(s, path, opts.lines);
            return;
        }
        util.print(io, "no log for '{s}' in {s}\n", .{ name, run_dir });
        return;
    }

    const summary = try std.fs.path.join(alloc, &.{ run_dir, "summary.log" });
    util.print(io, "==> {s} <==\n", .{summary});
    printLastLines(s, summary, opts.lines) catch |err| switch (err) {
        error.FileNotFound => util.print(io, "no summary yet\n", .{}),
        else => return err,
    };
}

fn printLastLines(s: *Session, path: []const u8, lines: usize) !void {
    const contents = try std.Io.Dir.cwd().readFileAlloc(s.io, path, s.alloc, .unlimited);

    // find the start of the last `lines` newline-delimited lines
    var start = contents.len;
    var remaining = lines;
    while (start > 0 and remaining > 0) {
        start -= 1;
        if (contents[start] == '\n') remaining -= 1;
    }

    util.print(s.io, "{s}", .{contents[start..]});
}

fn edit(s: *Session) !void {
    const io = s.io;
    const alloc = s.alloc;

    const editor = s.environ.get("EDITOR") orelse s.environ.get("VISUAL") orelse "vi";

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);

    var it = std.mem.tokenizeAny(u8, editor, " \t");
    while (it.next()) |part| try argv.append(alloc, part);
    try argv.append(alloc, s.config_path);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = s.environ,
    });
    const term = try child.wait(io);
    if (!term.success()) return error.EditorFailed;
}

fn init(s: *Session) !void {
    const io = s.io;

    if (util.exists(io, s.config_path)) {
        util.print(io, "{s} already exists\n", .{s.config_path});
        return;
    }

    const contents =
        \\// configma autostart entries
        \\// kind = .daemon  -> start and keep running (does not block the next entry)
        \\// kind = .oneshot -> run to completion before the next entry
        \\.{ .entries = .{} }
    ;

    if (std.fs.path.dirname(s.config_path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = s.config_path, .data = contents });

    util.print(io, "wrote {s}\n", .{s.config_path});
}

// ---------------------------------------------------------------------------
// helpers

fn timestamp(alloc: std.mem.Allocator, io: std.Io) ![]const u8 {
    const ts = std.Io.Timestamp.now(io, .real);

    const secs: u64 = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
    const millis: u64 = @intCast(@mod(@divTrunc(ts.nanoseconds, std.time.ns_per_ms), 1000));

    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    return std.fmt.allocPrint(
        alloc,
        "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}-{d:0>2}-{d:0>2}-{d:0>3}",
        .{
            yd.year,
            md.month.numeric(),
            md.day_index + 1,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
            ds.getSecondsIntoMinute(),
            millis,
        },
    );
}

fn sanitizeName(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, name.len);
    for (name, 0..) |c, i| {
        out[i] = if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') c else '_';
    }
    return out;
}

/// expands a leading `~` in argv entries (there is no shell to do it)
fn expandArgv(alloc: std.mem.Allocator, home: []const u8, cmd: []const []const u8) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, cmd.len);
    for (cmd, 0..) |arg, i| {
        out[i] = try util.expandTilde(alloc, home, arg);
    }
    return out;
}

fn displayCommand(alloc: std.mem.Allocator, e: Entry) ![]const u8 {
    if (e.shell) |sh| return std.fmt.allocPrint(alloc, "sh -c {s}", .{sh});

    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();

    for (e.cmd, 0..) |arg, i| {
        if (i > 0) try buf.writer.writeByte(' ');
        try buf.writer.writeAll(arg);
    }
    return alloc.dupe(u8, buf.written());
}

fn termDescription(alloc: std.mem.Allocator, term: std.process.Child.Term) ![]const u8 {
    return switch (term) {
        .exited => |code| if (code == 0)
            try alloc.dupe(u8, "exited 0")
        else
            try std.fmt.allocPrint(alloc, "exit {d}", .{code}),
        .signal => |sig| try std.fmt.allocPrint(alloc, "signal {s}", .{@tagName(sig)}),
        .stopped => |sig| try std.fmt.allocPrint(alloc, "stopped {s}", .{@tagName(sig)}),
        .unknown => |code| try std.fmt.allocPrint(alloc, "unknown status {d}", .{code}),
    };
}

fn waitStatusDescription(alloc: std.mem.Allocator, status: u32) ![]const u8 {
    if (std.posix.W.IFEXITED(status)) {
        const code = std.posix.W.EXITSTATUS(status);
        return std.fmt.allocPrint(alloc, "exit {d}", .{code});
    }
    if (std.posix.W.IFSIGNALED(status)) {
        return std.fmt.allocPrint(alloc, "signal {d}", .{@backingInt(std.posix.W.TERMSIG(status))});
    }
    return std.fmt.allocPrint(alloc, "status {d}", .{status});
}
