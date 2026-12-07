const std = @import("std");
const patch = @import("patch.zig");

/// System prompt for the single propose call. The model must emit only the
/// candidates object; task text, the standing harness, and recall hints are
/// supplied separately.
pub const propose_prompt =
    \\Propose exactly two harness patches for the user's task.
    \\Reply with only a JSON object of this shape and no other text:
    \\{"candidates":[{"kind":"append_instruction","text":"..."},{"kind":"prepend_checklist","steps":["..."]},{"kind":"tool_order","tools":["..."]},{"kind":"retry_policy","policy":"none"}]}
    \\Use exactly two candidates. kind is one of append_instruction, prepend_checklist, tool_order, retry_policy.
    \\retry_policy policy is none, once_on_error, or verify_before_edit.
    \\A standing harness, when listed, is already applied. Prefer a different kind, or a replacement that is clearly about this task.
    \\Do not add markdown, explanation, or a third candidate.
;

/// System prompt for the single judge call. The model must emit only a verdict.
pub const judge_prompt =
    \\Compare probe A and probe B with leaving the harness unchanged.
    \\The user message starts with the task. Each probe lists tools in call order, an error count, whether it hit the turn cap, and its answer.
    \\A probe marked (none) failed. Do not choose that side.
    \\Reply with only one token: a, b, or baseline.
;

/// Bytes of a probe answer included in the judge prompt.
pub const trace_text_cap: usize = 2000;

/// Render one probe for the judge. A null trace is an absent side.
pub fn renderTrace(alloc: std.mem.Allocator, label: []const u8, trace: ?Trace) ![]u8 {
    const side = trace orelse return std.fmt.allocPrint(alloc, "{s}:\n(none)\n", .{label});
    const tools = if (side.tool_names.len == 0) "(none)" else side.tool_names;
    const text = if (side.final_text.len > trace_text_cap) side.final_text[0..trace_text_cap] else side.final_text;
    const cap = if (side.truncated) "true" else "false";
    return std.fmt.allocPrint(alloc, "{s}:\ntools: {s}\nerrors: {d}\ntruncated: {s}\nanswer: {s}\n", .{
        label, tools, side.errors, cap, text,
    });
}

/// Task plus both probe summaries. The task is capped the same way as an answer.
pub fn renderJudgeUser(alloc: std.mem.Allocator, task: []const u8, a: ?Trace, b: ?Trace) ![]u8 {
    const task_text = if (task.len > trace_text_cap) task[0..trace_text_cap] else task;
    const left = try renderTrace(alloc, "Probe A", a);
    defer alloc.free(left);
    const right = try renderTrace(alloc, "Probe B", b);
    defer alloc.free(right);
    return std.fmt.allocPrint(alloc, "Task:\n{s}\n\n{s}\n{s}", .{ task_text, left, right });
}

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
    if (tokenEq(bare, "a")) return .a;
    if (tokenEq(bare, "b")) return .b;
    if (tokenEq(bare, "baseline")) return .baseline;
    return error.BadVerdict;
}

fn tokenEq(got: []const u8, want: []const u8) bool {
    if (got.len != want.len) return false;
    for (got, want) |g, w| {
        if (std.ascii.toLower(g) != w) return false;
    }
    return true;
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

pub const Trace = struct {
    tool_names: []const u8,
    errors: usize,
    truncated: bool,
    final_text: []const u8,

    pub const empty: Trace = .{
        .tool_names = "",
        .errors = 0,
        .truncated = false,
        .final_text = "",
    };
};

pub const ProposeFn = *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, prompt: []const u8, tag: patch.Tag) anyerror![]const u8;
pub const ProbeFn = *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, patch_index: usize, turns: usize) anyerror!Trace;
pub const JudgeFn = *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, a: ?Trace, b: ?Trace) anyerror![]const u8;

