// Tests for the zig rewrite.
//
// Every test that touches the filesystem gets its own sandbox at
// `.zig-cache/testing/<test name>/`, which is cleared before the test runs so
// leftovers from an earlier run can never affect it. Tests use a fake `Ctx`
// whose home and repo both live inside that sandbox, so nothing ever touches
// the real home directory.

const std = @import("std");
const builtin = @import("builtin");

const autostart = @import("src/autostart.zig");
const config = @import("src/config.zig");
const entry = @import("src/entry.zig");
const flake = @import("src/flake.zig");
const main = @import("src/main.zig");
const module_mod = @import("src/module.zig");
const profile_mod = @import("src/profile.zig");
const util = @import("src/util.zig");

const io = std.testing.io;
const cwd = std.Io.Dir.cwd();

const TestDir = struct {
    alloc: std.mem.Allocator,
    path: []const u8,

    fn init(alloc: std.mem.Allocator, name: []const u8) !TestDir {
        const base = ".zig-cache/testing";
        try cwd.createDirPath(io, base);

        const path = try std.fs.path.join(alloc, &.{ base, name });
        // clear anything from a previous run
        try cwd.deleteTree(io, path);
        try cwd.createDirPath(io, path);

        return .{ .alloc = alloc, .path = path };
    }

    fn sub(self: TestDir, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.alloc, &.{ self.path, rel });
    }
};

fn arenaFor(alloc: std.mem.Allocator) std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(alloc);
}

fn canon(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    return cwd.realPathFileAlloc(io, path, alloc);
}

fn writeFileAt(path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        try cwd.createDirPath(io, parent);
    }
    try cwd.writeFile(io, .{ .sub_path = path, .data = data });
}

fn readFileAt(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    return cwd.readFileAlloc(io, path, alloc, .unlimited);
}

fn readLinkAt(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try cwd.readLink(io, path, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

fn expectSymlinkTo(path: []const u8, target: []const u8) !void {
    try std.testing.expect(util.isSymlink(io, path));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try cwd.readLink(io, path, &buf);
    try std.testing.expectEqualStrings(target, buf[0..n]);
}

fn expectNoPath(path: []const u8) !void {
    try std.testing.expect(!util.exists(io, path));
    try std.testing.expect(!util.isSymlink(io, path));
}

fn expectFileContent(alloc: std.mem.Allocator, path: []const u8, expected: []const u8) !void {
    const data = try readFileAt(alloc, path);
    try std.testing.expectEqualStrings(expected, data);
}

fn expectSet(set: std.StringHashMapUnmanaged(void), key: []const u8, expected: bool) !void {
    try std.testing.expectEqual(expected, set.contains(key));
}

/// A fake Ctx whose home/repo/config all live under `root`.
fn testCtx(alloc: std.mem.Allocator, root: []const u8) !config.Ctx {
    const repo = try std.fs.path.join(alloc, &.{ root, "repo" });
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    const cfg = try std.fs.path.join(alloc, &.{ root, "cfg" });
    const dumps = try std.fs.path.join(alloc, &.{ root, "dumps" });

    try cwd.createDirPath(io, repo);
    try cwd.createDirPath(io, home);
    try cwd.createDirPath(io, cfg);

    return .{
        .alloc = alloc,
        .io = io,
        .non_root_user = .{
            .name = "tester",
            .uid = std.c.geteuid(),
            .gid = std.c.getegid(),
            .home = home,
        },
        .root_user = null,
        .home_dir = home,
        .canon_home_dir = try canon(alloc, home),
        .conf = .{ .repo = repo },
        .config_dir = cfg,
        .dump_dir = dumps,
        .profile_file = try std.fs.path.join(alloc, &.{ cfg, "profile.active.zon" }),
        .repo = repo,
        .canon_repo = try canon(alloc, repo),
    };
}

// ---------------------------------------------------------------------------
// path helpers

test "stripPrefix edge cases" {
    try std.testing.expectEqualStrings("foo", util.stripPrefix("/a/foo", "/a").?);
    try std.testing.expectEqualStrings("", util.stripPrefix("/a", "/a").?);
    try std.testing.expectEqualStrings("foo", util.stripPrefix("/a/foo", "/a/").?);
    try std.testing.expect(util.stripPrefix("/ab/foo", "/a") == null);
    try std.testing.expectEqualStrings("a/b", util.stripPrefix("a/b", "").?);
    try std.testing.expectEqualStrings("etc", util.stripPrefix("/etc", "/").?);
    try std.testing.expectEqualStrings("x", util.stripPrefix("//x", "/").?);
    try std.testing.expect(util.stripPrefix("/a", "/a/b") == null);
    try std.testing.expectEqualStrings("", util.stripPrefix("", "").?);
}

test "expandTilde edge cases" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    try std.testing.expectEqualStrings("/h/x", try util.expandTilde(alloc, "/h", "~/x"));
    try std.testing.expectEqualStrings("/h", try util.expandTilde(alloc, "/h", "~"));
    try std.testing.expectEqualStrings("~user/x", try util.expandTilde(alloc, "/h", "~user/x"));
    try std.testing.expectEqualStrings("a~/b", try util.expandTilde(alloc, "/h", "a~/b"));
    try std.testing.expectEqualStrings("rel", try util.expandTilde(alloc, "/h", "rel"));
    try std.testing.expectEqualStrings("", try util.expandTilde(alloc, "/h", ""));
}

// ---------------------------------------------------------------------------
// stat

test "stat reports device and owner" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "stat");
    const f = try td.sub("f.txt");
    try writeFileAt(f, "x");

    const file_stat = try util.stat(alloc, f);
    const dir_stat = try util.stat(alloc, td.path);

    try std.testing.expectEqual(dir_stat.dev, file_stat.dev);
    try std.testing.expectEqual(std.c.geteuid(), file_stat.uid);

    try std.testing.expectError(error.FileNotFound, util.stat(alloc, try td.sub("missing")));
}

// ---------------------------------------------------------------------------
// generateEntrySet

