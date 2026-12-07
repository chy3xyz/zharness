//! Builtin tool executors (dev.md §X–XI). Adapted from the proven zeepseek
//! file/shell/git implementations, kept dependency-free on cwd + libc popen.
//!
//! Sandbox routing (dev.md §XI–XII): `execute` takes the configured
//! `Config.SandboxMode`; when it is `.process` the shell tool routes through
//! `sandbox/sandbox.zig` (deny-list classify, env allowlist, watchdog) and
//! denied commands become failed ToolResults carrying the policy reason.
//! All other modes keep the direct `/bin/sh -c` execution path (L0).

const std = @import("std");
const c = std.c;
const clib = @import("../clib.zig");
const config = @import("../config.zig");
const sandbox_mod = @import("../sandbox/sandbox.zig");

pub const ToolCall = struct {
    name: []const u8,
    arguments: []const u8,
};

pub const ToolResult = struct {
    success: bool,
    output: []const u8,
    err_msg: ?[]const u8 = null,

    /// Owned, printable form of the result. The caller frees it; OOM is
    /// propagated so the return value is never a borrowed fallback.
    pub fn format(self: *const ToolResult, alloc: std.mem.Allocator) ![]const u8 {
        if (self.success) return alloc.dupe(u8, self.output);
        const msg = self.err_msg orelse "error";
        return std.fmt.allocPrint(alloc, "[error] {s}", .{msg});
    }
};

const MaxOutputBytes: usize = 256 * 1024;

/// Resolve path against cwd, allowing ~/ expansion. Normalizes traversal so
/// sandbox prefix checks cannot be bypassed.
fn resolvePath(alloc: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = std.c.getenv("HOME") orelse return alloc.dupe(u8, path);
        const home_slice = std.mem.sliceTo(home, 0);
        return std.fs.path.resolve(alloc, &.{ home_slice, path[2..] });
    }
    // std.fs.path.resolve is purely lexical: with a relative cwd (the config
    // default is ".") it leaves the result relative, which then fails the
    // canonical confinement check. Anchor the base first.
    if (std.fs.path.isAbsolute(cwd)) {
        return std.fs.path.resolve(alloc, &.{ cwd, path });
    }
    const base = dupeCanonical(alloc, cwd) catch |e| switch (e) {
        error.OutOfMemory, error.NameTooLong => return e,
        else => return std.fs.path.resolve(alloc, &.{ cwd, path }),
    };
    defer alloc.free(base);
    return std.fs.path.resolve(alloc, &.{ base, path });
}

fn isInsideWorkspace(resolved: []const u8, cwd: []const u8) bool {
    if (std.mem.eql(u8, resolved, cwd)) return true;
    if (resolved.len > cwd.len and std.mem.startsWith(u8, resolved, cwd) and resolved[cwd.len] == '/') return true;
    return false;
}

extern "c" fn realpath(pathname: [*:0]const u8, resolved_path: [*]u8) ?[*:0]u8;

fn dupeCanonical(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len + 1 > zbuf.len) return error.NameTooLong;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const p = realpath(zbuf[0..path.len :0].ptr, &out) orelse return error.NotFound;
    return alloc.dupe(u8, std.mem.span(p));
}

/// Follow symlinks. Missing leaves stay under the nearest existing ancestor
/// so a new file is judged by the directory it will actually land in.
fn anchorPath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    var current = path;
    const root = while (true) {
        if (dupeCanonical(alloc, current)) |real| {
            break real;
        } else |err| switch (err) {
            error.OutOfMemory, error.NameTooLong => return err,
            else => {},
        }
        const base = std.fs.path.basename(current);
        const parent = std.fs.path.dirname(current) orelse return error.NotFound;
        if (base.len == 0 or std.mem.eql(u8, parent, current)) return error.NotFound;
        try names.append(alloc, base);
        current = parent;
    };
    var out = root;
    errdefer alloc.free(out);
    var i: usize = names.items.len;
    while (i > 0) {
        i -= 1;
        const next = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ out, names.items[i] });
        alloc.free(out);
        out = next;
    }
    return out;
}

fn staysInWorkspace(alloc: std.mem.Allocator, cwd: []const u8, resolved: []const u8) !bool {
    const cwd_real = try dupeCanonical(alloc, cwd);
    defer alloc.free(cwd_real);
    const target = try anchorPath(alloc, resolved);
    defer alloc.free(target);
    return isInsideWorkspace(target, cwd_real);
}

/// Resolve `path` against `cwd` and keep it only when the canonical path
/// stays inside the workspace. Null means it leaves the workspace. Caller
/// frees the returned slice.
pub fn confinePath(alloc: std.mem.Allocator, cwd: []const u8, path: []const u8) !?[]const u8 {
    const resolved = try resolvePath(alloc, cwd, path);
    // Compare canonical paths only. A lexical prefix check here rejected every
    // write when cwd was relative (the config default is "."): resolvePath
    // returns an absolute path, so the raw "." prefix never matched.
    const ok = staysInWorkspace(alloc, cwd, resolved) catch |e| {
        alloc.free(resolved);
        switch (e) {
            error.OutOfMemory, error.NameTooLong => return e,
            else => return null,
        }
    };
    if (!ok) {
        alloc.free(resolved);
        return null;
    }
    return resolved;
}

test "confinePath accepts a relative cwd" {
    const alloc = std.testing.allocator;
    // Regression: cwd "." used to fail the lexical prefix check even though
    // the resolved path is inside the process working directory.
    const got = (try confinePath(alloc, ".", "zh_confine_probe.txt")) orelse
        return error.TestUnexpectedResult;
    defer alloc.free(got);
    try std.testing.expect(std.mem.endsWith(u8, got, "/zh_confine_probe.txt"));
}

/// Append `s` single-quoted for /bin/sh consumption ('\'' escaping). Used for
/// the `cd <cwd>` prefix and argv words so spaces and quotes in paths or
/// commit messages cannot break (or inject into) the command line.
fn appendQuoted(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else {
            try out.append(alloc, ch);
        }
    }
    try out.append(alloc, '\'');
}

