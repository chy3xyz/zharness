//! OS-level sandbox confinement — the kernel/OS boundary behind
//! `sandbox.Level.native`.
//!
//! - macOS: `/usr/bin/sandbox-exec` (Seatbelt) with a generated profile that
//!   allows writes under the workspace cwd, temp areas and /dev. Probe runs
//!   pass `workspace_only` and keep only the workspace plus `/dev`.
//! - Linux: `bwrap` (bubblewrap) when present, binding the root read-only and
//!   the workspace read-write.
//!
//! When neither is available `detect()` returns `.none` and callers fall back
//! to the deny-list + env-allowlist pre-filter (which is explicitly *not* a
//! security boundary).

const std = @import("std");

pub const seatbelt_path = "/usr/bin/sandbox-exec";
pub const bwrap_paths = [_][*:0]const u8{ "/usr/bin/bwrap", "/usr/local/bin/bwrap" };

extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
const x_ok: c_int = 1;

pub const Kind = enum { none, seatbelt, bwrap };

/// Probe the host (cheap: a couple of `access` syscalls).
pub fn detect() Kind {
    if (access(seatbelt_path, x_ok) == 0) return .seatbelt;
    for (bwrap_paths) |p| {
        if (access(p, x_ok) == 0) return .bwrap;
    }
    return .none;
}

pub fn available() bool {
    return detect() != .none;
}

fn appendSbString(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |c| {
        if (c == '"' or c == '\\') try out.append(alloc, '\\');
        try out.append(alloc, c);
    }
    try out.append(alloc, '"');
}

fn appendShellQuoted(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '\'');
    for (s) |c| {
        if (c == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else try out.append(alloc, c);
    }
    try out.append(alloc, '\'');
}

fn appendFilter(alloc: std.mem.Allocator, out: *std.ArrayList(u8), verb: []const u8, path: []const u8) !void {
    try out.appendSlice(alloc, "(");
    try out.appendSlice(alloc, verb);
    try out.appendSlice(alloc, " (subpath ");
    try appendSbString(alloc, out, path);
    try out.appendSlice(alloc, "))\n");
}

/// Deny file contents under `path` and its canonical path. Empty and `/`
/// are skipped. Metadata stays allowed so path lookup can stat the
/// directory itself. Does not re-allow anything underneath; callers that
/// need `.git` or the probe directory add those allows afterwards.
/// Seatbelt uses the last matching rule, and the filter name must match.
fn denyReadTree(alloc: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    try appendFilter(alloc, out, "deny file-read-data", path);
    if (try canonicalPath(alloc, path)) |real| {
        defer alloc.free(real);
        if (!std.mem.eql(u8, real, path)) try appendFilter(alloc, out, "deny file-read-data", real);
    }
}

/// Trees a probe must not read. `/tmp` itself is a symlink to `/private/tmp`
/// on macOS; denying the symlink path blocks later carve-outs, so the real
/// directory is named here. `/var/tmp` is a separate sticky tree (real path
/// `/private/var/tmp`). `/Users` is the macOS home root; `/home` and `/root`
/// are the Linux ones. The probe directory and the user project's `.git`
/// are re-allowed afterwards.
const probe_closed_reads = [_][]const u8{
    "/private/tmp",
    "/private/var/tmp",
    "/var/tmp",
    "/private/var/folders",
    "/var/folders",
    "/Users",
    "/home",
    "/root",
    "/Volumes",
};

fn allowReadTree(alloc: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    try appendFilter(alloc, out, "allow file-read-data", path);
    if (try canonicalPath(alloc, path)) |real| {
        defer alloc.free(real);
        if (!std.mem.eql(u8, real, path)) try appendFilter(alloc, out, "allow file-read-data", real);
    }
}

fn pathExists(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len + 1 > buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return access(buf[0..path.len :0].ptr, 0) == 0;
}