test "generateEntrySet nests, stops at stubs, ignores symlinks and empty dirs" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-set");
    try writeFileAt(try td.sub("a.txt"), "a");
    try writeFileAt(try td.sub("sub/b.txt"), "b");
    try writeFileAt(try td.sub("sub/deep/c.txt"), "c");
    try writeFileAt(try td.sub("managed/.configma.stub"), "");
    try writeFileAt(try td.sub("managed/inside.txt"), "hidden");
    try cwd.createDirPath(io, try td.sub("empty"));
    try cwd.symLink(io, "a.txt", try td.sub("link"), .{});
    try cwd.symLink(io, "nowhere", try td.sub("dangling"), .{});

    const set = try entry.generateEntrySet(alloc, io, td.path);

    try expectSet(set, "a.txt", true);
    try expectSet(set, "sub/b.txt", true);
    try expectSet(set, "sub/deep/c.txt", true);
    try expectSet(set, "managed", true);
    try expectSet(set, "managed/inside.txt", false);
    try expectSet(set, "link", false);
    try expectSet(set, "dangling", false);
    try expectSet(set, "empty", false);
}

test "generateEntrySet handles deep nesting" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-set-deep");

    var rel: std.ArrayList(u8) = .empty;
    defer rel.deinit(alloc);
    for (0..30) |_| try rel.appendSlice(alloc, "d/");
    try rel.appendSlice(alloc, "f.txt");

    try writeFileAt(try td.sub(rel.items), "deep");

    const set = try entry.generateEntrySet(alloc, io, td.path);
    try expectSet(set, rel.items, true);
}

test "generateEntrySet handles weird file names" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-set-weird");
    const long_name = try alloc.alloc(u8, 200);
    @memset(long_name, 'a');
    const names = [_][]const u8{
        "héllo wörld.txt",
        "-leading-dash",
        "with space/and more.txt",
        long_name,
    };
    for (names) |name| {
        try writeFileAt(try td.sub(name), "x");
    }

    const set = try entry.generateEntrySet(alloc, io, td.path);
    for (names) |name| {
        try expectSet(set, name, true);
    }
}

// ---------------------------------------------------------------------------
// copyDirContents

test "copyDirContents copies files, dirs and symlinks and merges" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "copy-dir");
    const from = try td.sub("from");
    const to = try td.sub("to");

    try writeFileAt(try std.fs.path.join(alloc, &.{ from, "a.txt" }), "a");
    try writeFileAt(try std.fs.path.join(alloc, &.{ from, "sub/b.txt" }), "b");
    try writeFileAt(try std.fs.path.join(alloc, &.{ from, "sub/replace.txt" }), "new");
    try cwd.createDirPath(io, try std.fs.path.join(alloc, &.{ from, "empty" }));
    try cwd.symLink(io, "../a.txt", try std.fs.path.join(alloc, &.{ from, "sub/link" }), .{});

    try writeFileAt(try std.fs.path.join(alloc, &.{ to, "existing.txt" }), "keep");
    try writeFileAt(try std.fs.path.join(alloc, &.{ to, "sub/replace.txt" }), "old");

    try util.copyDirContents(alloc, io, from, to);

    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ to, "a.txt" }), "a");
    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ to, "sub/b.txt" }), "b");
    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ to, "sub/replace.txt" }), "new");
    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ to, "existing.txt" }), "keep");
    try std.testing.expect(util.isDir(io, try std.fs.path.join(alloc, &.{ to, "empty" })));

    const link = try std.fs.path.join(alloc, &.{ to, "sub/link" });
    try std.testing.expect(util.isSymlink(io, link));
    try std.testing.expectEqualStrings("../a.txt", try readLinkAt(alloc, link));
}

// ---------------------------------------------------------------------------
// Entry: add / remove / dump

test "entry add and remove round-trips a file" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-file");
    var ctx = try testCtx(alloc, td.path);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, ".config/app/conf" });
    try writeFileAt(src, "hello");

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = ".config/app/conf" },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/.config/app/conf" }),
    };

    try e.add(&ctx);
    try expectSymlinkTo(src, e.dest);
    try expectFileContent(alloc, e.dest, "hello");

    try e.remove(&ctx);
    try std.testing.expect(!util.isSymlink(io, src));
    try expectFileContent(alloc, src, "hello");
    try expectNoPath(e.dest);
}

test "entry add and remove round-trips a directory and creates a stub" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-dir");
    var ctx = try testCtx(alloc, td.path);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, ".config/appdir" });
    try writeFileAt(try std.fs.path.join(alloc, &.{ src, "file.txt" }), "one");
    try writeFileAt(try std.fs.path.join(alloc, &.{ src, "sub/x.txt" }), "two");

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = ".config/appdir" },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/.config/appdir" }),
    };

    try e.add(&ctx);
    try std.testing.expect(util.isDir(io, e.dest));
    try std.testing.expect(util.isFile(io, try std.fs.path.join(alloc, &.{ e.dest, entry.STUB })));
    try expectSymlinkTo(src, e.dest);

    try e.remove(&ctx);
    try std.testing.expect(util.isDir(io, src));
    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ src, "file.txt" }), "one");
    try expectNoPath(e.dest);
}

test "entry add and remove round-trips an empty directory" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-empty-dir");
    var ctx = try testCtx(alloc, td.path);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "emptydir" });
    try cwd.createDirPath(io, src);

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = "emptydir" },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/emptydir" }),
    };

    try e.add(&ctx);
    try std.testing.expect(util.isDir(io, e.dest));
    try e.remove(&ctx);
    try std.testing.expect(util.isDir(io, src));
    try expectNoPath(e.dest);
}

test "entry add and remove handles weird names" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-weird");
    var ctx = try testCtx(alloc, td.path);

    const rel = "-wéird name/ünïcode file.txt";
    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, rel });
    try writeFileAt(src, "weird");

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = rel },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home", rel }),
    };

    try e.add(&ctx);
    try expectSymlinkTo(src, e.dest);
    try e.remove(&ctx);
    try expectFileContent(alloc, src, "weird");
    try expectNoPath(e.dest);
}