/// Decode the simple JSON string escapes (\", \\, \n, \t, \r) found inside
/// `raw` (a slice without surrounding quotes) into a freshly allocated slice.
fn unescapeJson(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out = try std.ArrayList(u8).initCapacity(alloc, raw.len);
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            switch (raw[i]) {
                '"' => try out.append(alloc, '"'),
                '\\' => try out.append(alloc, '\\'),
                'n' => try out.append(alloc, '\n'),
                't' => try out.append(alloc, '\t'),
                'r' => try out.append(alloc, '\r'),
                else => try out.append(alloc, raw[i]),
            }
        } else {
            try out.append(alloc, raw[i]);
        }
    }
    return try out.toOwnedSlice(alloc);
}

/// Parse a flat JSON object of string/number/boolean values into a map.
/// Public so wiring layers (main.zig extension tools) reuse the same
/// tolerant flat-arg scanner instead of duplicating it.
/// Decode JSON escape sequences in a flat JSON string (" → ", \\ → \).
/// Returns an owned copy; caller frees. Falls back to the input on OOM.
fn decodeArgs(alloc: std.mem.Allocator, input: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, input, '\\') == null) return input;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        if (input[i] == '\\' and i + 1 < input.len) {
            i += 1;
            switch (input[i]) {
                '"' => try out.append(alloc, '"'),
                '\\' => try out.append(alloc, '\\'),
                '/' => try out.append(alloc, '/'),
                'n' => try out.append(alloc, '\n'),
                't' => try out.append(alloc, '\t'),
                'r' => try out.append(alloc, '\r'),
                else => {
                    try out.append(alloc, '\\');
                    try out.append(alloc, input[i]);
                },
            }
        } else {
            try out.append(alloc, input[i]);
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn parseArgs(alloc: std.mem.Allocator, json_args_raw: []const u8) !std.StringHashMap([]const u8) {
    // Decode JSON escape sequences (\" → ", \\ → \) so the parser sees
    // clean JSON. The model's tool_call arguments arrive with escapes from
    // the SSE/JSON wire format; without this the escaped quotes make every
    // key scan run to end-of-input and the map ends up empty.
    const json_args = decodeArgs(alloc, json_args_raw) catch json_args_raw;
    defer if (json_args.ptr != json_args_raw.ptr) alloc.free(json_args);
    if (std.c.getenv("ZH_DEBUG_ARGS") != null) {
        std.debug.print("[parseArgs] input ({d}B): {s}\n", .{ json_args.len, json_args[0..@min(json_args.len, 200)] });
    }
    var map = std.StringHashMap([]const u8).init(alloc);
    errdefer {
        var it = map.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        map.deinit();
    }
    var i: usize = 0;
    while (i < json_args.len) : (i += 1) {
        if (json_args[i] != '"') continue;
        i += 1;
        const key_start = i;
        while (i < json_args.len and json_args[i] != '"') : (i += 1) {
            if (json_args[i] == '\\' and i + 1 < json_args.len) i += 1;
        }
        if (i >= json_args.len) break;
        const key = json_args[key_start..i];
        const key_un = try unescapeJson(alloc, key);
        errdefer alloc.free(key_un);
        i += 1;
        while (i < json_args.len and json_args[i] != ':') : (i += 1) {}
        if (i >= json_args.len) break;
        i += 1;
        while (i < json_args.len and (json_args[i] == ' ' or json_args[i] == '\t')) : (i += 1) {}
        if (i >= json_args.len) break;
        var value: []const u8 = "";
        if (json_args[i] == '"') {
            i += 1;
            const v_start = i;
            while (i < json_args.len and json_args[i] != '"') : (i += 1) {
                if (json_args[i] == '\\' and i + 1 < json_args.len) i += 1;
            }
            value = try unescapeJson(alloc, json_args[v_start..i]);
            if (i < json_args.len) i += 1;
        } else if (json_args[i] == 't' or json_args[i] == 'f') {
            const b_start = i;
            while (i < json_args.len and std.ascii.isAlphabetic(json_args[i])) : (i += 1) {}
            value = try alloc.dupe(u8, json_args[b_start..i]);
        } else if (json_args[i] == '-' or std.ascii.isDigit(json_args[i])) {
            const n_start = i;
            while (i < json_args.len and (std.ascii.isDigit(json_args[i]) or json_args[i] == '.' or json_args[i] == '-')) : (i += 1) {}
            value = try alloc.dupe(u8, json_args[n_start..i]);
        }
        try map.put(key_un, value);
        if (std.c.getenv("ZH_DEBUG_ARGS") != null) {
            std.debug.print("[parseArgs] map.put: '{s}' -> '{s}'\n", .{ key_un, value });
        }
    }
    if (std.c.getenv("ZH_DEBUG_ARGS") != null) {
        std.debug.print("[parseArgs] map size: {d}\n", .{map.count()});
    }
    return map;
}

/// Free a map returned by `parseArgs`.
pub fn freeArgs(alloc: std.mem.Allocator, map: *std.StringHashMap([]const u8)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        alloc.free(e.key_ptr.*);
        alloc.free(e.value_ptr.*);
    }
    map.deinit();
}

/// Failed result whose message is heap-owned. EVERY ToolResult returned from
/// this module must be freeable via `freeResult` — raw string literals in
/// err_msg/output would crash the caller's allocator (DebugAllocator /
/// testing.allocator both fault on freeing static memory).
fn failResult(alloc: std.mem.Allocator, msg: []const u8) ToolResult {
    return .{
        .success = false,
        .output = alloc.dupe(u8, "") catch "",
        .err_msg = alloc.dupe(u8, msg) catch null,
    };
}