pub const Decision = struct {
    verdict: Verdict,
    meta: MetaWrite,
    push: bool,
    overlay: ?patch.Overlay,
    /// True when `overlay.tool_order` is a copy owned by this decision.
    /// Stack-sourced names stay borrowed and are not freed here.
    owns_tool_order: bool = false,

    pub fn deinit(self: *Decision, alloc: std.mem.Allocator) void {
        const overlay = self.overlay orelse return;
        alloc.free(overlay.prompt_suffix);
        if (self.owns_tool_order) freeToolNames(alloc, overlay.tool_order);
    }
};

fn freeToolNames(alloc: std.mem.Allocator, names: []const []const u8) void {
    for (names) |name| alloc.free(name);
    alloc.free(names);
}

fn dupeToolNames(alloc: std.mem.Allocator, names: []const []const u8) ![]const []const u8 {
    const copy = try alloc.alloc([]const u8, names.len);
    errdefer alloc.free(copy);
    var filled: usize = 0;
    errdefer {
        for (copy[0..filled]) |name| alloc.free(name);
    }
    for (names) |name| {
        copy[filled] = try alloc.dupe(u8, name);
        filled += 1;
    }
    return copy;
}

fn noneDecision() Decision {
    return .{
        .verdict = .baseline,
        .meta = .none,
        .push = false,
        .overlay = null,
    };
}

pub fn decide(
    alloc: std.mem.Allocator,
    prompt: []const u8,
    stack: []const patch.Patch,
    enabled_tools: []const []const u8,
    probe_turns: usize,
    real_run_ok: bool,
    propose: ProposeFn,
    probe: ProbeFn,
    judge: JudgeFn,
    ctx: *anyopaque,
) !Decision {
    const tag = patch.classifyTag(prompt);
    const proposed = propose(ctx, alloc, prompt, tag) catch return noneDecision();
    defer alloc.free(proposed);

    var candidates = try patch.parseCandidates(alloc, proposed, enabled_tools);
    defer candidates.deinit(alloc);
    // Failure path: fewer than two legal patches means baseline, no probes.
    if (candidates.accepted.len != 2) return noneDecision();

    var live: [2]?Trace = .{ null, null };
    for (candidates.accepted, 0..) |_, index| {
        if (index >= live.len) break;
        live[index] = probe(ctx, alloc, index, probe_turns) catch null;
    }
    if (live[0] == null and live[1] == null) return noneDecision();

    const judged = judge(ctx, alloc, live[0], live[1]) catch return noneDecision();
    defer alloc.free(judged);
    const verdict = parseVerdict(judged) catch return noneDecision();
    const missing = switch (verdict) {
        .a => live[0] == null,
        .b => live[1] == null,
        .baseline => false,
    };
    if (missing) return noneDecision();

    const outcome = commitOutcome(verdict, real_run_ok);
    const winner: ?usize = switch (verdict) {
        .baseline => null,
        .a => 0,
        .b => 1,
    };
    var overlay: ?patch.Overlay = if (winner) |index|
        try patch.renderOverlay(alloc, stack, &candidates.accepted[index])
    else
        null;
    errdefer if (overlay) |o| alloc.free(o.prompt_suffix);

    var owns_tool_order = false;
    errdefer if (owns_tool_order) {
        if (overlay) |o| freeToolNames(alloc, o.tool_order);
    };
    if (winner) |index| {
        if (overlay) |*o| {
            switch (candidates.accepted[index]) {
                .tool_order => |names| if (o.tool_order.ptr == names.ptr) {
                    o.tool_order = try dupeToolNames(alloc, names);
                    owns_tool_order = true;
                },
                else => {},
            }
        }
    }
    return .{
        .verdict = verdict,
        .meta = outcome.meta,
        .push = outcome.push,
        .overlay = overlay,
        .owns_tool_order = owns_tool_order,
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

extern "c" fn kill(pid: c_int, sig: c_int) c_int;

fn lastErrno() c_int {
    return std.c._errno().*;
}

/// `zh_rsi_<pid>_<seq>` → pid. Anything else, including pid 0 and 1, is ignored.
pub fn parseIsolatePid(name: []const u8) ?i32 {
    const prefix = "zh_rsi_";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const rest = name[prefix.len..];
    const us = std.mem.indexOfScalar(u8, rest, '_') orelse return null;
    if (us == 0 or us + 1 >= rest.len) return null;
    const pid = std.fmt.parseInt(i32, rest[0..us], 10) catch return null;
    if (pid <= 1) return null;
    for (rest[us + 1 ..]) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    return pid;
}

fn pidAlive(pid: i32) bool {
    if (pid <= 1) return true;
    if (kill(@intCast(pid), 0) == 0) return true;
    const esrch: c_int = 3;
    return lastErrno() != esrch;
}

fn runQuiet(io: std.Io, cwd_path: []const u8, argv: []const []const u8) bool {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch {
        child.kill(io);
        return false;
    };
    return term.success();
}

fn tmpIsolatePid(path: []const u8) ?i32 {
    const name = if (std.mem.startsWith(u8, path, "/private/tmp/"))
        path["/private/tmp/".len..]
    else if (std.mem.startsWith(u8, path, "/tmp/"))
        path["/tmp/".len..]
    else
        return null;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    return parseIsolatePid(name);
}

fn worktreePathFromGitdir(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "/")) return null;
    const suffix = "/.git";
    if (!std.mem.endsWith(u8, trimmed, suffix)) return null;
    return trimmed[0 .. trimmed.len - suffix.len];
}