test "entry add rejects missing sources" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-missing");
    var ctx = try testCtx(alloc, td.path);

    const e = entry.Entry{
        .src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "nope" }),
        .relative = .{ .home = "nope" },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/nope" }),
    };
    try std.testing.expectError(error.UnhandledFileType, e.add(&ctx));
}

test "entry remove fails when the source link is gone" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-remove-missing");
    var ctx = try testCtx(alloc, td.path);

    const e = entry.Entry{
        .src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "gone" }),
        .relative = .{ .home = "gone" },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/gone" }),
    };
    try std.testing.expectError(error.FileNotFound, e.remove(&ctx));
}

test "entry add of a symlink keeps the link and remove restores it" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-symlink-src");
    var ctx = try testCtx(alloc, td.path);

    const target = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "target.txt" });
    try writeFileAt(target, "t");

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "link.txt" });
    try cwd.symLink(io, target, src, .{});

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = "link.txt" },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/link.txt" }),
    };

    try e.add(&ctx);
    try std.testing.expect(util.isSymlink(io, e.dest));
    try expectSymlinkTo(src, e.dest);

    try e.remove(&ctx);
    try std.testing.expect(util.isSymlink(io, src));
    try std.testing.expectEqualStrings(target, try readLinkAt(alloc, src));
    try expectNoPath(e.dest);
}

test "entry remove of a broken relative symlink is unhandled (documents behaviour)" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-broken-src");
    var ctx = try testCtx(alloc, td.path);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dir/broken" });
    try cwd.createDirPath(io, std.fs.path.dirname(src).?);
    try cwd.symLink(io, "relative-target", src, .{});

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = "dir/broken" },
        .dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/dir/broken" }),
    };

    // a broken symlink is neither a file nor a dir, so it is rejected up front
    // (same as rust's is_file()/is_dir() checks)
    try std.testing.expectError(error.UnhandledFileType, e.add(&ctx));
}

test "entry dump moves a directory into the dump dir" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-dump-dir");
    var ctx = try testCtx(alloc, td.path);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dumped" });
    try writeFileAt(try std.fs.path.join(alloc, &.{ src, "a.txt" }), "keep me");

    const dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/dumped" });
    try writeFileAt(try std.fs.path.join(alloc, &.{ dest, "b.txt" }), "repo");

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = "dumped" },
        .dest = dest,
    };

    try e.dump(&ctx);

    try expectSymlinkTo(src, e.dest);
    const dumped = try std.fs.path.join(alloc, &.{ ctx.dump_dir, "home/dumped/a.txt" });
    try expectFileContent(alloc, dumped, "keep me");
}

test "entry dump handles a broken symlink" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "entry-dump-link");
    var ctx = try testCtx(alloc, td.path);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dir/broken" });
    try cwd.createDirPath(io, std.fs.path.dirname(src).?);
    try cwd.symLink(io, "/does/not/exist", src, .{});

    const dest = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home/dir/broken" });
    try writeFileAt(dest, "repo");

    const e = entry.Entry{
        .src = src,
        .relative = .{ .home = "dir/broken" },
        .dest = dest,
    };

    try e.dump(&ctx);

    try expectSymlinkTo(src, e.dest);
    const dumped = try std.fs.path.join(alloc, &.{ ctx.dump_dir, "home/dir/broken" });
    try std.testing.expect(util.isSymlink(io, dumped));
    try std.testing.expectEqualStrings("/does/not/exist", try readLinkAt(alloc, dumped));
}

// ---------------------------------------------------------------------------
// Module

test "module indexes home and non-home entries" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "module-index");
    const ctx = try testCtx(alloc, td.path);

    const mod_dir = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod" });
    try writeFileAt(try std.fs.path.join(alloc, &.{ mod_dir, "home/.config/a" }), "a");
    try writeFileAt(try std.fs.path.join(alloc, &.{ mod_dir, "home/.config/b" }), "b");
    try writeFileAt(try std.fs.path.join(alloc, &.{ mod_dir, "etc/foo.conf" }), "f");
    try writeFileAt(try std.fs.path.join(alloc, &.{ mod_dir, "somedir/x.txt" }), "x");

    const m = try module_mod.Module.init(alloc, io, "mod", ctx.canon_repo);

    try std.testing.expect(m.home_entries.contains(".config/a"));
    try std.testing.expect(m.home_entries.contains(".config/b"));
    try std.testing.expect(m.non_home_entries.contains("etc/foo.conf"));
    try std.testing.expect(m.non_home_entries.contains("somedir/x.txt"));
}

test "module creates the home directory when missing" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "module-home");
    const ctx = try testCtx(alloc, td.path);
    try cwd.createDirPath(io, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod" }));

    _ = try module_mod.Module.init(alloc, io, "mod", ctx.canon_repo);
    try std.testing.expect(util.isDir(io, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod/home" })));
}

test "module rejects missing repo and module dirs" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "module-missing");
    const ctx = try testCtx(alloc, td.path);

    try std.testing.expectError(
        error.PathDoesNotExist,
        module_mod.Module.init(alloc, io, "nope", ctx.canon_repo),
    );
    try std.testing.expectError(
        error.PathDoesNotExist,
        module_mod.Module.init(alloc, io, "mod", try td.sub("no-repo")),
    );
}

test "module maps src/dest/relative paths" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "module-map");
    var ctx = try testCtx(alloc, td.path);
    const mod_dir = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod" });
    try cwd.createDirPath(io, mod_dir);

    const m = try module_mod.Module.init(alloc, io, "mod", ctx.canon_repo);

    const home_src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, ".config/a" });
    try writeFileAt(home_src, "a");
    const e_home = try m.entryFromSrc(home_src, &ctx);
    try std.testing.expectEqualStrings(".config/a", e_home.relative.path());
    try std.testing.expectEqualStrings(
        try std.fs.path.join(alloc, &.{ mod_dir, "home/.config/a" }),
        e_home.dest,
    );

    const non_home_src = "/etc/hosts";
    const e_non = try m.entryFromSrc(non_home_src, &ctx);
    try std.testing.expectEqualStrings("etc/hosts", e_non.relative.path());
    try std.testing.expectEqualStrings(
        try std.fs.path.join(alloc, &.{ mod_dir, "etc/hosts" }),
        e_non.dest,
    );

    try std.testing.expectError(error.InRepo, m.entryFromSrc(e_home.dest, &ctx));

    const round = try m.entryFromDest(e_home.dest, &ctx);
    try std.testing.expectEqualStrings(home_src, round.src);
    try std.testing.expectEqualStrings(".config/a", round.relative.path());

    const rel = try m.entryFromRelative(alloc, &.{ .home = ".config/a" }, &ctx);
    try std.testing.expectEqualStrings(home_src, rel.src);
    try std.testing.expectEqualStrings(e_home.dest, rel.dest);

    const rel_non = try m.entryFromRelative(alloc, &.{ .non_home = "etc/hosts" }, &ctx);
    try std.testing.expectEqualStrings("/etc/hosts", rel_non.src);
}