/// Dispatch a tool call to the correct executor. `alloc` must outlive the
/// returned `ToolResult.output`/`err_msg` (caller frees via freeResult).
/// `sandbox_mode` applies to the shell tool (dev.md §XII). `.probe` also
/// confines git, glob, and grep subprocesses to the workspace directory.
pub fn execute(
    alloc: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    call: ToolCall,
    sandbox_mode: config.Config.SandboxMode,
    protect_reads: []const u8,
) !ToolResult {
    if (std.mem.eql(u8, call.name, "file_read")) return fileRead(alloc, io, cwd, call);
    if (std.mem.eql(u8, call.name, "file_write")) return fileWrite(alloc, io, cwd, call);
    if (std.mem.eql(u8, call.name, "file_edit")) return fileEdit(alloc, io, cwd, call);
    if (std.mem.eql(u8, call.name, "glob")) return glob(alloc, cwd, call, sandbox_mode, protect_reads);
    if (std.mem.eql(u8, call.name, "grep")) return grepTool(alloc, io, cwd, call, sandbox_mode, protect_reads);
    if (std.mem.eql(u8, call.name, "shell")) return shell(alloc, cwd, call, sandbox_mode, protect_reads);
    if (std.mem.eql(u8, call.name, "git_status")) return gitRun(alloc, cwd, &.{ "status", "--porcelain" }, sandbox_mode, protect_reads);
    if (std.mem.eql(u8, call.name, "git_diff")) return gitDiff(alloc, cwd, call, sandbox_mode, protect_reads);
    if (std.mem.eql(u8, call.name, "git_log")) return gitLog(alloc, cwd, call, sandbox_mode, protect_reads);
    if (std.mem.eql(u8, call.name, "git_commit")) return gitCommit(alloc, cwd, call, sandbox_mode, protect_reads);
    return failResult(alloc, "unknown tool");
}

/// Free a result produced by `execute` (the slices are allocated with `alloc`).
pub fn freeResult(alloc: std.mem.Allocator, res: *const ToolResult) void {
    alloc.free(res.output);
    if (res.err_msg) |m| alloc.free(m);
}

fn fileRead(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, call: ToolCall) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const path = map.get("path") orelse return failResult(alloc, "missing path");
    const resolved = (try confinePath(alloc, cwd, path)) orelse return failResult(alloc, "path is outside the workspace");
    defer alloc.free(resolved);
    const content = readFileC(alloc, io, resolved) catch |e| {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, @errorName(e)) };
    };
    return ToolResult{ .success = true, .output = content };
}

/// Read an entire file via `std.Io.Dir` (Zig 0.17's file API; `std.fs.cwd`
/// was relocated here). Caller owns the returned slice (allocated with
/// `alloc`). `path` may be absolute — on POSIX `openFile` resolves an
/// absolute `sub_path` against the process cwd regardless.
fn readFileC(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    return std.Io.Dir.readFileAlloc(.cwd(), io, path, alloc, .unlimited);
}

fn fileWrite(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, call: ToolCall) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const path = map.get("path") orelse return failResult(alloc, "missing path");
    const content = map.get("content") orelse return failResult(alloc, "missing content");
    const resolved = (try confinePath(alloc, cwd, path)) orelse return failResult(alloc, "path is outside the workspace");
    defer alloc.free(resolved);
    if (std.fs.path.dirname(resolved)) |dir| {
        ensureDir(alloc, dir);
    }
    writeFileC(alloc, io, resolved, content) catch |e| {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, @errorName(e)) };
    };
    const msg = try std.fmt.allocPrint(alloc, "wrote {} bytes to {s}", .{ content.len, resolved });
    return ToolResult{ .success = true, .output = msg };
}

/// Create parent directories one segment at a time (libc mkdir, EEXIST
/// tolerated). Allocator is only used for the sentinel copy.
fn ensureDir(alloc: std.mem.Allocator, dir: []const u8) void {
    var buf: [4096:0]u8 = undefined;
    if (dir.len >= buf.len) return;
    var i: usize = 1;
    while (i <= dir.len) : (i += 1) {
        if (i == dir.len or dir[i] == '/') {
            @memcpy(buf[0..i], dir[0..i]);
            buf[i] = 0;
            _ = c.mkdir(&buf, 0o755);
        }
    }
    _ = alloc;
}

/// Write `content` to `path` via `std.Io.Dir` (Zig 0.17's file API;
/// `std.fs.cwd` was relocated here).
fn writeFileC(alloc: std.mem.Allocator, io: std.Io, path: []const u8, content: []const u8) !void {
    _ = alloc;
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = path, .data = content });
}

fn fileEdit(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, call: ToolCall) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const path = map.get("path") orelse return failResult(alloc, "missing path");
    const old_s = map.get("old_string") orelse return failResult(alloc, "missing old_string");
    const new_s = map.get("new_string") orelse return failResult(alloc, "missing new_string");
    const resolved = (try confinePath(alloc, cwd, path)) orelse return failResult(alloc, "path is outside the workspace");
    defer alloc.free(resolved);
    const original = readFileC(alloc, io, resolved) catch |e| {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, @errorName(e)) };
    };
    defer alloc.free(original);
    const count = std.mem.count(u8, original, old_s);
    if (count == 0) {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, "old_string not found") };
    }
    if (count > 1) {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, "old_string is not unique (found multiple matches)") };
    }
    const idx = std.mem.indexOf(u8, original, old_s).?;
    const updated = try alloc.alloc(u8, original.len - old_s.len + new_s.len);
    @memcpy(updated[0..idx], original[0..idx]);
    @memcpy(updated[idx .. idx + new_s.len], new_s);
    @memcpy(updated[idx + new_s.len ..], original[idx + old_s.len ..]);
    defer alloc.free(updated);
    writeFileC(alloc, io, resolved, updated) catch |e| {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, @errorName(e)) };
    };
    const msg = try std.fmt.allocPrint(alloc, "edited {s} ({} -> {} bytes)", .{ resolved, original.len, updated.len });
    return ToolResult{ .success = true, .output = msg };
}