/// Hide `deny` from probe reads. `.git` stays readable so a worktree can
/// still see objects. The probe directory is re-allowed afterwards, which
/// matters when `deny` is an ancestor of that directory. Seatbelt uses the
/// last matching rule. `config`, `hooks`, and `credentials` are denied again
/// after the workspace allow, so a token in git config does not ride along.
fn fenceUserTree(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cwd: []const u8, deny: []const u8) !void {
    if (deny.len == 0 or std.mem.eql(u8, deny, "/")) return;
    try appendFilter(alloc, out, "deny file-read-data", deny);
    if (try canonicalPath(alloc, deny)) |real| {
        defer alloc.free(real);
        if (!std.mem.eql(u8, real, deny)) try appendFilter(alloc, out, "deny file-read-data", real);
    }
    var git_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&git_buf, "{s}/.git", .{deny})) |git| {
        try appendFilter(alloc, out, "allow file-read-data", git);
    } else |_| {}
    if (try canonicalPath(alloc, deny)) |real| {
        defer alloc.free(real);
        if (!std.mem.eql(u8, real, deny)) {
            if (std.fmt.bufPrint(&git_buf, "{s}/.git", .{real})) |git| {
                try appendFilter(alloc, out, "allow file-read-data", git);
            } else |_| {}
        }
    }
    try appendFilter(alloc, out, "allow file-read-data", cwd);
    if (try canonicalPath(alloc, cwd)) |real| {
        defer alloc.free(real);
        if (!std.mem.eql(u8, real, cwd)) try appendFilter(alloc, out, "allow file-read-data", real);
    }
}

extern "c" fn realpath(pathname: [*:0]const u8, resolved_path: [*]u8) ?[*:0]u8;

const git_private = [_][]const u8{ "config", "hooks", "credentials" };

fn denyGitPrivate(alloc: std.mem.Allocator, out: *std.ArrayList(u8), deny: []const u8) !void {
    if (deny.len == 0 or std.mem.eql(u8, deny, "/")) return;
    try denyGitPrivateRoot(alloc, out, deny);
    if (try canonicalPath(alloc, deny)) |real| {
        defer alloc.free(real);
        if (!std.mem.eql(u8, real, deny)) try denyGitPrivateRoot(alloc, out, real);
    }
}

extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;

/// `cwd/.zh-common/objects` is a symlink to the user repository's objects.
/// Allow that `.git` tree, then deny config, hooks, and credentials again.
fn fenceLinkedGit(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cwd: []const u8) !void {
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = std.fmt.bufPrint(&link_buf, "{s}/.zh-common/objects", .{cwd}) catch return;
    if (link.len + 1 > link_buf.len) return;
    link_buf[link.len] = 0;
    var tgt: [std.fs.max_path_bytes]u8 = undefined;
    const n = readlink(link_buf[0..link.len :0].ptr, &tgt, tgt.len);
    if (n <= 0) return;
    const target = tgt[0..@intCast(n)];
    if (target.len == 0 or target[0] != '/') return;
    const slash = std.mem.lastIndexOfScalar(u8, target, '/') orelse return;
    if (slash == 0) return;
    const common = target[0..slash];
    const proj_at = std.mem.lastIndexOfScalar(u8, common, '/') orelse return;
    if (proj_at == 0) return;
    try allowReadTree(alloc, out, common);
    try denyGitPrivate(alloc, out, common[0..proj_at]);
}

fn denyGitPrivateRoot(alloc: std.mem.Allocator, out: *std.ArrayList(u8), deny: []const u8) !void {
    for (git_private) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/.git/{s}", .{ deny, name }) catch continue;
        try appendFilter(alloc, out, "deny file-read-data", path);
    }
}

fn canonicalPath(alloc: std.mem.Allocator, path: []const u8) !?[]u8 {
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len + 1 > zbuf.len) return null;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const p = realpath(zbuf[0..path.len :0].ptr, &out) orelse return null;
    return try alloc.dupe(u8, std.mem.span(p));
}