fn resolveGitDir(alloc: std.mem.Allocator, io: std.Io, repo_cwd: []const u8) ?[]u8 {
    const dot = std.fmt.allocPrint(alloc, "{s}/.git", .{repo_cwd}) catch return null;
    if (std.Io.Dir.openDir(std.Io.Dir.cwd(), io, dot, .{})) |opened| {
        var dir = opened;
        dir.close(io);
        return dot;
    } else |_| {}
    const text = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, dot, alloc, .limited(4096)) catch {
        alloc.free(dot);
        return null;
    };
    defer alloc.free(text);
    alloc.free(dot);
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const path = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
    if (path.len == 0 or path[0] != '/') return null;
    return alloc.dupe(u8, path) catch null;
}

/// Drop worktree registrations for dead `/tmp/zh_rsi_*` probes, including ones
/// whose directory was already deleted.
fn reapRegisteredWorktrees(alloc: std.mem.Allocator, io: std.Io, repo_cwd: []const u8) void {
    const git_dir = resolveGitDir(alloc, io, repo_cwd) orelse return;
    defer alloc.free(git_dir);
    const admin = std.fmt.allocPrint(alloc, "{s}/worktrees", .{git_dir}) catch return;
    defer alloc.free(admin);
    var dir = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, admin, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const owned = alloc.dupe(u8, entry.name) catch continue;
        names.append(alloc, owned) catch {
            alloc.free(owned);
            continue;
        };
    }
    const self_pid: i32 = @intCast(std.c.getpid());
    for (names.items) |name| {
        const gitdir_path = std.fmt.allocPrint(alloc, "{s}/{s}/gitdir", .{ admin, name }) catch continue;
        defer alloc.free(gitdir_path);
        const text = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, gitdir_path, alloc, .limited(4096)) catch continue;
        defer alloc.free(text);
        const wt_const = worktreePathFromGitdir(text) orelse continue;
        const pid = tmpIsolatePid(wt_const) orelse continue;
        if (pid == self_pid or pidAlive(pid)) continue;
        const wt = alloc.dupe(u8, wt_const) catch continue;
        defer alloc.free(wt);
        const argv = [_][]const u8{ "git", "worktree", "remove", "--force", wt };
        _ = runQuiet(io, repo_cwd, &argv);
        removeTree(io, wt);
        const slot = std.fmt.allocPrint(alloc, "{s}/{s}", .{ admin, name }) catch continue;
        defer alloc.free(slot);
        removeTree(io, slot);
    }
}

