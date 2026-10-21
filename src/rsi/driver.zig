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
