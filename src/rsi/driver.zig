const std = @import("std");

pub const Verdict = enum { a, b, baseline };

pub const MetaWrite = enum { none, win_a, win_b, loss_a, loss_b, loss_both };

pub const Commit = struct {
    push: bool,
    meta: MetaWrite,
};

/// Trim space, tab, CR, and LF, then one surrounding pair of double quotes.
pub fn parseVerdict(text: []const u8) error{BadVerdict}!Verdict {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const bare = if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"')
        std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n")
    else
        trimmed;
    if (std.mem.eql(u8, bare, "a")) return .a;
    if (std.mem.eql(u8, bare, "b")) return .b;
    if (std.mem.eql(u8, bare, "baseline")) return .baseline;
    return error.BadVerdict;
}

pub fn commitOutcome(verdict: Verdict, real_run_ok: bool) Commit {
    return switch (verdict) {
        .baseline => .{ .push = false, .meta = .loss_both },
        .a => if (real_run_ok)
            .{ .push = true, .meta = .win_a }
        else
            .{ .push = false, .meta = .loss_a },
        .b => if (real_run_ok)
            .{ .push = true, .meta = .win_b }
        else
            .{ .push = false, .meta = .loss_b },
    };
}

/// Argv for `git worktree add --detach <dest>`. Does not run git.
pub fn worktreeArgv(dest: []const u8) [5][]const u8 {
    return .{ "git", "worktree", "add", "--detach", dest };
}

const skipped_dirs = [_][]const u8{
    ".git",
    "node_modules",
    "zig-out",
    ".zig-cache",
    ".zharness",
};

fn isSkippedDir(name: []const u8) bool {
    for (skipped_dirs) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;

/// True when `<cwd>/.git` exists. Does not run git.
pub fn isGitRepo(cwd_path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const git = std.fmt.bufPrint(&buf, "{s}/.git", .{cwd_path}) catch return false;
    if (git.len + 1 > buf.len) return false;
    buf[git.len] = 0;
    return access(buf[0..git.len :0].ptr, 0) == 0;
}

/// Copy `src` into `dest`, skipping dependency and VCS directories.
/// Returns `error.Overlaps` when `src` and `dest` are the same path.
/// Deletes `dest` and returns `error.TooLarge` when copied file bytes exceed `max_bytes`.
pub fn copyTree(
    alloc: std.mem.Allocator,
    io: std.Io,
    src: []const u8,
    dest: []const u8,
    max_bytes: usize,
) !void {
    if (pathsEqual(src, dest)) return error.Overlaps;
    var copied: usize = 0;
    copyDir(alloc, io, src, dest, max_bytes, &copied) catch |err| {
        if (!pathsEqual(dest, src)) removeTree(io, dest);
        return err;
    };
}

const Listed = struct {
    name: []u8,
    is_dir: bool,
};

fn copyDir(
    alloc: std.mem.Allocator,
    io: std.Io,
    src: []const u8,
    dest: []const u8,
    max_bytes: usize,
    copied: *usize,
) !void {
    // List `src` before creating `dest`, so a dest inside src is not copied into itself.
    const listed = try listEntries(alloc, io, src);
    defer {
        for (listed) |item| alloc.free(item.name);
        alloc.free(listed);
    }

    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, dest);

    for (listed) |item| {
        if (std.mem.eql(u8, item.name, ".") or std.mem.eql(u8, item.name, "..")) continue;
        const child_src = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ src, item.name });
        defer alloc.free(child_src);
        const child_dest = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dest, item.name });
        defer alloc.free(child_dest);
        if (pathsEqual(child_src, dest)) continue;

        if (item.is_dir) {
            if (isSkippedDir(item.name)) continue;
            try copyDir(alloc, io, child_src, child_dest, max_bytes, copied);
        } else {
            try copyFileBounded(alloc, io, child_src, child_dest, max_bytes, copied);
        }
    }
}