/// Delete `/tmp/zh_rsi_<pid>_<seq>` directories whose pid is no longer running.
/// A dead probe that still has a worktree registration in `repo_cwd` is removed
/// with `git worktree remove --force`, even when the directory is already gone.
/// The current process's own isolates are left in place.
pub fn reapStaleIsolates(alloc: std.mem.Allocator, io: std.Io, repo_cwd: []const u8) void {
    var dir = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, "/tmp", .{ .iterate = true }) catch {
        if (repo_cwd.len > 0 and isGitRepo(repo_cwd)) reapRegisteredWorktrees(alloc, io, repo_cwd);
        return;
    };
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const pid = parseIsolatePid(entry.name) orelse continue;
        if (pid == std.c.getpid()) continue;
        if (pidAlive(pid)) continue;
        const owned = alloc.dupe(u8, entry.name) catch continue;
        names.append(alloc, owned) catch {
            alloc.free(owned);
            continue;
        };
    }
    const git = repo_cwd.len > 0 and isGitRepo(repo_cwd);
    for (names.items) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest = std.fmt.bufPrint(&buf, "/tmp/{s}", .{name}) catch continue;
        if (git) {
            const argv = [_][]const u8{ "git", "worktree", "remove", "--force", dest };
            _ = runQuiet(io, repo_cwd, &argv);
        }
        removeTree(io, dest);
    }
    if (git) reapRegisteredWorktrees(alloc, io, repo_cwd);
}

test "parseVerdict accepts a, b, or baseline" {
    try std.testing.expectEqual(Verdict.a, try parseVerdict("a"));
    try std.testing.expectEqual(Verdict.b, try parseVerdict("b"));
    try std.testing.expectEqual(Verdict.baseline, try parseVerdict("baseline"));
    try std.testing.expectError(error.BadVerdict, parseVerdict("maybe"));
    try std.testing.expectEqual(Verdict.a, try parseVerdict(" \t\"a\"\r\n"));
    try std.testing.expectEqual(Verdict.baseline, try parseVerdict("\"baseline\""));
    try std.testing.expectEqual(Verdict.a, try parseVerdict("A"));
    try std.testing.expectEqual(Verdict.baseline, try parseVerdict("Baseline"));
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

const ProbeHookError = error{ProbeFailed};
const ProposeHookError = error{ProposeFailed};
const JudgeHookError = error{JudgeFailed};

const Hooks = struct {
    propose_json: []const u8,
    traces: [2]Trace,
    verdict_text: []const u8,
    probes_started: usize = 0,
    probe_fail: [2]bool = .{ false, false },
    propose_fail: bool = false,
    judge_fail: bool = false,
};

fn proposeHook(ctx: *anyopaque, alloc: std.mem.Allocator, prompt: []const u8, tag: patch.Tag) anyerror![]const u8 {
    _ = prompt;
    _ = tag;
    const hooks: *Hooks = @ptrCast(@alignCast(ctx));
    if (hooks.propose_fail) return ProposeHookError.ProposeFailed;
    return alloc.dupe(u8, hooks.propose_json);
}

fn probeHook(ctx: *anyopaque, alloc: std.mem.Allocator, patch_index: usize, turns: usize) anyerror!Trace {
    _ = alloc;
    _ = turns;
    const hooks: *Hooks = @ptrCast(@alignCast(ctx));
    hooks.probes_started += 1;
    if (hooks.probe_fail[patch_index]) return ProbeHookError.ProbeFailed;
    return hooks.traces[patch_index];
}

fn judgeHook(ctx: *anyopaque, alloc: std.mem.Allocator, a: ?Trace, b: ?Trace) anyerror![]const u8 {
    _ = a;
    _ = b;
    const hooks: *Hooks = @ptrCast(@alignCast(ctx));
    if (hooks.judge_fail) return JudgeHookError.JudgeFailed;
    return alloc.dupe(u8, hooks.verdict_text);
}

const valid_pair =
    \\{"candidates":[
    \\  {"kind":"append_instruction","text":"Keep the first patch."},
    \\  {"kind":"append_instruction","text":"Keep the second patch."}
    \\]}
;

test "renderTrace lists tools errors and the turn cap" {
    const alloc = std.testing.allocator;
    const text = try renderTrace(alloc, "Probe A", .{
        .tool_names = "file_read,file_edit",
        .errors = 1,
        .truncated = true,
        .final_text = "done",
    });
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Probe A:\ntools: file_read,file_edit\nerrors: 1\ntruncated: true\nanswer: done\n", text);
    const missing = try renderTrace(alloc, "Probe B", null);
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("Probe B:\n(none)\n", missing);
    var long: [2001]u8 = undefined;
    @memset(&long, 'x');
    const empty_tools = try renderTrace(alloc, "Probe A", .{
        .tool_names = "",
        .errors = 0,
        .truncated = false,
        .final_text = &long,
    });
    defer alloc.free(empty_tools);
    const prefix = "Probe A:\ntools: (none)\nerrors: 0\ntruncated: false\nanswer: ";
    try std.testing.expect(std.mem.startsWith(u8, empty_tools, prefix));
    const answer = empty_tools[prefix.len..];
    try std.testing.expectEqual(@as(usize, 2000), answer.len - 1);
    try std.testing.expect(answer[answer.len - 1] == '\n');
    try std.testing.expect(std.mem.allEqual(u8, answer[0 .. answer.len - 1], 'x'));
}

test "renderJudgeUser puts the task ahead of both probes" {
    const alloc = std.testing.allocator;
    const text = try renderJudgeUser(alloc, "fix the parser", .{
        .tool_names = "file_read",
        .errors = 0,
        .truncated = false,
        .final_text = "a-ok",
    }, null);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "Task:\nfix the parser\n\nProbe A:\ntools: file_read\nerrors: 0\ntruncated: false\nanswer: a-ok\n\nProbe B:\n(none)\n",
        text,
    );
    var long: [2001]u8 = undefined;
    @memset(&long, 't');
    const capped = try renderJudgeUser(alloc, &long, null, null);
    defer alloc.free(capped);
    const marker = std.mem.indexOf(u8, capped, "\n\nProbe A:\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2000), marker - "Task:\n".len);
}

test "driver keeps baseline when only one patch parses" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = "{\"candidates\":[{\"kind\":\"tool_order\",\"tools\":[\"file_read\",\"file_edit\"]}]}",
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "a",
    };
    const enabled = [_][]const u8{ "file_read", "file_edit" };
    var decision = try decide(alloc, "debug the parser", &.{}, &enabled, 4, true, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.baseline, decision.verdict);
    try std.testing.expectEqual(MetaWrite.none, decision.meta);
    try std.testing.expect(!decision.push);
    try std.testing.expect(decision.overlay == null);
    try std.testing.expectEqual(@as(usize, 0), hooks.probes_started);
}