test "module resolvePath canonicalizes the parent" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "module-resolve");
    var ctx = try testCtx(alloc, td.path);
    const mod_dir = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod" });
    try cwd.createDirPath(io, mod_dir);
    const m = try module_mod.Module.init(alloc, io, "mod", ctx.canon_repo);

    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, ".config/x" }), "x");
    const p = try m.resolvePath(alloc, "~/.config/x", &ctx);
    try std.testing.expectEqualStrings(
        try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, ".config/x" }),
        p,
    );

    try std.testing.expectError(error.FileNotFound, m.resolvePath(alloc, "~/does/not/exist", &ctx));
}

test "module entryFor handles home paths, repo paths and foreign modules" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "module-entry");
    var ctx = try testCtx(alloc, td.path);
    const mod_dir = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod" });
    const other_dir = try std.fs.path.join(alloc, &.{ ctx.canon_repo, "other" });
    try cwd.createDirPath(io, mod_dir);
    try cwd.createDirPath(io, other_dir);

    const m = try module_mod.Module.init(alloc, io, "mod", ctx.canon_repo);

    const home_src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "f.txt" });
    try writeFileAt(home_src, "x");
    const e = try m.entryFor(home_src, &ctx);
    try std.testing.expectEqualStrings("f.txt", e.relative.path());

    const repo_file = try std.fs.path.join(alloc, &.{ mod_dir, "home/f.txt" });
    try writeFileAt(repo_file, "x");
    const e2 = try m.entryFor(repo_file, &ctx);
    try std.testing.expectEqualStrings(home_src, e2.src);

    const foreign = try std.fs.path.join(alloc, &.{ other_dir, "home/f.txt" });
    try writeFileAt(foreign, "x");
    try std.testing.expectError(error.NotInModule, m.entryFor(foreign, &ctx));
}

// ---------------------------------------------------------------------------
// Profile

fn desc(modules: []const []const u8) config.ProfileDesc {
    return .{ .name = "p", .modules = modules };
}

test "profile sync prefers the higher precedence module" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-precedence");
    var ctx = try testCtx(alloc, td.path);

    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/dir/file" }), "one");
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/dir/file" }), "two");

    const mods = [_][]const u8{ "mod1", "mod2" };
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);
    try p.sync(false, &ctx);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dir/file" });
    try expectSymlinkTo(src, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/dir/file" }));
    try expectFileContent(alloc, src, "two");
}

test "profile switch unlinks modules that are no longer required" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-switch");
    var ctx = try testCtx(alloc, td.path);

    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/dir/file" }), "one");
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/dir/file" }), "two");

    const both = [_][]const u8{ "mod1", "mod2" };
    const only1 = [_][]const u8{"mod1"};

    var p = try profile_mod.Profile.init(desc(&both), desc(&both), &ctx);
    try p.sync(false, &ctx);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dir/file" });
    try expectSymlinkTo(src, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/dir/file" }));

    var p2 = try profile_mod.Profile.init(desc(&both), desc(&only1), &ctx);
    try p2.sync(false, &ctx);

    try expectSymlinkTo(src, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/dir/file" }));
    try expectFileContent(alloc, src, "one");
}

test "profile add moves a file and updates the module" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-add");
    var ctx = try testCtx(alloc, td.path);

    try cwd.createDirPath(io, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1" }));

    const mods = [_][]const u8{"mod1"};
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "newfile" });
    try writeFileAt(src, "new");

    try p.add(src, &ctx, "mod1");

    try expectSymlinkTo(src, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/newfile" }));
    try std.testing.expect(p.modules.getPtr("mod1").?.home_entries.contains("newfile"));
}

test "profile add rejects paths owned by a higher precedence module" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-add-precedence");
    var ctx = try testCtx(alloc, td.path);

    try cwd.createDirPath(io, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1" }));
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/dir/file" }), "two");
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dir/file" }), "user");

    const mods = [_][]const u8{ "mod1", "mod2" };
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dir/file" });
    try std.testing.expectError(error.AlreadyInHigherPrecedence, p.add(src, &ctx, "mod1"));
}

test "profile add rejects paths inside a stub-managed directory" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-add-stub");
    var ctx = try testCtx(alloc, td.path);

    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/foo/.configma.stub" }), "");
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "foo/bar" }), "x");

    const mods = [_][]const u8{"mod1"};
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "foo/bar" });
    try std.testing.expectError(error.PathAlreadyManaged, p.add(src, &ctx, "mod1"));
}

test "profile add rejects inactive modules" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-add-inactive");
    var ctx = try testCtx(alloc, td.path);
    try cwd.createDirPath(io, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1" }));

    const mods = [_][]const u8{"mod1"};
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "f" });
    try writeFileAt(src, "x");
    try std.testing.expectError(error.ModuleNotActive, p.add(src, &ctx, "nope"));
}

test "profile removeFromActive restores the next module" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-remove-active");
    var ctx = try testCtx(alloc, td.path);

    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/dir/file" }), "one");
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/dir/file" }), "two");

    const mods = [_][]const u8{ "mod1", "mod2" };
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);
    try p.sync(false, &ctx);

    const src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "dir/file" });
    try p.removeFromActive(src, &ctx);

    try expectSymlinkTo(src, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/dir/file" }));
    try std.testing.expect(!p.modules.getPtr("mod2").?.home_entries.contains("dir/file"));
}