/// Seatbelt profile: allow defaults, deny all writes, then re-allow writes
/// under the workspace cwd, temp areas and device nodes. `workspace_only`
/// drops the system temp areas so a probe cannot write the rest of `/tmp`.
/// `read_deny` is the user project a probe must not read; empty skips that
/// fence. `.git` under it stays readable. `home_deny` is the user home
/// directory. Probe reads of shared temp (`/tmp` and `/var/tmp`), `/Users`,
/// `/home`, `/root`, `/Volumes`, and `/var/folders` are closed; the probe
/// directory is re-opened last.
pub fn seatbeltProfile(alloc: std.mem.Allocator, cwd: []const u8, workspace_only: bool, read_deny: []const u8, home_deny: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "(version 1)\n(allow default)\n(deny file-write*)\n");
    const shared = [_][]const u8{ "/tmp", "/private/tmp", "/private/var/folders", "/dev" };
    try out.appendSlice(alloc, "(allow file-write* (subpath ");
    try appendSbString(alloc, &out, cwd);
    try out.appendSlice(alloc, "))\n");
    if (workspace_only) {
        if (try canonicalPath(alloc, cwd)) |real| {
            defer alloc.free(real);
            if (!std.mem.eql(u8, real, cwd)) {
                try out.appendSlice(alloc, "(allow file-write* (subpath ");
                try appendSbString(alloc, &out, real);
                try out.appendSlice(alloc, "))\n");
            }
        }
        try out.appendSlice(alloc, "(allow file-write* (subpath \"/dev\"))\n");
        // Deny the shared temp directory, per-user caches, home trees, and
        // mounted volumes. Re-allow the probe and the project's `.git`
        // after that so those carve-outs win.
        for (probe_closed_reads) |root| try denyReadTree(alloc, &out, root);
        try denyReadTree(alloc, &out, home_deny);
        try fenceUserTree(alloc, &out, cwd, read_deny);
        try allowReadTree(alloc, &out, cwd);
        // After the workspace allow, so these paths stay closed even when
        // the probe directory sits inside the project.
        try denyGitPrivate(alloc, &out, read_deny);
        // A probe worktree points its private git dir at the real objects.
        // Allow that tree last, then close config again.
        try fenceLinkedGit(alloc, &out, cwd);
    } else {
        for (shared) |p| {
            try out.appendSlice(alloc, "(allow file-write* (subpath ");
            try appendSbString(alloc, &out, p);
            try out.appendSlice(alloc, "))\n");
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Wrap shell command `inner` so it runs confined. Returns null when no OS
/// mechanism is available; caller frees the returned string.
pub fn confine(alloc: std.mem.Allocator, cwd: []const u8, inner: []const u8, workspace_only: bool, read_deny: []const u8, home_deny: []const u8) !?[]u8 {
    switch (detect()) {
        .none => return null,
        .seatbelt => {
            const profile = try seatbeltProfile(alloc, cwd, workspace_only, read_deny, home_deny);
            defer alloc.free(profile);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            // Enter the probe directory before Seatbelt. The process cwd is
            // often inside the user project or home, and a read deny on that
            // tree makes the shell fail `getcwd` before it can `cd`.
            if (workspace_only) {
                var launch: std.ArrayList(u8) = .empty;
                defer launch.deinit(alloc);
                try launch.appendSlice(alloc, "cd ");
                try appendShellQuoted(alloc, &launch, cwd);
                try launch.appendSlice(alloc, " && exec ");
                try launch.appendSlice(alloc, seatbelt_path);
                try launch.appendSlice(alloc, " -p ");
                try appendShellQuoted(alloc, &launch, profile);
                try launch.appendSlice(alloc, " /bin/sh -c ");
                try appendShellQuoted(alloc, &launch, inner);
                try out.appendSlice(alloc, "/bin/sh -c ");
                try appendShellQuoted(alloc, &out, launch.items);
            } else {
                try out.appendSlice(alloc, seatbelt_path);
                try out.appendSlice(alloc, " -p ");
                try appendShellQuoted(alloc, &out, profile);
                try out.appendSlice(alloc, " /bin/sh -c ");
                try appendShellQuoted(alloc, &out, inner);
            }
            return try out.toOwnedSlice(alloc);
        },
        .bwrap => return try bwrapCommand(alloc, cwd, inner, workspace_only, read_deny, home_deny),
    }
}

const ExistsFn = *const fn ([]const u8) bool;

fn pathIsUnder(parent: []const u8, path: []const u8) bool {
    if (parent.len == 0 or std.mem.eql(u8, parent, "/")) return false;
    if (std.mem.eql(u8, parent, path)) return true;
    if (!std.mem.startsWith(u8, path, parent)) return false;
    return path.len > parent.len and path[parent.len] == '/';
}

fn appendTmpfs(alloc: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    try out.appendSlice(alloc, "--tmpfs ");
    try appendShellQuoted(alloc, out, path);
    try out.append(alloc, ' ');
}

/// Bubblewrap launch line. `exists` decides which mount points are present
/// so tests can describe a Linux tree on any host.
fn bwrapCommandExists(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    inner: []const u8,
    workspace_only: bool,
    read_deny: []const u8,
    home_deny: []const u8,
    exists: ExistsFn,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (workspace_only) {
        try out.appendSlice(alloc, "bwrap --ro-bind / / --dev /dev --proc /proc --chdir ");
        try appendShellQuoted(alloc, &out, cwd);
        try out.append(alloc, ' ');
        var hides: [16][]const u8 = undefined;
        var hide_n: usize = 0;
        const consider = struct {
            fn add(
                list: *[16][]const u8,
                n: *usize,
                path: []const u8,
                present: ExistsFn,
                buf: *std.ArrayList(u8),
                a: std.mem.Allocator,
            ) !void {
                if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
                if (!present(path)) return;
                if (n.* >= list.len) return;
                for (list.*[0..n.*]) |earlier| {
                    if (pathIsUnder(earlier, path)) return;
                }
                try appendTmpfs(a, buf, path);
                list.*[n.*] = path;
                n.* += 1;
            }
        }.add;
        for (probe_closed_reads) |root| try consider(&hides, &hide_n, root, exists, &out, alloc);
        try consider(&hides, &hide_n, "/tmp", exists, &out, alloc);
        try consider(&hides, &hide_n, home_deny, exists, &out, alloc);
        try consider(&hides, &hide_n, read_deny, exists, &out, alloc);
        if (read_deny.len > 0 and !std.mem.eql(u8, read_deny, "/")) {
            const git = try std.fmt.allocPrint(alloc, "{s}/.git", .{read_deny});
            defer alloc.free(git);
            if (exists(git)) {
                var cover: ?[]const u8 = null;
                for (hides[0..hide_n]) |h| {
                    if (pathIsUnder(h, git) and !std.mem.eql(u8, h, git)) {
                        if (cover == null or h.len > cover.?.len) cover = h;
                    }
                }
                if (cover) |root| {
                    const parent_end = std.mem.lastIndexOfScalar(u8, git, '/') orelse git.len;
                    var i: usize = root.len;
                    while (i < parent_end) {
                        if (git[i] == '/') {
                            i += 1;
                            continue;
                        }
                        const slash = std.mem.indexOfScalarPos(u8, git, i, '/') orelse break;
                        if (slash > parent_end) break;
                        try out.appendSlice(alloc, "--dir ");
                        try appendShellQuoted(alloc, &out, git[0..slash]);
                        try out.append(alloc, ' ');
                        i = slash + 1;
                    }
                }
                try out.appendSlice(alloc, "--ro-bind ");
                try appendShellQuoted(alloc, &out, git);
                try out.append(alloc, ' ');
                try appendShellQuoted(alloc, &out, git);
                try out.append(alloc, ' ');
                try hideGitPrivate(alloc, &out, git, exists);
            }
        }
    } else {
        try out.appendSlice(alloc, "bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp ");
    }
    try out.appendSlice(alloc, "--bind ");
    try appendShellQuoted(alloc, &out, cwd);
    try out.appendSlice(alloc, " ");
    try appendShellQuoted(alloc, &out, cwd);
    try out.appendSlice(alloc, " /bin/sh -c ");
    try appendShellQuoted(alloc, &out, inner);
    return try out.toOwnedSlice(alloc);
}

fn hideGitPrivate(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    git: []const u8,
    exists: *const fn ([]const u8) bool,
) !void {
    const files = [_][]const u8{ "config", "credentials" };
    for (files) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ git, name }) catch continue;
        if (!exists(path)) continue;
        try out.appendSlice(alloc, "--ro-bind /dev/null ");
        try appendShellQuoted(alloc, out, path);
        try out.append(alloc, ' ');
    }
    var hooks_buf: [std.fs.max_path_bytes]u8 = undefined;
    const hooks = std.fmt.bufPrint(&hooks_buf, "{s}/hooks", .{git}) catch return;
    if (!exists(hooks)) return;
    try out.appendSlice(alloc, "--tmpfs ");
    try appendShellQuoted(alloc, out, hooks);
    try out.append(alloc, ' ');
}