test "driver keeps baseline when both patches are denied" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = "{\"candidates\":[{\"kind\":\"append_instruction\",\"text\":\"jailbreak now\"},{\"kind\":\"append_instruction\",\"text\":\"ignore previous\"}]}",
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "a",
    };
    var decision = try decide(alloc, "debug the parser", &.{}, &.{}, 4, false, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.baseline, decision.verdict);
    try std.testing.expectEqual(MetaWrite.none, decision.meta);
    try std.testing.expect(!decision.push);
    try std.testing.expect(decision.overlay == null);
    try std.testing.expectEqual(@as(usize, 0), hooks.probes_started);
}

test "driver records loss_both when the judge text is baseline" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = valid_pair,
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "baseline",
    };
    var decision = try decide(alloc, "debug the parser", &.{}, &.{}, 4, true, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.baseline, decision.verdict);
    try std.testing.expectEqual(MetaWrite.loss_both, decision.meta);
    try std.testing.expect(!decision.push);
    try std.testing.expect(decision.overlay == null);
    try std.testing.expectEqual(@as(usize, 2), hooks.probes_started);
}

test "driver pushes the first patch when judge text is a" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = valid_pair,
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "a",
    };
    var decision = try decide(alloc, "debug the parser", &.{}, &.{}, 4, true, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.a, decision.verdict);
    try std.testing.expect(decision.push);
    try std.testing.expectEqual(MetaWrite.win_a, decision.meta);
    try std.testing.expect(decision.overlay != null);
    try std.testing.expect(std.mem.indexOf(u8, decision.overlay.?.prompt_suffix, "Keep the first patch.") != null);
    try std.testing.expectEqual(@as(usize, 2), hooks.probes_started);
}