test "profile remove rejects inactive modules" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-remove-inactive");
    var ctx = try testCtx(alloc, td.path);
    try cwd.createDirPath(io, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1" }));

    const mods = [_][]const u8{"mod1"};
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);
    try std.testing.expectError(error.ModuleNotActive, p.remove("x", &ctx, "nope"));
}

test "profile sync deduplicates repeated active modules" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-dup");
    var ctx = try testCtx(alloc, td.path);

    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/f" }), "x");

    const one = [_][]const u8{"mod1"};
    var p = try profile_mod.Profile.init(desc(&one), desc(&one), &ctx);
    try p.sync(false, &ctx); // create the link first

    const dup = [_][]const u8{ "mod1", "mod1" };
    const none = [_][]const u8{};
    p.active_conf = desc(&dup);
    p.required_conf = desc(&none);

    // without dedup the second unlink pass would hit a non-symlink and fail
    try p.sync(false, &ctx);
}

test "profile init rejects unknown module names" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-init-missing");
    var ctx = try testCtx(alloc, td.path);
    try cwd.createDirPath(io, try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1" }));

    const one = [_][]const u8{"mod1"};
    const bad = [_][]const u8{"nope"};

    try std.testing.expectError(
        error.ActiveModuleNotFound,
        profile_mod.Profile.init(desc(&bad), desc(&one), &ctx),
    );
    try std.testing.expectError(
        error.RequiredModuleNotFound,
        profile_mod.Profile.init(desc(&one), desc(&bad), &ctx),
    );
}

test "profile validate accepts a normal layout" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-validate");
    var ctx = try testCtx(alloc, td.path);

    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/dir/file" }), "x");
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/other/file" }), "y");

    const mods = [_][]const u8{ "mod1", "mod2" };
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);
    try p.validateEntries(&ctx);
}

test "profile validate detects a directory entry containing another module's entry" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "profile-validate-conflict");
    var ctx = try testCtx(alloc, td.path);

    // mod1 manages the whole directory "dir"
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod1/home/dir/.configma.stub" }), "");
    // mod2 manages a file inside it
    try writeFileAt(try std.fs.path.join(alloc, &.{ ctx.canon_repo, "mod2/home/dir/file" }), "x");

    const mods = [_][]const u8{ "mod1", "mod2" };
    var p = try profile_mod.Profile.init(desc(&mods), desc(&mods), &ctx);
    try std.testing.expectError(error.PathConflict, p.validateEntries(&ctx));
}

// ---------------------------------------------------------------------------
// config parsing

test "config parses profiles, default module and external modules" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const source =
        \\.{
        \\    .repo = "~/dotfiles/configma",
        \\    .default_module = "env",
        \\    .profiles = .{
        \\        .{ .name = "laptop", .modules = .{ "env", "tools" } },
        \\        .{ .name = "desktop" },
        \\    },
        \\    .modules = .{ .{ .name = "priv", .path = "~/private" } },
        \\}
    ;

    const conf = try config.Config.parse(alloc, source);
    try std.testing.expectEqualStrings("~/dotfiles/configma", conf.repo);
    try std.testing.expectEqualStrings("env", conf.default_module.?);
    try std.testing.expectEqual(@as(usize, 2), conf.profiles.len);
    try std.testing.expectEqual(@as(usize, 2), conf.profiles[0].modules.len);
    try std.testing.expectEqual(@as(usize, 0), conf.profiles[1].modules.len);
    try std.testing.expectEqual(@as(usize, 1), conf.modules.len);
    try std.testing.expectEqualStrings("priv", conf.modules[0].name);
    try std.testing.expectEqualStrings("~/private", conf.modules[0].path.?);
}

test "config defaults optional collections" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const conf = try config.Config.parse(alloc, ".{ .repo = \"r\" }");
    try std.testing.expectEqualStrings("r", conf.repo);
    try std.testing.expect(conf.default_module == null);
    try std.testing.expectEqual(@as(usize, 0), conf.profiles.len);
    try std.testing.expectEqual(@as(usize, 0), conf.modules.len);
}

test "config rejects invalid zon and wrong types" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    try std.testing.expectError(error.ParseZon, config.Config.parse(alloc, ".{ .repo = }"));
    try std.testing.expectError(error.ParseZon, config.Config.parse(alloc, ".{ .repo = 42 }"));
    try std.testing.expectError(
        error.ParseZon,
        config.Config.parse(alloc, ".{ .repo = \"r\", .unknown = 1 }"),
    );
}

test "profile desc zon round trip" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const p = config.ProfileDesc{
        .name = "wéird \"name\"\n",
        .modules = &.{ "a b", "c" },
    };

    const bytes = try p.write(alloc);
    const p2 = try config.ProfileDesc.parse(alloc, bytes);

    try std.testing.expectEqualStrings(p.name, p2.name);
    try std.testing.expectEqual(p.modules.len, p2.modules.len);
    try std.testing.expectEqualStrings("a b", p2.modules[0]);
}

// ---------------------------------------------------------------------------
// flake source config

test "flake sources config round trips" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "flake-sources");
    const path = try td.sub("flake-sources.json");

    var sources = [_]flake.FlakeSource{
        .{ .path = "/a b", .inputs = &.{ "x", "y" } },
    };
    const conf = flake.FlakeSourcesConfig{ .sources = &sources };
    try conf.save(alloc, io, path);

    const loaded = try flake.FlakeSourcesConfig.load(alloc, io, path);
    try std.testing.expectEqual(@as(usize, 1), loaded.sources.len);
    try std.testing.expectEqualStrings("/a b", loaded.sources[0].path);
    try std.testing.expectEqual(@as(usize, 2), loaded.sources[0].inputs.len);
}