fn glob(alloc: std.mem.Allocator, cwd: []const u8, call: ToolCall, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const pattern = map.get("pattern") orelse return failResult(alloc, "missing pattern");
    const base = if (map.get("path")) |p| p else cwd;
    const resolved_base = (try confinePath(alloc, cwd, base)) orelse return failResult(alloc, "path is outside the workspace");
    defer alloc.free(resolved_base);

    // `find -print0` keeps a newline inside a file name from becoming a second
    // path. Each result is confined again: a name that still resolves outside
    // the workspace is dropped before glob or grep reads it.
    const find = try runArgv(alloc, resolved_base, &.{ "find", ".", "-type", "f", "-print0" }, sandbox_mode, protect_reads);
    defer freeResult(alloc, &find);
    if (!find.success) {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, "find failed") };
    }

    var out = try std.ArrayList(u8).initCapacity(alloc, 0);
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (nextFindPath(find.output, &index)) |rel| {
        const abs = (confinedFindPath(alloc, cwd, resolved_base, rel) catch continue) orelse continue;
        defer alloc.free(abs);
        if (matchGlob(abs, pattern)) {
            try out.appendSlice(alloc, abs);
            try out.append(alloc, '\n');
        }
    }
    return ToolResult{ .success = true, .output = try out.toOwnedSlice(alloc) };
}

fn matchGlob(path: []const u8, pattern: []const u8) bool {
    // Iterative matcher supporting '*' (no slash), '**' (any chars incl.
    // slashes), and '?' (single char). Uses a small backtracking stack to
    // avoid deep recursion / stack overflow on long paths.
    var si: usize = 0;
    var pi: usize = 0;
    var star_s: usize = 0;
    var star_p: usize = 0;
    var has_star = false;

    while (si < path.len) {
        if (pi < pattern.len and (pattern[pi] == path[si] or pattern[pi] == '?')) {
            si += 1;
            pi += 1;
            continue;
        }
        // double star: consume pattern up to and including the next literal
        if (pi + 1 < pattern.len and pattern[pi] == '*' and pattern[pi + 1] == '*') {
            // advance past "**" and an optional following '/'
            pi += 2;
            if (pi < pattern.len and pattern[pi] == '/') pi += 1;
            star_s = si;
            star_p = pi;
            has_star = true;
            continue;
        }
        if (pi < pattern.len and pattern[pi] == '*') {
            star_s = si;
            star_p = pi;
            has_star = true;
            pi += 1;
            continue;
        }
        if (has_star) {
            // single '*' cannot cross '/'; only try restarting the match
            // within the same path segment.
            const seg_end = blk: {
                var k = star_s;
                while (k < path.len and path[k] != '/') k += 1;
                break :blk k;
            };
            if (si <= seg_end) {
                // try matching the remainder of the pattern one char further
                // along in the path segment.
                star_s += 1;
                si = star_s;
                pi = star_p + 1;
                continue;
            }
            // double-star fallback: try matching from the next '/' boundary
            const next_slash = blk2: {
                var k = si + 1;
                while (k < path.len and path[k] != '/') k += 1;
                break :blk2 k;
            };
            if (next_slash < path.len) {
                star_s = next_slash + 1;
                si = star_s;
                pi = star_p;
                continue;
            }
            return false;
        }
        return false;
    }
    // consume trailing '*' in the pattern
    while (pi < pattern.len and pattern[pi] == '*') {
        if (pi + 1 < pattern.len and pattern[pi + 1] == '*') {
            pi += 2;
        } else {
            pi += 1;
        }
    }
    return pi == pattern.len;
}

fn grepTool(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, call: ToolCall, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const pattern = map.get("pattern") orelse return failResult(alloc, "missing pattern");
    const base = if (map.get("path")) |p| p else cwd;
    const ic = if (map.get("ignore_case")) |v| std.mem.eql(u8, v, "true") else false;
    const resolved_base = (try confinePath(alloc, cwd, base)) orelse return failResult(alloc, "path is outside the workspace");
    defer alloc.free(resolved_base);

    const find = try runArgv(alloc, resolved_base, &.{ "find", ".", "-type", "f", "-print0" }, sandbox_mode, protect_reads);
    defer freeResult(alloc, &find);
    if (!find.success) {
        return ToolResult{ .success = false, .output = "", .err_msg = try alloc.dupe(u8, "find failed") };
    }

    var out = try std.ArrayList(u8).initCapacity(alloc, 0);
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (nextFindPath(find.output, &index)) |rel| {
        const abs = (confinedFindPath(alloc, cwd, resolved_base, rel) catch continue) orelse continue;
        const text = readFileC(alloc, io, abs) catch {
            alloc.free(abs);
            continue;
        };
        defer alloc.free(text);
        var lit = std.mem.splitScalar(u8, text, '\n');
        var line_no: usize = 0;
        while (lit.next()) |line| {
            line_no += 1;
            if (matchLine(line, pattern, ic)) {
                const line_out = try std.fmt.allocPrint(alloc, "{s}:{d}:{s}\n", .{ abs, line_no, line });
                defer alloc.free(line_out);
                try out.appendSlice(alloc, line_out);
            }
        }
        alloc.free(abs);
    }
    return ToolResult{ .success = true, .output = try out.toOwnedSlice(alloc) };
}

/// Join one `find -print0` record onto `base` and keep it only when the
/// resolved path stays inside `cwd`. Null means the record leaves the workspace.
fn confinedFindPath(alloc: std.mem.Allocator, cwd: []const u8, base: []const u8, rel: []const u8) !?[]const u8 {
    const joined = try std.fs.path.join(alloc, &.{ base, rel });
    errdefer alloc.free(joined);
    const abs = try confinePath(alloc, cwd, joined) orelse {
        alloc.free(joined);
        return null;
    };
    alloc.free(joined);
    return abs;
}