fn listEntries(alloc: std.mem.Allocator, io: std.Io, src: []const u8) ![]Listed {
    var dir = try std.Io.Dir.openDir(std.Io.Dir.cwd(), io, src, .{ .iterate = true });
    defer dir.close(io);

    var items: std.ArrayList(Listed) = .empty;
    errdefer {
        for (items.items) |item| alloc.free(item.name);
        items.deinit(alloc);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory and entry.kind != .file) continue;
        const name = try alloc.dupe(u8, entry.name);
        items.append(alloc, .{
            .name = name,
            .is_dir = entry.kind == .directory,
        }) catch |err| {
            alloc.free(name);
            return err;
        };
    }
    return try items.toOwnedSlice(alloc);
}

fn copyFileBounded(
    alloc: std.mem.Allocator,
    io: std.Io,
    src_file: []const u8,
    dest_file: []const u8,
    max_bytes: usize,
    copied: *usize,
) !void {
    const room = max_bytes - copied.*;
    const limit: std.Io.Limit = if (room == std.math.maxInt(usize)) .unlimited else .limited(room + 1);
    const cwd = std.Io.Dir.cwd();
    const bytes = std.Io.Dir.readFileAlloc(cwd, io, src_file, alloc, limit) catch |err| switch (err) {
        error.StreamTooLong => return error.TooLarge,
        else => |e| return e,
    };
    defer alloc.free(bytes);
    if (copied.* + bytes.len > max_bytes) return error.TooLarge;
    try std.Io.Dir.writeFile(cwd, io, .{ .sub_path = dest_file, .data = bytes });
    copied.* += bytes.len;
}

fn pathsEqual(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "/"), std.mem.trimEnd(u8, b, "/"));
}

fn removeTree(io: std.Io, abs: []const u8) void {
    const slash = std.mem.lastIndexOfScalar(u8, abs, '/') orelse return;
    if (slash == 0) return;
    var parent = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, abs[0..slash], .{}) catch return;
    defer parent.close(io);
    std.Io.Dir.deleteTree(parent, io, abs[slash + 1 ..]) catch {};
}

test "parseVerdict accepts a, b, or baseline" {
    try std.testing.expectEqual(Verdict.a, try parseVerdict("a"));
    try std.testing.expectEqual(Verdict.b, try parseVerdict("b"));
    try std.testing.expectEqual(Verdict.baseline, try parseVerdict("baseline"));
    try std.testing.expectError(error.BadVerdict, parseVerdict("maybe"));
    try std.testing.expectEqual(Verdict.a, try parseVerdict(" \t\"a\"\r\n"));
    try std.testing.expectEqual(Verdict.baseline, try parseVerdict("\"baseline\""));
}

test "commitOutcome pushes a winner only when the real run succeeds" {
    const ok = commitOutcome(.a, true);
    try std.testing.expect(ok.push);
    try std.testing.expectEqual(MetaWrite.win_a, ok.meta);

    const bad = commitOutcome(.a, false);
    try std.testing.expect(!bad.push);
    try std.testing.expectEqual(MetaWrite.loss_a, bad.meta);

    const base = commitOutcome(.baseline, true);
    try std.testing.expect(!base.push);
    try std.testing.expectEqual(MetaWrite.loss_both, base.meta);

    const ok_b = commitOutcome(.b, true);
    try std.testing.expect(ok_b.push);
    try std.testing.expectEqual(MetaWrite.win_b, ok_b.meta);

    const bad_b = commitOutcome(.b, false);
    try std.testing.expect(!bad_b.push);
    try std.testing.expectEqual(MetaWrite.loss_b, bad_b.meta);
}

// ── tests ───────────────────────────────────────────────────────────────────

var env_counter: u32 = 0;

extern "c" fn time(tloc: ?*c_long) c_long;

fn nowSecs() i64 {
    return @intCast(time(null));
}

