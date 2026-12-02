//! zharness micro-benchmarks (zig build bench).
//!
//! Honest, self-contained numbers: process startup, binary size, and a few
//! core hot paths. Micro-cases run best-of-5 to damp scheduler noise; the
//! harness itself is always compiled ReleaseFast so the numbers are not
//! dominated by Debug checks. No competitor comparison is implied.

const std = @import("std");
const builtin = @import("builtin");
const model = @import("model/model.zig");
const tool_reg = @import("tool/registry.zig");
const log_mod = @import("session/log.zig");

extern "c" fn clock_gettime(clk_id: c_int, tp: *std.c.timespec) c_int;
const CLOCK_MONOTONIC: c_int = if (builtin.os.tag == .macos or builtin.os.tag == .ios) 6 else 1;

const read_path = ".zig-cache/bench-read.jsonl";

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = clock_gettime(CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn report(label: []const u8, iters: usize, elapsed_ns: u64, checksum: usize) void {
    const per: u64 = if (iters == 0) 0 else elapsed_ns / iters;
    std.debug.print("{s}: {d} iters, {d} ns/op (checksum {d})\n", .{ label, iters, per, checksum });
}

const Case = struct {
    name: []const u8,
    iters: usize,
    run: *const fn (alloc: std.mem.Allocator, io: std.Io) anyerror!usize,
};

fn measure(alloc: std.mem.Allocator, io: std.Io, case: Case, rounds: usize) !void {
    var best: u64 = std.math.maxInt(u64);
    var checksum: usize = 0;
    var r: usize = 0;
    while (r < rounds) : (r += 1) {
        const t0 = nowNs();
        checksum = try case.run(alloc, io);
        const dt = nowNs() - t0;
        if (dt < best) best = dt;
    }
    report(case.name, case.iters, best, checksum);
}

fn caseEscape(alloc: std.mem.Allocator, io: std.Io) !usize {
    _ = io;
    const payload = try alloc.alloc(u8, 4096);
    defer alloc.free(payload);
    @memset(payload, 'x');
    payload[0] = '"';
    payload[1] = '\\';
    payload[2] = '\n';
    var checksum: usize = 0;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try model.escape(alloc, payload, &out);
        checksum +%= out.items.len;
    }
    return checksum;
}

fn caseToolsJson(alloc: std.mem.Allocator, io: std.Io) !usize {
    _ = io;
    var reg = try tool_reg.ToolRegistry.init(alloc);
    defer reg.deinit();
    try tool_reg.registerBuiltins(&reg);
    var checksum: usize = 0;
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        const js = try reg.buildToolsJson(alloc);
        defer alloc.free(js);
        checksum +%= js.len;
    }
    return checksum;
}

fn caseMessageLine(alloc: std.mem.Allocator, io: std.Io) !usize {
    _ = io;
    const msg = model.Message{ .role = .assistant, .content = "hello benchmark world" };
    var checksum: usize = 0;
    var i: usize = 0;
    while (i < 20_000) : (i += 1) {
        const line = try log_mod.messageLine(alloc, @intCast(i), msg);
        defer alloc.free(line);
        checksum +%= line.len;
    }
    return checksum;
}

fn caseAppend(alloc: std.mem.Allocator, io: std.Io) !usize {
    const path = ".zig-cache/bench-log.jsonl";
    std.Io.Dir.deleteFile(.cwd(), io, path) catch {};
    defer std.Io.Dir.deleteFile(.cwd(), io, path) catch {};
    const msg = model.Message{ .role = .user, .content = "append benchmark" };
    var checksum: usize = 0;
    var i: usize = 0;
    while (i < 1_000) : (i += 1) {
        const line = try log_mod.messageLine(alloc, @intCast(i), msg);
        defer alloc.free(line);
        try log_mod.append(io, path, line);
        checksum +%= line.len;
    }
    return checksum;
}

fn freeMessages(alloc: std.mem.Allocator, msgs: []model.Message) void {
    for (msgs) |m| {
        alloc.free(m.content);
        if (m.tool_call_id) |t| alloc.free(t);
        if (m.tool_calls_json) |t| alloc.free(t);
    }
    alloc.free(msgs);
}

/// Build the 1,000-message log once; the timed case must not include setup.
fn setupReadLog(alloc: std.mem.Allocator, io: std.Io) !void {
    std.Io.Dir.deleteFile(.cwd(), io, read_path) catch {};
    const h = try log_mod.headerLine(alloc, "bench");
    defer alloc.free(h);
    try log_mod.append(io, read_path, h);
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const line = try log_mod.messageLine(alloc, @intCast(i + 1), .{ .role = .assistant, .content = "line payload for the read benchmark" });
        defer alloc.free(line);
        try log_mod.append(io, read_path, line);
    }
}

fn caseReadMessages(alloc: std.mem.Allocator, io: std.Io) !usize {
    var checksum: usize = 0;
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        const msgs = try log_mod.readMessages(alloc, io, read_path);
        defer freeMessages(alloc, msgs);
        checksum +%= msgs.len;
    }
    return checksum;
}

fn measureStartup(io: std.Io, runs: usize) !u64 {
    var best: u64 = std.math.maxInt(u64);
    var i: usize = 0;
    while (i < runs) : (i += 1) {
        const t0 = nowNs();
        var child = try std.process.spawn(io, .{
            .argv = &.{ "zig-out/bin/zh", "--help" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        _ = try child.wait(io);
        const dt = nowNs() - t0;
        if (dt < best) best = dt;
    }
    return best;
}

pub fn main() !void {
    // c_allocator (we link libc): page_allocator mmaps every allocation,
    // which distorts read-heavy cases and adds environment-dependent noise.
    const alloc = std.heap.c_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    std.debug.print("zharness bench | {s}/{s} bench={s}\n", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        @tagName(builtin.mode),
    });

    if (std.Io.Dir.statFile(.cwd(), io, "zig-out/bin/zh", .{})) |st| {
        std.debug.print("binary size: {d} bytes\n", .{st.size});
    } else |_| {
        std.debug.print("binary size: (zig-out/bin/zh missing)\n", .{});
    }

    if (measureStartup(io, 9)) |ns| {
        std.debug.print("startup (zh --help, best of 9): {d} ns\n", .{ns});
    } else |e| {
        std.debug.print("startup: skipped ({s})\n", .{@errorName(e)});
    }

    try setupReadLog(alloc, io);
    defer std.Io.Dir.deleteFile(.cwd(), io, read_path) catch {};

    try measure(alloc, io, .{ .name = "model.escape (4 KiB)", .iters = 2000, .run = caseEscape }, 9);
    try measure(alloc, io, .{ .name = "registry.buildToolsJson", .iters = 500, .run = caseToolsJson }, 9);
    try measure(alloc, io, .{ .name = "log.messageLine", .iters = 20_000, .run = caseMessageLine }, 9);
    try measure(alloc, io, .{ .name = "log.append (with fs)", .iters = 1_000, .run = caseAppend }, 9);
    try measure(alloc, io, .{ .name = "log.readMessages (1k msgs)", .iters = 50, .run = caseReadMessages }, 9);

    std.debug.print("done\n", .{});
}