test "flake sources config defaults for missing or empty files" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "flake-sources-default");
    const missing = try td.sub("missing.json");
    try std.testing.expectEqual(@as(usize, 0), (try flake.FlakeSourcesConfig.load(alloc, io, missing)).sources.len);

    const empty = try td.sub("empty.json");
    try writeFileAt(empty, "  \n");
    try std.testing.expectEqual(@as(usize, 0), (try flake.FlakeSourcesConfig.load(alloc, io, empty)).sources.len);

    const bad = try td.sub("bad.json");
    try writeFileAt(bad, "{ not json");
    try std.testing.expectError(error.SyntaxError, flake.FlakeSourcesConfig.load(alloc, io, bad));
}

// ---------------------------------------------------------------------------
// Ctx

test "ctx uses an explicit config dir and expands a tilde repo" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "ctx-explicit");
    const home = try td.sub("home");
    const cfg = try td.sub("cfg");
    try cwd.createDirPath(io, home);
    try cwd.createDirPath(io, cfg);
    const home_abs = try canon(alloc, home);
    const repo = try std.fs.path.join(alloc, &.{ home_abs, "dotfiles/configma" });
    try cwd.createDirPath(io, repo);

    try writeFileAt(
        try std.fs.path.join(alloc, &.{ cfg, "config.zon" }),
        ".{ .repo = \"~/dotfiles/configma\" }",
    );

    const user = config.User{
        .name = "tester",
        .uid = std.c.geteuid(),
        .gid = std.c.getegid(),
        .home = home_abs,
    };

    const ctx = try config.Ctx.init(alloc, io, cfg, null, user);
    try std.testing.expectEqualStrings(try canon(alloc, cfg), ctx.config_dir);
    try std.testing.expectEqualStrings(try canon(alloc, repo), ctx.repo);
    try std.testing.expectEqualStrings(try canon(alloc, repo), ctx.canon_repo);
    try std.testing.expectEqualStrings(
        try std.fs.path.join(alloc, &.{ try canon(alloc, cfg), "profile.active.zon" }),
        ctx.profile_file,
    );
    try std.testing.expect(std.mem.indexOf(u8, ctx.dump_dir, "/dumps/") != null);
}

test "ctx creates the default config dir under the user's home" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "ctx-default");
    const home = try td.sub("home");
    const repo = try td.sub("repo");
    try cwd.createDirPath(io, home);
    try cwd.createDirPath(io, repo);

    const cfg = try std.fs.path.join(alloc, &.{ home, ".config/configma" });
    try writeFileAt(
        try std.fs.path.join(alloc, &.{ cfg, "config.zon" }),
        try std.fmt.allocPrint(alloc, ".{{ .repo = \"{s}\" }}", .{repo}),
    );

    const user = config.User{
        .name = "tester",
        .uid = std.c.geteuid(),
        .gid = std.c.getegid(),
        .home = home,
    };

    const ctx = try config.Ctx.init(alloc, io, null, null, user);
    try std.testing.expectEqualStrings(cfg, ctx.config_dir);
}

test "ctx rejects a missing config file" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "ctx-missing-config");
    const home = try td.sub("home");
    const cfg = try td.sub("cfg");
    try cwd.createDirPath(io, home);
    try cwd.createDirPath(io, cfg);

    const user = config.User{
        .name = "tester",
        .uid = std.c.geteuid(),
        .gid = std.c.getegid(),
        .home = home,
    };

    try std.testing.expectError(error.ConfigNotFound, config.Ctx.init(alloc, io, cfg, null, user));
}

test "ctx rejects a config dir that does not exist when overridden" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "ctx-bad-config-dir");
    const home = try td.sub("home");
    try cwd.createDirPath(io, home);

    const user = config.User{
        .name = "tester",
        .uid = std.c.geteuid(),
        .gid = std.c.getegid(),
        .home = home,
    };

    try std.testing.expectError(
        error.FileNotFound,
        config.Ctx.init(alloc, io, try td.sub("nope"), null, user),
    );
}

// ---------------------------------------------------------------------------
// users and privileges

test "user lookup" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    try std.testing.expectError(
        error.UserNotFound,
        config.User.byName(alloc, "definitely-not-a-user-xyz"),
    );

    const root = try config.User.byName(alloc, "root");
    try std.testing.expectEqual(@as(std.posix.uid_t, 0), root.uid);
    try std.testing.expect(root.home.len > 0);
}

test "privilege escalation fails without a root user" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "privilege");
    var ctx = try testCtx(alloc, td.path);

    try std.testing.expectError(error.InsufficientPrivilege, ctx.escalatePrivileges());

    const home_entry = entry.Entry{
        .src = try std.fs.path.join(alloc, &.{ ctx.canon_home_dir, "f" }),
        .relative = .{ .home = "f" },
        .dest = "/tmp/f",
    };
    try std.testing.expect(!try home_entry.needsPriv(&ctx));

    const root_entry = entry.Entry{
        .src = "/etc/passwd",
        .relative = .{ .non_home = "etc/passwd" },
        .dest = "/tmp/passwd",
    };
    try std.testing.expect(try root_entry.needsPriv(&ctx));
}

// ---------------------------------------------------------------------------
// CLI

fn parseCli(alloc: std.mem.Allocator, argv: []const []const u8) !main.Cli {
    var parser = main.Cli.Parser.init();
    const it = main.Cli.Parser.ArgsIterator.from(argv);
    return parser.parse_leaky(alloc, it);
}

fn parseCliErr(alloc: std.mem.Allocator, argv: []const []const u8) anyerror {
    var parser = main.Cli.Parser.init();
    const it = main.Cli.Parser.ArgsIterator.from(argv);
    _ = parser.parse_leaky(alloc, it) catch |err| return err;
    return error.NoError;
}

test "cli parses add" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const cli = try parseCli(alloc, &.{ "configma", "add", "-m", "env", "/x" });
    try std.testing.expect(cli.command == .add);
    try std.testing.expectEqual(@as(usize, 1), cli.command.add.src.len);
    try std.testing.expectEqualStrings("/x", cli.command.add.src[0]);
    try std.testing.expectEqualStrings("env", cli.command.add.module.?);

    const cli2 = try parseCli(alloc, &.{ "configma", "add", "a", "b", "c" });
    try std.testing.expectEqual(@as(usize, 3), cli2.command.add.src.len);
    try std.testing.expectEqualStrings("c", cli2.command.add.src[2]);
}