const TestDir = struct {
    t: std.Io.Threaded,
    dir: []u8,

    pub fn setup(alloc: std.mem.Allocator) !TestDir {
        env_counter += 1;
        var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
        const dir = try std.fmt.allocPrint(alloc, "/tmp/zh_probe_{d}_{d}", .{ nowSecs(), env_counter });
        errdefer alloc.free(dir);
        try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), t.io(), dir);
        return .{ .t = t, .dir = dir };
    }

    pub fn teardown(self: *TestDir, alloc: std.mem.Allocator) void {
        defer self.t.deinit();
        defer alloc.free(self.dir);
        const slash = std.mem.lastIndexOfScalar(u8, self.dir, '/') orelse return;
        const cwd = std.Io.Dir.cwd();
        var parent = std.Io.Dir.openDir(cwd, self.t.io(), self.dir[0..slash], .{}) catch return;
        defer parent.close(self.t.io());
        std.Io.Dir.deleteTree(parent, self.t.io(), self.dir[slash + 1 ..]) catch {};
    }

    pub fn io(self: *TestDir) std.Io {
        return self.t.io();
    }

    pub fn writeFile(self: *TestDir, rel: []const u8, data: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        const full = try std.fs.path.join(std.heap.page_allocator, &.{ self.dir, rel });
        defer std.heap.page_allocator.free(full);
        if (std.fs.path.dirname(full)) |parent| {
            try std.Io.Dir.createDirPath(cwd, self.io(), parent);
        }
        try std.Io.Dir.writeFile(cwd, self.io(), .{ .sub_path = full, .data = data });
    }

    pub fn fileExists(self: *TestDir, rel: []const u8) bool {
        const full = std.fs.path.join(std.heap.page_allocator, &.{ self.dir, rel }) catch return false;
        defer std.heap.page_allocator.free(full);
        _ = std.Io.Dir.statFile(std.Io.Dir.cwd(), self.io(), full, .{}) catch return false;
        return true;
    }
};

test "worktreeArgv is git worktree add --detach" {
    const argv = worktreeArgv("/tmp/zh_probe");
    try std.testing.expectEqualStrings("git", argv[0]);
    try std.testing.expectEqualStrings("worktree", argv[1]);
    try std.testing.expectEqualStrings("add", argv[2]);
    try std.testing.expectEqualStrings("--detach", argv[3]);
    try std.testing.expectEqualStrings("/tmp/zh_probe", argv[4]);
}

test "copyTree skips excluded directory names" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    try env.writeFile("keep.txt", "ok");
    try env.writeFile("node_modules/secret.txt", "no");
    try env.writeFile(".git/config", "no");
    try env.writeFile("zig-out/bin/zh", "no");
    try env.writeFile(".zig-cache/h/foo", "no");
    try env.writeFile(".zharness/rsi/last.json", "no");
    const dest = try std.fmt.allocPrint(alloc, "{s}/dest", .{env.dir});
    defer alloc.free(dest);
    try copyTree(alloc, env.io(), env.dir, dest, 1024 * 1024);
    try std.testing.expect(env.fileExists("dest/keep.txt"));
    try std.testing.expect(!env.fileExists("dest/node_modules/secret.txt"));
    try std.testing.expect(!env.fileExists("dest/.git/config"));
    try std.testing.expect(!env.fileExists("dest/zig-out/bin/zh"));
    try std.testing.expect(!env.fileExists("dest/.zig-cache/h/foo"));
    try std.testing.expect(!env.fileExists("dest/.zharness/rsi/last.json"));
}

test "copyTree refuses to copy a directory onto itself" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    try env.writeFile("keep.txt", "ok");
    try std.testing.expectError(error.Overlaps, copyTree(alloc, env.io(), env.dir, env.dir, 1));
    try std.testing.expect(env.fileExists("keep.txt"));

    const slashed = try std.fmt.allocPrint(alloc, "{s}/", .{env.dir});
    defer alloc.free(slashed);
    try std.testing.expectError(error.Overlaps, copyTree(alloc, env.io(), slashed, env.dir, 1));
    try std.testing.expect(env.fileExists("keep.txt"));
}

test "copyTree deletes dest when copied bytes exceed max_bytes" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    try env.writeFile("keep.txt", "ok");
    const dest = try std.fmt.allocPrint(alloc, "{s}/dest", .{env.dir});
    defer alloc.free(dest);
    try std.testing.expectError(error.TooLarge, copyTree(alloc, env.io(), env.dir, dest, 1));
    try std.testing.expect(!env.fileExists("dest/keep.txt"));
    try std.testing.expect(!env.fileExists("dest"));
}

test "isGitRepo is true when cwd/.git exists" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    try std.testing.expect(!isGitRepo(env.dir));
    try env.writeFile(".git/config", "no");
    try std.testing.expect(isGitRepo(env.dir));
}