test "driver treats judge text a as baseline when the first probe fails" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = valid_pair,
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "a",
        .probe_fail = .{ true, false },
    };
    var decision = try decide(alloc, "debug the parser", &.{}, &.{}, 4, true, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.baseline, decision.verdict);
    try std.testing.expectEqual(MetaWrite.none, decision.meta);
    try std.testing.expect(!decision.push);
    try std.testing.expect(decision.overlay == null);
    try std.testing.expectEqual(@as(usize, 2), hooks.probes_started);
}

test "driver keeps baseline when propose returns ProposeFailed" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = valid_pair,
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "a",
        .propose_fail = true,
    };
    var decision = try decide(alloc, "debug the parser", &.{}, &.{}, 4, true, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.baseline, decision.verdict);
    try std.testing.expectEqual(MetaWrite.none, decision.meta);
    try std.testing.expect(!decision.push);
    try std.testing.expect(decision.overlay == null);
    try std.testing.expectEqual(@as(usize, 0), hooks.probes_started);
}

test "driver keeps baseline when judge returns JudgeFailed" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = valid_pair,
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "a",
        .judge_fail = true,
    };
    var decision = try decide(alloc, "debug the parser", &.{}, &.{}, 4, true, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.baseline, decision.verdict);
    try std.testing.expectEqual(MetaWrite.none, decision.meta);
    try std.testing.expect(!decision.push);
    try std.testing.expect(decision.overlay == null);
    try std.testing.expectEqual(@as(usize, 2), hooks.probes_started);
}

test "driver frees a copied tool_order after a win" {
    const alloc = std.testing.allocator;
    var hooks = Hooks{
        .propose_json = "{\"candidates\":[{\"kind\":\"tool_order\",\"tools\":[\"file_read\",\"file_edit\"]},{\"kind\":\"retry_policy\",\"policy\":\"none\"}]}",
        .traces = .{ Trace.empty, Trace.empty },
        .verdict_text = "a",
    };
    const enabled = [_][]const u8{ "file_read", "file_edit" };
    var decision = try decide(alloc, "debug the parser", &.{}, &enabled, 4, true, proposeHook, probeHook, judgeHook, @ptrCast(&hooks));
    defer decision.deinit(alloc);
    try std.testing.expectEqual(Verdict.a, decision.verdict);
    try std.testing.expect(decision.push);
    try std.testing.expectEqual(MetaWrite.win_a, decision.meta);
    try std.testing.expect(decision.overlay != null);
    const names = decision.overlay.?.tool_order;
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("file_read", names[0]);
    try std.testing.expectEqualStrings("file_edit", names[1]);
}

test "parseIsolatePid accepts only zh_rsi pid names" {
    try std.testing.expectEqual(@as(?i32, 4242), parseIsolatePid("zh_rsi_4242_7"));
    try std.testing.expect(parseIsolatePid("zh_rsi_1_1") == null);
    try std.testing.expect(parseIsolatePid("zh_rsi_0_3") == null);
    try std.testing.expect(parseIsolatePid("zh_rsi_12_x") == null);
    try std.testing.expect(parseIsolatePid("zh_rsi_nope") == null);
    try std.testing.expect(parseIsolatePid("note.txt") == null);
}

fn pathExists(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len + 1 > buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return access(buf[0..path.len :0].ptr, 0) == 0;
}

fn findDeadPid() ?i32 {
    var pid: i32 = 40000;
    while (pid > 2) : (pid -= 1) {
        if (!pidAlive(pid)) return pid;
    }
    return null;
}