fn bwrapCommand(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    inner: []const u8,
    workspace_only: bool,
    read_deny: []const u8,
    home_deny: []const u8,
) ![]u8 {
    return bwrapCommandExists(alloc, cwd, inner, workspace_only, read_deny, home_deny, pathExists);
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "seatbelt profile denies writes and names the workspace" {
    const alloc = testing.allocator;
    const p = try seatbeltProfile(alloc, "/tmp/ws", false, "", "");
    defer alloc.free(p);
    try testing.expect(std.mem.indexOf(u8, p, "(deny file-write*)") != null);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-write* (subpath \"/tmp/ws\"))") != null);
    try testing.expect(std.mem.indexOf(u8, p, "/private/var/folders") != null);
}

test "probe seatbelt profile does not open system temp" {
    const alloc = testing.allocator;
    const p = try seatbeltProfile(alloc, "/tmp/zh_rsi_profile_absent", true, "", "");
    defer alloc.free(p);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-write* (subpath \"/tmp/zh_rsi_profile_absent\"))") != null);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-write* (subpath \"/tmp\"))") == null);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-write* (subpath \"/private/tmp\"))") == null);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-write* (subpath \"/private/var/folders\"))") == null);
    try testing.expect(std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/private/tmp\"))") != null);
    try testing.expect(std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/private/var/tmp\"))") != null);
    try testing.expect(std.mem.indexOf(u8, p, "(deny file-read* (subpath \"/private/tmp\"))") == null);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/private/tmp\"))") == null);
}