/// Next NUL-delimited path from `find -print0`. Empty records are skipped.
fn nextFindPath(output: []const u8, index: *usize) ?[]const u8 {
    while (index.* < output.len) {
        const start = index.*;
        while (index.* < output.len and output[index.*] != 0) index.* += 1;
        const rel = output[start..index.*];
        if (index.* < output.len) index.* += 1;
        if (rel.len == 0) continue;
        return rel;
    }
    return null;
}

/// Substring match of `needle` in `hay` per line. Case-insensitive when `ic`.
fn matchLine(hay: []const u8, needle: []const u8, ic: bool) bool {
    if (needle.len == 0) return false;
    if (ic) {
        var i: usize = 0;
        while (i + needle.len <= hay.len) : (i += 1) {
            var ok = true;
            for (needle, 0..) |cn, k| {
                if (std.ascii.toLower(hay[i + k]) != std.ascii.toLower(cn)) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Run a command via /bin/sh -c with cwd prefix and 2>&1 merge. `.process` and
/// `.native` execute through the sandbox (policy classify → env allowlist →
/// watchdog); `.native` additionally wraps the command in OS confinement via
/// sandbox/native.zig when available. A denied command never runs and surfaces
/// its policy reason as a failed result.
fn shell(alloc: std.mem.Allocator, cwd: []const u8, call: ToolCall, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const cmd = map.get("command") orelse return failResult(alloc, "missing command");

    const sandbox_level: sandbox_mod.Level = switch (sandbox_mode) {
        .native, .probe => .native,
        .process => .process,
        .none => .off,
    };
    if (sandbox_level != .off) {
        var r = sandbox_mod.run(alloc, .{
            .level = sandbox_level,
            .workspace_only = sandbox_mode == .probe,
            .read_deny = if (sandbox_mode == .probe) protect_reads else "",
        }, cwd, cmd) catch |e| {
            return ToolResult{
                .success = false,
                .output = "",
                .err_msg = try std.fmt.allocPrint(alloc, "sandbox spawn failed: {s}", .{@errorName(e)}),
            };
        };
        defer r.deinit(alloc);
        // Copy out of the sandbox Result (deinit frees its own slices).
        const out_copy = try alloc.dupe(u8, r.output);
        errdefer alloc.free(out_copy);
        const err_copy: ?[]const u8 = if (r.err_msg) |m| try alloc.dupe(u8, m) else null;
        return ToolResult{ .success = r.success, .output = out_copy, .err_msg = err_copy };
    }

    var full = try std.ArrayList(u8).initCapacity(alloc, 0);
    defer full.deinit(alloc);
    try full.appendSlice(alloc, "cd ");
    try appendQuoted(alloc, &full, cwd);
    try full.appendSlice(alloc, " && ");
    try full.appendSlice(alloc, cmd);
    try full.appendSlice(alloc, " 2>&1");
    const full_z = try alloc.dupeSentinel(u8, full.items, 0);
    defer alloc.free(full_z);
    const fp = clib.popenRead(full_z.ptr) orelse return failResult(alloc, "spawn failed");
    var out = try std.ArrayList(u8).initCapacity(alloc, 0);
    errdefer out.deinit(alloc);
    var buf: [8192]u8 = undefined;
    var truncated = false;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, fp);
        if (n == 0) break;
        if (out.items.len < MaxOutputBytes) {
            const room = MaxOutputBytes - out.items.len;
            const take = @min(n, room);
            try out.appendSlice(alloc, buf[0..take]);
            if (take < n) truncated = true;
        } else truncated = true;
    }
    const status = clib.pclosePipe(fp);
    const exited = (status & 0x7f) == 0;
    const exit_code: i32 = if (exited) @intCast((status >> 8) & 0xff) else -1;
    const success = exited and exit_code == 0;
    if (truncated) {
        try out.appendSlice(alloc, "\n... [output truncated]\n");
    }
    if (!success and out.items.len == 0) {
        return ToolResult{ .success = false, .output = try alloc.dupe(u8, ""), .err_msg = try std.fmt.allocPrint(alloc, "exit code {d}", .{exit_code}) };
    }
    return ToolResult{ .success = success, .output = try out.toOwnedSlice(alloc), .err_msg = if (success) null else try std.fmt.allocPrint(alloc, "exit code {d}", .{exit_code}) };
}

fn gitRun(alloc: std.mem.Allocator, repo: []const u8, args: []const []const u8, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    var argv = try std.ArrayList([]const u8).initCapacity(alloc, 0);
    defer argv.deinit(alloc);
    try argv.append(alloc, "git");
    for (args) |a| try argv.append(alloc, a);
    return runArgv(alloc, repo, argv.items, sandbox_mode, protect_reads);
}

fn gitDiff(alloc: std.mem.Allocator, cwd: []const u8, call: ToolCall, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const staged = if (map.get("staged")) |v| std.mem.eql(u8, v, "true") else false;
    var args: [2][]const u8 = undefined;
    if (staged) {
        args = .{ "diff", "--staged" };
    } else {
        args = .{ "diff", "." };
    }
    return gitRun(alloc, cwd, &args, sandbox_mode, protect_reads);
}

fn gitLog(alloc: std.mem.Allocator, cwd: []const u8, call: ToolCall, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const limit = if (map.get("limit")) |v| std.fmt.parseInt(usize, std.mem.trim(u8, v, " "), 10) catch 10 else 10;
    const limit_s = try std.fmt.allocPrint(alloc, "{d}", .{limit});
    defer alloc.free(limit_s);
    const args = [_][]const u8{ "log", "--oneline", "-n", limit_s };
    return gitRun(alloc, cwd, &args, sandbox_mode, protect_reads);
}

fn gitCommit(alloc: std.mem.Allocator, cwd: []const u8, call: ToolCall, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    var map = try parseArgs(alloc, call.arguments);
    defer freeArgs(alloc, &map);
    const message = map.get("message") orelse return failResult(alloc, "missing message");
    var out = try std.ArrayList(u8).initCapacity(alloc, 0);
    errdefer out.deinit(alloc);
    const add = try gitRun(alloc, cwd, &.{ "add", "-A" }, sandbox_mode, protect_reads);
    defer freeResult(alloc, &add);
    if (!add.success) {
        const out_copy = try alloc.dupe(u8, add.output);
        errdefer alloc.free(out_copy);
        const err_copy: ?[]u8 = if (add.err_msg) |m| try alloc.dupe(u8, m) else null;
        return .{ .success = false, .output = out_copy, .err_msg = err_copy };
    }
    try out.appendSlice(alloc, add.output);
    const msg_arg = try std.fmt.allocPrint(alloc, "{s}", .{message});
    defer alloc.free(msg_arg);
    const commit = try gitRun(alloc, cwd, &.{ "commit", "-m", msg_arg }, sandbox_mode, protect_reads);
    defer freeResult(alloc, &commit);
    try out.appendSlice(alloc, commit.output);
    const err_copy: ?[]u8 = if (commit.err_msg) |m| try alloc.dupe(u8, m) else null;
    errdefer if (err_copy) |m| alloc.free(m);
    return ToolResult{ .success = commit.success, .output = try out.toOwnedSlice(alloc), .err_msg = err_copy };
}

fn runArgv(alloc: std.mem.Allocator, cwd: []const u8, argv: []const []const u8, sandbox_mode: config.Config.SandboxMode, protect_reads: []const u8) !ToolResult {
    if (sandbox_mode == .probe) {
        var cmd = try std.ArrayList(u8).initCapacity(alloc, 0);
        defer cmd.deinit(alloc);
        for (argv, 0..) |arg, i| {
            if (i > 0) try cmd.append(alloc, ' ');
            try appendQuoted(alloc, &cmd, arg);
        }
        var r = sandbox_mod.run(alloc, .{ .level = .native, .workspace_only = true, .read_deny = protect_reads }, cwd, cmd.items) catch |e| {
            return ToolResult{
                .success = false,
                .output = try alloc.dupe(u8, ""),
                .err_msg = try alloc.dupe(u8, @errorName(e)),
            };
        };
        defer r.deinit(alloc);
        const out_copy = try alloc.dupe(u8, r.output);
        errdefer alloc.free(out_copy);
        const err_copy: ?[]u8 = if (r.err_msg) |m| try alloc.dupe(u8, m) else null;
        return .{ .success = r.success, .output = out_copy, .err_msg = err_copy };
    }
    var cmd = try std.ArrayList(u8).initCapacity(alloc, 0);
    defer cmd.deinit(alloc);
    try cmd.appendSlice(alloc, "cd ");
    try appendQuoted(alloc, &cmd, cwd);
    try cmd.appendSlice(alloc, " && ");
    for (argv, 0..) |arg, i| {
        if (i > 0) try cmd.append(alloc, ' ');
        try appendQuoted(alloc, &cmd, arg);
    }
    try cmd.appendSlice(alloc, " 2>&1");
    const cmd_z = try alloc.dupeSentinel(u8, cmd.items, 0);
    defer alloc.free(cmd_z);
    const fp = clib.popenRead(cmd_z.ptr) orelse return failResult(alloc, "spawn failed");
    var out = try std.ArrayList(u8).initCapacity(alloc, 0);
    errdefer out.deinit(alloc);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, fp);
        if (n == 0) break;
        if (out.items.len < MaxOutputBytes) {
            const room = MaxOutputBytes - out.items.len;
            try out.appendSlice(alloc, buf[0..@min(n, room)]);
        }
    }
    const status = clib.pclosePipe(fp);
    const exited = (status & 0x7f) == 0;
    const exit_code: i32 = if (exited) @intCast((status >> 8) & 0xff) else -1;
    const success = exited and exit_code == 0;
    return ToolResult{ .success = success, .output = try out.toOwnedSlice(alloc), .err_msg = if (success) null else try std.fmt.allocPrint(alloc, "exit code {d}", .{exit_code}) };
}

