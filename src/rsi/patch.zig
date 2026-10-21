const std = @import("std");

pub const Tag = enum {
    code_edit,
    debug,
    refactor,
    explain,
    @"test",
    other,

    pub fn asStr(self: Tag) []const u8 {
        return switch (self) {
            .code_edit => "code_edit",
            .debug => "debug",
            .refactor => "refactor",
            .explain => "explain",
            .@"test" => "test",
            .other => "other",
        };
    }
};

pub fn classifyTag(prompt: []const u8) Tag {
    const rules = [_]struct { needle: []const u8, tag: Tag }{
        .{ .needle = "debug", .tag = .debug },
        .{ .needle = "refactor", .tag = .refactor },
        .{ .needle = "explain", .tag = .explain },
        .{ .needle = "test", .tag = .@"test" },
        .{ .needle = "edit", .tag = .code_edit },
    };
    for (rules) |rule| {
        if (containsIgnoreCase(prompt, rule.needle)) return rule.tag;
    }
    return .other;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (windowEqualsIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn windowEqualsIgnoreCase(window: []const u8, needle: []const u8) bool {
    for (window, needle) |hay, ned| {
        if (std.ascii.toLower(hay) != std.ascii.toLower(ned)) return false;
    }
    return true;
}

test "classifyTag picks the first closed-vocabulary hit" {
    try std.testing.expectEqual(Tag.debug, classifyTag("please debug this panic"));
    try std.testing.expectEqual(Tag.refactor, classifyTag("refactor the parser"));
    try std.testing.expectEqual(Tag.explain, classifyTag("explain this loop"));
    try std.testing.expectEqual(Tag.@"test", classifyTag("add a test for tags"));
    try std.testing.expectEqual(Tag.code_edit, classifyTag("edit src/main.zig"));
    try std.testing.expectEqual(Tag.other, classifyTag("hello"));

    try std.testing.expectEqual(Tag.debug, classifyTag("debug this test"));
    try std.testing.expectEqual(Tag.explain, classifyTag("explain then edit"));

    try std.testing.expectEqual(Tag.debug, classifyTag("DEBUG"));
    try std.testing.expectEqual(Tag.refactor, classifyTag("ReFactor"));
    try std.testing.expectEqual(Tag.code_edit, classifyTag("EDIT"));
}