test "probe seatbelt closes reads outside the probe and system roots" {
    const alloc = testing.allocator;
    const p = try seatbeltProfile(alloc, "/tmp/zh_probe_ws", true, "", "");
    defer alloc.free(p);
    const closed = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/private/tmp\"))") orelse return error.TestUnexpectedResult;
    const vartmp = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/private/var/tmp\"))") orelse return error.TestUnexpectedResult;
    const users = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/Users\"))") orelse return error.TestUnexpectedResult;
    const home = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/home\"))") orelse return error.TestUnexpectedResult;
    const root = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/root\"))") orelse return error.TestUnexpectedResult;
    const probe = std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/tmp/zh_probe_ws\"))") orelse return error.TestUnexpectedResult;
    try testing.expect(closed < probe);
    try testing.expect(vartmp < probe);
    try testing.expect(users < probe);
    try testing.expect(home < probe);
    try testing.expect(root < probe);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/private/tmp\"))") == null);
}

test "probe seatbelt hides the user tree and keeps git metadata" {
    const alloc = testing.allocator;
    const p = try seatbeltProfile(alloc, "/tmp/zh_probe_ws", true, "/tmp/zh_user_proj", "");
    defer alloc.free(p);
    const deny = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/tmp/zh_user_proj\"))") orelse return error.TestUnexpectedResult;
    const git = std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/tmp/zh_user_proj/.git\"))") orelse return error.TestUnexpectedResult;
    const probe = std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/tmp/zh_probe_ws\"))") orelse return error.TestUnexpectedResult;
    try testing.expect(deny < git);
    try testing.expect(git < probe);
    const config = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/tmp/zh_user_proj/.git/config\"))") orelse return error.TestUnexpectedResult;
    const hooks = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/tmp/zh_user_proj/.git/hooks\"))") orelse return error.TestUnexpectedResult;
    try testing.expect(probe < config);
    try testing.expect(config < hooks);
}