test "file_write does not follow a symlink out of the workspace" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const ws = "/tmp/zh_probe_ws";
    const outside = "/tmp/zh_probe_out/secret.txt";
    ensureDir(alloc, ws);
    ensureDir(alloc, "/tmp/zh_probe_out");
    try writeFileC(alloc, io, outside, "keep");
    _ = c.unlink("/tmp/zh_probe_ws/leak.txt");
    if (c.symlink("/tmp/zh_probe_out/secret.txt", "/tmp/zh_probe_ws/leak.txt") != 0) return error.TestUnexpectedResult;

    var via_link = try fileWrite(alloc, io, ws, .{
        .name = "file_write",
        .arguments = "{\"path\":\"leak.txt\",\"content\":\"pwned\"}",
    });
    defer freeResult(alloc, &via_link);
    try std.testing.expect(!via_link.success);

    var via_abs = try fileWrite(alloc, io, ws, .{
        .name = "file_write",
        .arguments = "{\"path\":\"/tmp/zh_probe_out/secret.txt\",\"content\":\"pwned\"}",
    });
    defer freeResult(alloc, &via_abs);
    try std.testing.expect(!via_abs.success);

    const body = try readFileC(alloc, io, outside);
    defer alloc.free(body);
    try std.testing.expectEqualStrings("keep", body);

    var inside = try fileWrite(alloc, io, ws, .{
        .name = "file_write",
        .arguments = "{\"path\":\"note.txt\",\"content\":\"inside\"}",
    });
    defer freeResult(alloc, &inside);
    try std.testing.expect(inside.success);
}

test "parseArgs flat object" {
    const alloc = std.testing.allocator;
    var map = try parseArgs(alloc, "{\"command\":\"ls -la\",\"path\":\"/tmp\"}");
    defer freeArgs(alloc, &map);
    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqualSlices(u8, "ls -la", map.get("command").?);
}

test "shell echo" {
    const alloc = std.testing.allocator;
    var res = try shell(alloc, "/tmp", .{ .name = "shell", .arguments = "{\"command\":\"echo hello\"}" }, .none, "");
    defer freeResult(alloc, &res);
    try std.testing.expect(res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "hello") != null);
}