test "cli parses remove flags" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const cli = try parseCli(alloc, &.{ "configma", "remove", "-a", "/x" });
    try std.testing.expect(cli.command == .remove);
    try std.testing.expect(cli.command.remove.active);
    try std.testing.expect(!cli.command.remove.default);

    const cli2 = try parseCli(alloc, &.{ "configma", "remove", "-d", "/x" });
    try std.testing.expect(cli2.command.remove.default);

    const cli3 = try parseCli(alloc, &.{ "configma", "remove", "-m", "m", "/x" });
    try std.testing.expectEqualStrings("m", cli3.command.remove.module.?);
}

test "cli parses nested flake command and config dir" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const cli = try parseCli(alloc, &.{ "configma", "-c", "/cfg", "flake", "remember", "--path", "/p", "--one" });
    try std.testing.expectEqualStrings("/cfg", cli.config_dir.?);
    try std.testing.expect(cli.command == .flake);
    try std.testing.expect(cli.command.flake.command == .remember);
    try std.testing.expectEqualStrings("/p", cli.command.flake.command.remember.path);
    try std.testing.expect(cli.command.flake.command.remember.one);
}

test "cli rejects bad input" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    try std.testing.expectEqual(error.HelpRequested, parseCliErr(alloc, &.{ "configma", "--help" }));
    try std.testing.expectEqual(error.MissingArgument, parseCliErr(alloc, &.{ "configma", "add" }));
    try std.testing.expectEqual(
        error.DuplicateField,
        parseCliErr(alloc, &.{ "configma", "add", "-m", "a", "-m", "b", "/x" }),
    );
    try std.testing.expectEqual(error.UnexpectedArgument, parseCliErr(alloc, &.{ "configma", "bogus" }));
    try std.testing.expectEqual(
        error.UnexpectedArgument,
        parseCliErr(alloc, &.{ "configma", "sync", "--nope" }),
    );
}

// ---------------------------------------------------------------------------
// autostart

fn writeAutostartConfig(
    alloc: std.mem.Allocator,
    td: TestDir,
    cfg: autostart.AutoStartConfig,
) !void {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();

    try std.zon.stringify.serialize(cfg, .{ .whitespace = true }, &buf.writer);
    try writeFileAt(try td.sub("cfg/autostart.zon"), buf.written());
}

fn testAutostartEnv(alloc: std.mem.Allocator, td: TestDir) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();

    // the autostart code reads these once at the start of a run
    try env.put("XDG_STATE_HOME", try td.sub("state"));
    try env.put("XDG_RUNTIME_DIR", try td.sub("runtime"));
    return env;
}

fn latestRunDir(alloc: std.mem.Allocator, td: TestDir) ![]const u8 {
    return readLinkAt(alloc, try td.sub("state/configma/autostart/latest"));
}

fn latestSummary(alloc: std.mem.Allocator, td: TestDir) ![]const u8 {
    const run_dir = try latestRunDir(alloc, td);
    return readFileAt(alloc, try std.fs.path.join(alloc, &.{ run_dir, "summary.log" }));
}

fn latestEntryLog(
    alloc: std.mem.Allocator,
    td: TestDir,
    index: usize,
    name: []const u8,
) ![]const u8 {
    const run_dir = try latestRunDir(alloc, td);
    const file = try std.fmt.allocPrint(alloc, "{d:0>2}-{s}.log", .{ index, name });
    return readFileAt(alloc, try std.fs.path.join(alloc, &.{ run_dir, file }));
}

test "autostart runs entries in order, blocks on oneshots and logs each one" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-run");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    const order = try td.sub("order.txt");

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "first", .cmd = &.{ "sh", "-c", try std.fmt.allocPrint(alloc, "echo a >> {s}", .{order}) } },
        .{ .name = "second", .cmd = &.{ "sh", "-c", try std.fmt.allocPrint(alloc, "echo b >> {s}", .{order}) } },
        .{ .name = "failing", .cmd = &.{ "sh", "-c", "exit 3" } },
        .{ .name = "third", .cmd = &.{ "sh", "-c", try std.fmt.allocPrint(alloc, "echo c >> {s}", .{order}) } },
    } });

    try autostart.run(&ctx, &env, .{ .run = .{} });

    // order proves that oneshots block and that the failure was ignored
    try expectFileContent(alloc, order, "a\nb\nc\n");

    const summary = try latestSummary(alloc, td);
    try std.testing.expect(std.mem.indexOf(u8, summary, "failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "third") != null);

    const failing_log = try latestEntryLog(alloc, td, 2, "failing");
    try std.testing.expect(std.mem.indexOf(u8, failing_log, "# result: exit 3") != null);
}

test "autostart entries run in their configured cwd" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-cwd");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    const work = try std.fs.path.join(alloc, &.{ ctx.home_dir, "work" });
    try cwd.createDirPath(io, work);
    const work_abs = try canon(alloc, work);

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "pwd", .cwd = "~/work", .shell = "pwd > out.txt" },
        .{
            .name = "probe",
            .cwd = "~/work",
            .shell = "pwd > probe.txt",
            .wait_for = .{ .cmd = &.{ "sh", "-c", "test -f out.txt" }, .timeout_ms = 5000 },
        },
    } });

    try autostart.run(&ctx, &env, .{ .run = .{} });

    const out = try readFileAt(alloc, try std.fs.path.join(alloc, &.{ work, "out.txt" }));
    try std.testing.expectEqualStrings(work_abs, std.mem.trimEnd(u8, out, "\n"));
    const probe = try readFileAt(alloc, try std.fs.path.join(alloc, &.{ work, "probe.txt" }));
    try std.testing.expectEqualStrings(work_abs, std.mem.trimEnd(u8, probe, "\n"));
}