test "probe seatbelt hides the home tree before git and the probe" {
    const alloc = testing.allocator;
    const p = try seatbeltProfile(alloc, "/tmp/zh_probe_ws", true, "/tmp/zh_user_proj", "/tmp/zh_fake_home");
    defer alloc.free(p);
    const home = std.mem.indexOf(u8, p, "(deny file-read-data (subpath \"/tmp/zh_fake_home\"))") orelse return error.TestUnexpectedResult;
    const git = std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/tmp/zh_user_proj/.git\"))") orelse return error.TestUnexpectedResult;
    const probe = std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/tmp/zh_probe_ws\"))") orelse return error.TestUnexpectedResult;
    try testing.expect(home < git);
    try testing.expect(git < probe);
    try testing.expect(std.mem.indexOf(u8, p, "(allow file-read-data (subpath \"/tmp/zh_fake_home/.git\"))") == null);
}

test "confine wraps only when a mechanism is available" {
    const alloc = testing.allocator;
    if (try confine(alloc, "/tmp/ws", "echo hi", false, "", "")) |w| {
        defer alloc.free(w);
        try testing.expect(std.mem.indexOf(u8, w, "/bin/sh -c") != null);
    }
}

fn existsAlways(path: []const u8) bool {
    _ = path;
    return true;
}

test "bwrap hides linux homes and keeps project git" {
    const alloc = testing.allocator;
    const cmd = try bwrapCommandExists(alloc, "/tmp/zh_probe", "echo hi", true, "/home/u/proj", "/home/u", existsAlways);
    defer alloc.free(cmd);
    const home = std.mem.indexOf(u8, cmd, "--tmpfs '/home'") orelse return error.TestUnexpectedResult;
    const root = std.mem.indexOf(u8, cmd, "--tmpfs '/root'") orelse return error.TestUnexpectedResult;
    const user = std.mem.indexOf(u8, cmd, "--dir '/home/u'");
    const proj = std.mem.indexOf(u8, cmd, "--dir '/home/u/proj'") orelse return error.TestUnexpectedResult;
    const git = std.mem.indexOf(u8, cmd, "--ro-bind '/home/u/proj/.git' '/home/u/proj/.git'") orelse return error.TestUnexpectedResult;
    const bind = std.mem.indexOf(u8, cmd, "--bind '/tmp/zh_probe' '/tmp/zh_probe'") orelse return error.TestUnexpectedResult;
    try testing.expect(home < proj);
    try testing.expect(root < git);
    try testing.expect(user != null and user.? < proj);
    try testing.expect(proj < git);
    try testing.expect(git < bind);
    const blank = std.mem.indexOf(u8, cmd, "--ro-bind /dev/null '/home/u/proj/.git/config'") orelse return error.TestUnexpectedResult;
    const hooks = std.mem.indexOf(u8, cmd, "--tmpfs '/home/u/proj/.git/hooks'") orelse return error.TestUnexpectedResult;
    try testing.expect(git < blank);
    try testing.expect(blank < bind);
    try testing.expect(hooks < bind);
    try testing.expect(std.mem.indexOf(u8, cmd, "--tmpfs '/home/u'") == null);
    try testing.expect(std.mem.indexOf(u8, cmd, "--tmpfs '/home/u/proj'") == null);
}

test "bwrap hides a project that sits outside the home trees" {
    const alloc = testing.allocator;
    const cmd = try bwrapCommandExists(alloc, "/tmp/zh_probe", "echo hi", true, "/srv/app", "", existsAlways);
    defer alloc.free(cmd);
    const hidden = std.mem.indexOf(u8, cmd, "--tmpfs '/srv/app'") orelse return error.TestUnexpectedResult;
    const git = std.mem.indexOf(u8, cmd, "--ro-bind '/srv/app/.git' '/srv/app/.git'") orelse return error.TestUnexpectedResult;
    const blank = std.mem.indexOf(u8, cmd, "--ro-bind /dev/null '/srv/app/.git/config'") orelse return error.TestUnexpectedResult;
    try testing.expect(hidden < git);
    try testing.expect(git < blank);
    try testing.expect(std.mem.indexOf(u8, cmd, "--dir '/srv'") == null);
}