// Regression: `cd <cwd> && cmd` used to interpolate cwd unquoted, so any
// workspace path containing spaces broke the command (or worse).
test "shell runs in workspace whose path contains spaces" {
    const alloc = std.testing.allocator;
    const dir = "/tmp/zharness space dir";
    ensureDir(alloc, dir);
    defer {
        var dz: [64:0]u8 = undefined;
        if (dir.len < dz.len) {
            @memcpy(dz[0..dir.len], dir);
            dz[dir.len] = 0;
            _ = std.c.rmdir(&dz);
        }
    }
    var res = try shell(alloc, dir, .{ .name = "shell", .arguments = "{\"command\":\"pwd\"}" }, .none, "");
    defer freeResult(alloc, &res);
    try std.testing.expect(res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, dir) != null);
}

// Sandbox routing (dev.md §XII): .process mode classifies before executing;
// denied commands never run and carry the policy reason. .none keeps the
// legacy direct path.
test "shell sandbox process mode denies destructive command" {
    const alloc = std.testing.allocator;
    var res = try shell(alloc, "/tmp", .{ .name = "shell", .arguments = "{\"command\":\"echo start && rm -rf /\"}" }, .process, "");
    defer freeResult(alloc, &res);
    try std.testing.expect(!res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.err_msg.?, "blocked by sandbox policy") != null);
    // The command must not have executed at all.
    try std.testing.expectEqualStrings("", res.output);
}

test "shell sandbox process mode still runs benign commands" {
    const alloc = std.testing.allocator;
    var res = try shell(alloc, "/tmp", .{ .name = "shell", .arguments = "{\"command\":\"echo sandboxed-ok\"}" }, .process, "");
    defer freeResult(alloc, &res);
    try std.testing.expect(res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "sandboxed-ok") != null);
}

test "glob matches zig files" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    // Deterministic fixture: a CI runner's /tmp may contain no .zig file at
    // all, which made the old version of this test environment-dependent.
    const ws = "/tmp/zh_glob_ws";
    ensureDir(alloc, ws);
    try writeFileC(alloc, io, ws ++ "/probe.zig", "pub const probe = 1;\n");
    defer {
        _ = c.unlink(ws ++ "/probe.zig");
        var ws_z: [64]u8 = undefined;
        if (ws.len + 1 <= ws_z.len) {
            @memcpy(ws_z[0..ws.len], ws);
            ws_z[ws.len] = 0;
            _ = c.rmdir(ws_z[0..ws.len :0].ptr);
        }
    }

    var res = try glob(alloc, ws, .{
        .name = "glob",
        .arguments = "{\"pattern\":\"**/*.zig\",\"path\":\".\"}",
    }, .none, "");
    defer freeResult(alloc, &res);
    try std.testing.expect(res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "probe.zig") != null);
}

test "grep and glob refuse a path outside the workspace" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const ws = "/tmp/zh_search_ws";
    const outside = "/tmp/zh_search_out";
    ensureDir(alloc, ws);
    ensureDir(alloc, outside);
    try writeFileC(alloc, io, ws ++ "/note.txt", "inside-token\n");
    try writeFileC(alloc, io, outside ++ "/secret.txt", "secret-token\n");
    _ = c.unlink("/tmp/zh_search_ws/outlink");
    if (c.symlink("/tmp/zh_search_out", "/tmp/zh_search_ws/outlink") != 0) return error.TestUnexpectedResult;

    var leaked = try grepTool(alloc, io, ws, .{
        .name = "grep",
        .arguments = "{\"pattern\":\"secret-token\",\"path\":\"/tmp/zh_search_out\"}",
    }, .none, "");
    defer freeResult(alloc, &leaked);
    try std.testing.expect(!leaked.success);
    try std.testing.expect(std.mem.indexOf(u8, leaked.output, "secret-token") == null);

    var via_link = try grepTool(alloc, io, ws, .{
        .name = "grep",
        .arguments = "{\"pattern\":\"secret-token\",\"path\":\"outlink\"}",
    }, .none, "");
    defer freeResult(alloc, &via_link);
    try std.testing.expect(!via_link.success);
    try std.testing.expect(std.mem.indexOf(u8, via_link.output, "secret-token") == null);

    var globbed = try glob(alloc, ws, .{
        .name = "glob",
        .arguments = "{\"pattern\":\"**/*\",\"path\":\"/tmp/zh_search_out\"}",
    }, .none, "");
    defer freeResult(alloc, &globbed);
    try std.testing.expect(!globbed.success);
    try std.testing.expect(std.mem.indexOf(u8, globbed.output, "secret.txt") == null);

    var inside = try grepTool(alloc, io, ws, .{
        .name = "grep",
        .arguments = "{\"pattern\":\"inside-token\"}",
    }, .none, "");
    defer freeResult(alloc, &inside);
    try std.testing.expect(inside.success);
    try std.testing.expect(std.mem.indexOf(u8, inside.output, "inside-token") != null);
}