test "autostart entries can set environment variables" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-env");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    const work = try td.sub("work");
    try cwd.createDirPath(io, work);

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{
            .name = "one",
            .cwd = work,
            .env = &.{ "FOO=bar", "EMPTY=" },
            .shell = "echo $FOO > one.txt; echo x$EMPTY > empty.txt",
        },
        .{
            .name = "two",
            .cwd = work,
            .env = &.{"FOO=probe"},
            .wait_for = .{ .cmd = &.{ "sh", "-c", "test \"$FOO\" = probe" }, .timeout_ms = 5000 },
            .shell = "echo $FOO > two.txt",
        },
        .{
            .name = "three",
            .cwd = work,
            .shell = "echo x$FOO > three.txt",
        },
    } });

    try autostart.run(&ctx, &env, .{ .run = .{} });

    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ work, "one.txt" }), "bar\n");
    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ work, "empty.txt" }), "x\n");
    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ work, "two.txt" }), "probe\n");
    try expectFileContent(alloc, try std.fs.path.join(alloc, &.{ work, "three.txt" }), "x\n");
}

test "autostart daemon is a singleton and can be stopped" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-daemon");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "sleeper", .cmd = &.{ "sleep", "30" }, .kind = .daemon },
    } });

    // never leave the sleep behind if an assertion fails
    defer autostart.run(&ctx, &env, .{ .stop = .{ .all = true } }) catch {};

    try autostart.run(&ctx, &env, .{ .run = .{} });

    const pid_path = try td.sub("runtime/configma/autostart/sleeper.pid");
    try std.testing.expect(util.exists(io, pid_path));

    // a second run must not start a second daemon
    try autostart.run(&ctx, &env, .{ .run = .{} });
    const summary = try latestSummary(alloc, td);
    try std.testing.expect(std.mem.indexOf(u8, summary, "already_running") != null);

    try autostart.run(&ctx, &env, .{ .stop = .{ .name = "sleeper" } });
    try std.testing.expect(!util.exists(io, pid_path));
}

test "autostart wait_for gates an entry and times out" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-wait-for");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    const ready = try td.sub("ready.txt");
    try writeFileAt(ready, "x");
    const missing = try td.sub("missing.txt");

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{
            .name = "ready",
            .cmd = &.{ "sh", "-c", "exit 0" },
            .wait_for = .{ .cmd = &.{ "test", "-f", ready }, .timeout_ms = 1000 },
        },
        .{
            .name = "never",
            .cmd = &.{ "sh", "-c", "exit 0" },
            .wait_for = .{ .cmd = &.{ "test", "-f", missing }, .timeout_ms = 100 },
        },
    } });

    try autostart.run(&ctx, &env, .{ .run = .{} });

    const ready_log = try latestEntryLog(alloc, td, 0, "ready");
    try std.testing.expect(std.mem.indexOf(u8, ready_log, "wait_for: ready after") != null);

    const summary = try latestSummary(alloc, td);
    try std.testing.expect(std.mem.indexOf(u8, summary, "wait_for_failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "never") != null);
}

test "autostart reports early daemon exit and accepts forking daemons" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-daemon-exit");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "bad-daemon", .cmd = &.{ "sh", "-c", "exit 7" }, .kind = .daemon },
        .{ .name = "fork-daemon", .cmd = &.{ "sh", "-c", "exit 0" }, .kind = .daemon, .daemonizes = true },
    } });

    try autostart.run(&ctx, &env, .{ .run = .{} });

    const summary = try latestSummary(alloc, td);
    try std.testing.expect(std.mem.indexOf(u8, summary, "failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "bad-daemon") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "fork-daemon") != null);

    // neither one is left with a pidfile
    try expectNoPath(try td.sub("runtime/configma/autostart/bad-daemon.pid"));
    try expectNoPath(try td.sub("runtime/configma/autostart/fork-daemon.pid"));
}

test "autostart validates entries and selections" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-validate");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "dup", .cmd = &.{"true"} },
        .{ .name = "dup", .cmd = &.{"true"} },
    } });
    try std.testing.expectError(error.DuplicateEntryName, autostart.run(&ctx, &env, .{ .run = .{} }));

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "both", .cmd = &.{"true"}, .shell = "true" },
    } });
    try std.testing.expectError(error.ConflictingCommand, autostart.run(&ctx, &env, .{ .run = .{} }));

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "none" },
    } });
    try std.testing.expectError(error.MissingCommand, autostart.run(&ctx, &env, .{ .run = .{} }));

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "", .cmd = &.{"true"} },
    } });
    try std.testing.expectError(error.EmptyEntryName, autostart.run(&ctx, &env, .{ .run = .{} }));

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "e", .cmd = &.{"true"}, .env = &.{"NOEQUALS"} },
    } });
    try std.testing.expectError(error.InvalidEnv, autostart.run(&ctx, &env, .{ .run = .{} }));

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "wf", .cmd = &.{"true"}, .wait_for = .{ .cmd = &.{}, .timeout_ms = 10 } },
    } });
    try std.testing.expectError(error.InvalidWaitFor, autostart.run(&ctx, &env, .{ .run = .{} }));

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "ok", .cmd = &.{"true"} },
    } });
    try std.testing.expectError(error.EntryNotFound, autostart.run(&ctx, &env, .{ .run = .{ .only = "nope" } }));
    try std.testing.expectError(error.NothingSelected, autostart.run(&ctx, &env, .{ .stop = .{} }));
}

test "autostart dry run writes nothing and init creates a usable config" {
    var arena_state = arenaFor(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const td = try TestDir.init(alloc, "autostart-dry-init");
    var ctx = try testCtx(alloc, td.path);
    var env = try testAutostartEnv(alloc, td);
    defer env.deinit();

    try writeAutostartConfig(alloc, td, .{ .entries = &.{
        .{ .name = "one", .cmd = &.{ "sh", "-c", "exit 0" } },
    } });

    try autostart.run(&ctx, &env, .{ .run = .{ .@"dry-run" = true } });
    try expectNoPath(try td.sub("state"));

    try cwd.deleteFile(io, try td.sub("cfg/autostart.zon"));
    try autostart.run(&ctx, &env, .init);
    try std.testing.expect(util.exists(io, try td.sub("cfg/autostart.zon")));

    // the generated config parses (and dry run does not spawn anything from it)
    try autostart.run(&ctx, &env, .{ .run = .{ .@"dry-run" = true } });
}