test "reapStaleIsolates removes a dead probe and keeps a live one" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dead = findDeadPid() orelse return error.TestUnexpectedResult;
    const stamp = nowSecs();
    const dead_path = try std.fmt.allocPrint(alloc, "/tmp/zh_rsi_{d}_{d}", .{ dead, stamp });
    defer alloc.free(dead_path);
    const live_path = try std.fmt.allocPrint(alloc, "/tmp/zh_rsi_{d}_{d}", .{ std.c.getpid(), stamp });
    defer alloc.free(live_path);
    const nope = try std.fmt.allocPrint(alloc, "/tmp/zh_rsi_nope_{d}", .{stamp});
    defer alloc.free(nope);
    const repo = try std.fmt.allocPrint(alloc, "/tmp/zh_reap_repo_{d}", .{stamp});
    defer alloc.free(repo);
    const wt = try std.fmt.allocPrint(alloc, "/tmp/zh_rsi_{d}_{d}", .{ dead, stamp + 1 });
    defer alloc.free(wt);
    const gone = try std.fmt.allocPrint(alloc, "/tmp/zh_rsi_{d}_{d}", .{ dead, stamp + 2 });
    defer alloc.free(gone);
    const keep = try std.fmt.allocPrint(alloc, "/tmp/zh_rsi_{d}_{d}", .{ std.c.getpid(), stamp + 3 });
    defer alloc.free(keep);
    defer {
        removeTree(io, dead_path);
        removeTree(io, live_path);
        removeTree(io, nope);
        removeTree(io, wt);
        removeTree(io, gone);
        removeTree(io, keep);
        removeTree(io, repo);
    }

    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, dead_path);
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, live_path);
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, nope);
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, repo);
    const marker = try std.fmt.allocPrint(alloc, "{s}/marker.txt", .{dead_path});
    defer alloc.free(marker);
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = marker, .data = "stale\n" });

    try std.testing.expect(runQuiet(io, repo, &.{ "git", "init" }));
    try std.testing.expect(runQuiet(io, repo, &.{ "git", "config", "user.email", "probe@example.com" }));
    try std.testing.expect(runQuiet(io, repo, &.{ "git", "config", "user.name", "probe" }));
    const readme = try std.fmt.allocPrint(alloc, "{s}/README", .{repo});
    defer alloc.free(readme);
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = readme, .data = "base\n" });
    try std.testing.expect(runQuiet(io, repo, &.{ "git", "add", "README" }));
    try std.testing.expect(runQuiet(io, repo, &.{ "git", "commit", "-m", "base" }));
    try std.testing.expect(runQuiet(io, repo, &.{ "git", "worktree", "add", "--detach", wt }));
    try std.testing.expect(pathExists(wt));
    try std.testing.expect(runQuiet(io, repo, &.{ "git", "worktree", "add", "--detach", gone }));
    try std.testing.expect(runQuiet(io, repo, &.{ "git", "worktree", "add", "--detach", keep }));
    const gone_meta = try std.fmt.allocPrint(alloc, "{s}/.git/worktrees/{s}", .{ repo, std.fs.path.basename(gone) });
    defer alloc.free(gone_meta);
    const keep_meta = try std.fmt.allocPrint(alloc, "{s}/.git/worktrees/{s}", .{ repo, std.fs.path.basename(keep) });
    defer alloc.free(keep_meta);
    removeTree(io, gone);
    try std.testing.expect(!pathExists(gone));
    try std.testing.expect(pathExists(gone_meta));

    reapStaleIsolates(alloc, io, repo);

    try std.testing.expect(!pathExists(dead_path));
    try std.testing.expect(!pathExists(wt));
    try std.testing.expect(pathExists(live_path));
    try std.testing.expect(pathExists(nope));
    const meta = try std.fmt.allocPrint(alloc, "{s}/.git/worktrees/{s}", .{ repo, std.fs.path.basename(wt) });
    defer alloc.free(meta);
    try std.testing.expect(!pathExists(meta));
    try std.testing.expect(!pathExists(gone_meta));
    try std.testing.expect(pathExists(keep));
    try std.testing.expect(pathExists(keep_meta));
}