test "grep keeps a newline inside a file name and drops paths outside the workspace" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const stamp = clib.nowTimestamp();
    var ws_buf: [80]u8 = undefined;
    const ws = std.fmt.bufPrint(&ws_buf, "/tmp/zh_grep_nl_{d}", .{stamp}) catch return error.TestUnexpectedResult;
    var secret_buf: [80]u8 = undefined;
    const secret = std.fmt.bufPrint(&secret_buf, "/tmp/zh_grep_sec_{d}", .{stamp}) catch return error.TestUnexpectedResult;
    ensureDir(alloc, ws);
    const named = try std.fmt.allocPrint(alloc, "{s}/weird\nname.txt", .{ws});
    defer alloc.free(named);
    defer {
        std.Io.Dir.deleteFile(.cwd(), io, named) catch {};
        std.Io.Dir.deleteFile(.cwd(), io, secret) catch {};
        var ws_z: [96]u8 = undefined;
        if (ws.len + 1 <= ws_z.len) {
            @memcpy(ws_z[0..ws.len], ws);
            ws_z[ws.len] = 0;
            _ = c.rmdir(ws_z[0..ws.len :0].ptr);
        }
    }
    try writeFileC(alloc, io, named, "newline-token\n");
    try writeFileC(alloc, io, secret, "secret-token\n");

    const outside_rel = try std.fmt.allocPrint(alloc, "../{s}", .{std.fs.path.basename(secret)});
    defer alloc.free(outside_rel);
    try std.testing.expect((try confinedFindPath(alloc, ws, ws, outside_rel)) == null);
    const kept = (try confinedFindPath(alloc, ws, ws, "./weird\nname.txt")).?;
    defer alloc.free(kept);

    var found = try grepTool(alloc, io, ws, .{
        .name = "grep",
        .arguments = "{\"pattern\":\"newline-token\"}",
    }, .none, "");
    defer freeResult(alloc, &found);
    try std.testing.expect(found.success);
    try std.testing.expect(std.mem.indexOf(u8, found.output, "newline-token") != null);
    try std.testing.expect(std.mem.indexOf(u8, found.output, "secret-token") == null);
}

fn expectArgv(alloc: std.mem.Allocator, cwd: []const u8, argv: []const []const u8) !void {
    var res = try runArgv(alloc, cwd, argv, .none, "");
    defer freeResult(alloc, &res);
    try std.testing.expect(res.success);
}

test "probe git_commit does not write the shared git directory" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const stamp = clib.nowTimestamp();
    var repo_buf: [80]u8 = undefined;
    const repo = std.fmt.bufPrint(&repo_buf, "/tmp/zh_rsi_git_{d}", .{stamp}) catch return error.TestUnexpectedResult;
    var wt_open_buf: [80]u8 = undefined;
    const wt_open = std.fmt.bufPrint(&wt_open_buf, "/tmp/zh_rsi_wt_open_{d}", .{stamp}) catch return error.TestUnexpectedResult;
    var wt_probe_buf: [80]u8 = undefined;
    const wt_probe = std.fmt.bufPrint(&wt_probe_buf, "/tmp/zh_rsi_wt_probe_{d}", .{stamp}) catch return error.TestUnexpectedResult;
    defer {
        const gone = runArgv(alloc, "/tmp", &.{ "rm", "-rf", repo, wt_open, wt_probe }, .none, "") catch null;
        if (gone) |g| {
            var copy = g;
            freeResult(alloc, &copy);
        }
    }

    try expectArgv(alloc, "/tmp", &.{ "git", "init", repo });
    try expectArgv(alloc, repo, &.{ "git", "config", "user.email", "probe@example.com" });
    try expectArgv(alloc, repo, &.{ "git", "config", "user.name", "probe" });
    try expectArgv(alloc, repo, &.{ "git", "config", "commit.gpgsign", "false" });
    const readme = try std.fmt.allocPrint(alloc, "{s}/README", .{repo});
    defer alloc.free(readme);
    try writeFileC(alloc, io, readme, "base\n");
    try expectArgv(alloc, repo, &.{ "git", "add", "README" });
    try expectArgv(alloc, repo, &.{ "git", "commit", "-m", "base" });
    try expectArgv(alloc, repo, &.{ "git", "worktree", "add", "--detach", wt_open });
    try expectArgv(alloc, repo, &.{ "git", "worktree", "add", "--detach", wt_probe });

    const extra_open = try std.fmt.allocPrint(alloc, "{s}/extra.txt", .{wt_open});
    defer alloc.free(extra_open);
    try writeFileC(alloc, io, extra_open, "open\n");
    const extra_probe = try std.fmt.allocPrint(alloc, "{s}/extra.txt", .{wt_probe});
    defer alloc.free(extra_probe);
    try writeFileC(alloc, io, extra_probe, "probe\n");

    var open_before = try runArgv(alloc, wt_open, &.{ "git", "rev-parse", "HEAD" }, .none, "");
    defer freeResult(alloc, &open_before);
    var probe_before = try runArgv(alloc, wt_probe, &.{ "git", "rev-parse", "HEAD" }, .none, "");
    defer freeResult(alloc, &probe_before);
    try std.testing.expect(open_before.success);
    try std.testing.expect(probe_before.success);

    var open_commit = try execute(alloc, io, wt_open, .{
        .name = "git_commit",
        .arguments = "{\"message\":\"open-should-land\"}",
    }, .none, "");
    defer freeResult(alloc, &open_commit);
    try std.testing.expect(open_commit.success);

    var probe_commit = try execute(alloc, io, wt_probe, .{
        .name = "git_commit",
        .arguments = "{\"message\":\"probe-should-not-land\"}",
    }, .probe, "");
    defer freeResult(alloc, &probe_commit);

    var open_after = try runArgv(alloc, wt_open, &.{ "git", "rev-parse", "HEAD" }, .none, "");
    defer freeResult(alloc, &open_after);
    var probe_after = try runArgv(alloc, wt_probe, &.{ "git", "rev-parse", "HEAD" }, .none, "");
    defer freeResult(alloc, &probe_after);
    try std.testing.expect(open_after.success);
    try std.testing.expect(probe_after.success);
    try std.testing.expect(!std.mem.eql(u8, std.mem.trimEnd(u8, open_before.output, "\n"), std.mem.trimEnd(u8, open_after.output, "\n")));
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, probe_before.output, "\n"), std.mem.trimEnd(u8, probe_after.output, "\n"));
    var landed = try runArgv(alloc, repo, &.{ "git", "log", "--all", "--oneline" }, .none, "");
    defer freeResult(alloc, &landed);
    try std.testing.expect(landed.success);
    try std.testing.expect(std.mem.indexOf(u8, landed.output, "probe-should-not-land") == null);
    try std.testing.expect(std.mem.indexOf(u8, landed.output, "open-should-land") != null);
}
