//! Single source of the user-visible version.
//!
//! Keep in sync with the `version` field in build.zig.zon and with release
//! tags (vX.Y.Z); the release workflow tags whatever this commit says.
const std = @import("std");
const builtin = @import("builtin");

pub const version = "0.2.1";

/// The line `zh --version` prints: version plus the exact build it came from.
pub const summary = "zharness " ++ version ++ " (" ++
    @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ ", " ++
    @tagName(builtin.mode) ++ ")";

test "version is semver and the summary names the build" {
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, version, "."));
    try std.testing.expect(std.mem.startsWith(u8, summary, "zharness " ++ version));
    try std.testing.expect(std.mem.indexOf(u8, summary, @tagName(builtin.mode)) != null);
}
