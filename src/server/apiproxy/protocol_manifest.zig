//! DSH apiproxy protocol manifest (compatibility contract).
//!
//! The vendored web UI (webui/dist, 0.1.6-alpha.1) speaks the upstream
//! DeepSeek Harness /api RPC surface. This file freezes the subset zharness
//! dispatches, and a test keeps it in sync with router.zig so the documented
//! matrix cannot silently drift.
//!
//! Update this file when a method is added or removed in router.zig, and keep
//! docs/protocol-compat.md in step.

const std = @import("std");

pub const Status = enum {
    /// Fully served on every host.
    implemented,
    /// Dispatched, but returns an upstream error envelope unless the
    /// integrator wired the matching dep (settings/credentials/search/...).
    partial,
};

pub const Method = struct {
    name: []const u8,
    status: Status = .implemented,
    note: []const u8 = "",
};

/// Methods router.zig dispatches. The drift test compares this exact set with
/// the literals in `std.mem.eql(u8, m, "...")`.
pub const dispatched = [_]Method{
    .{ .name = "$events.result", .note = "approval answer channel" },
    .{ .name = "agentPreset.list" },
    .{ .name = "agentPreset.select" },
    .{ .name = "agentPresets.list" },
    .{ .name = "agentPresets.select" },
    .{ .name = "commands.list" },
    .{ .name = "credentials.describe", .status = .partial, .note = "requires a credentials store" },
    .{ .name = "credentials.set", .status = .partial, .note = "requires a credentials store" },
    .{ .name = "credentials.unset", .status = .partial, .note = "requires a credentials store" },
    .{ .name = "directoryPicker.createDirectory" },
    .{ .name = "directoryPicker.list" },
    .{ .name = "dynamic.getClientCode" },
    .{ .name = "dynamic.invoke" },
    .{ .name = "dynamicCordisRunner.inventory" },
    .{ .name = "dynamicCordisRunner.syncInspectManifest" },
    .{ .name = "host.describe" },
    .{ .name = "host.openPath", .status = .partial, .note = "requires the openPath callback" },
    .{ .name = "llm.discoverModels", .status = .partial, .note = "static profile catalog; no endpoint probe" },
    .{ .name = "llm.listConfigurableProviders" },
    .{ .name = "llm.listProviders" },
    .{ .name = "llm.providers" },
    .{ .name = "permissionPresets.catalog" },
    .{ .name = "pluginInventory.list", .status = .partial, .note = "requires the plugin inventory dep" },
    .{ .name = "pluginInventory/list", .status = .partial, .note = "slash alias of pluginInventory.list" },
    .{ .name = "session.cancel" },
    .{ .name = "session.create" },
    .{ .name = "session.fork" },
    .{ .name = "session.history" },
    .{ .name = "session.list" },
    .{ .name = "session.modelCatalog" },
    .{ .name = "session.models" },
    .{ .name = "session.page" },
    .{ .name = "session.prompt" },
    .{ .name = "session.rename" },
    .{ .name = "session.search", .status = .partial, .note = "requires the searchSessions dep (serve wires it)" },
    .{ .name = "session.selectModel" },
    .{ .name = "session/fork", .note = "slash alias of session.fork" },
    .{ .name = "settings.canOpenAgentPresetDirectory", .status = .partial, .note = "requires a settings store" },
    .{ .name = "settings.describe", .status = .partial, .note = "requires a settings store" },
    .{ .name = "settings.mutate", .status = .partial, .note = "requires a settings store" },
    .{ .name = "settings.openDocument", .status = .partial, .note = "requires a settings store and openPath" },
    .{ .name = "settings.replace", .status = .partial, .note = "requires a settings store" },
    .{ .name = "settings.update", .status = .partial, .note = "requires a settings store" },
    .{ .name = "skill.list" },
    .{ .name = "skills.list", .note = "alias of skill.list" },
    .{ .name = "subagent.history" },
    .{ .name = "subagent.list" },
    .{ .name = "subagents.history", .note = "alias of subagent.history" },
    .{ .name = "subagents.list", .note = "alias of subagent.list" },
    .{ .name = "workspace.archiveSession" },
    .{ .name = "workspace.create" },
    .{ .name = "workspace.delete" },
    .{ .name = "workspace.insertBefore" },
    .{ .name = "workspace.insertSessionBefore", .note = "alias of workspace.insertBefore" },
    .{ .name = "workspace.list" },
    .{ .name = "workspace.rename" },
    .{ .name = "zharness.jobs.list", .note = "zharness extension" },
    .{ .name = "zharness.trajectory.get", .note = "zharness extension" },
    .{ .name = "zharness.workflowRun.get", .note = "zharness extension" },
    .{ .name = "zharness.workflowRun.list", .note = "zharness extension" },
};

/// Upstream methods zharness intentionally does not implement.
pub const absent = [_][]const u8{
    "host.listDirectory",
    "host.createDirectory",
};

/// Namespaces dispatched by prefix (no single literal).
pub const prefixes = [_][]const u8{"goal."};

const router_src = @embedFile("router.zig");

fn extractDispatched(alloc: std.mem.Allocator) ![][]const u8 {
    const q: u8 = '"';
    var nb: [40]u8 = undefined;
    const needle = std.fmt.bufPrint(&nb, "std.mem.eql(u8, m, {c}", .{q}) catch unreachable;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, router_src, i, needle)) |p| {
        const start = p + needle.len;
        const end = std.mem.indexOfScalarPos(u8, router_src, start, '"') orelse break;
        try out.append(alloc, router_src[start..end]);
        i = end;
    }
    return out.toOwnedSlice(alloc);
}

test "protocol manifest matches the router dispatch table" {
    const alloc = std.testing.allocator;
    const found = try extractDispatched(alloc);
    defer alloc.free(found);

    for (dispatched) |m| {
        var ok = false;
        for (found) |f| {
            if (std.mem.eql(u8, f, m.name)) {
                ok = true;
                break;
            }
        }
        if (!ok) {
            std.debug.print("manifest lists '{s}' but router.zig does not dispatch it ", .{m.name});
            return error.TestUnexpectedResult;
        }
    }
    for (found) |f| {
        var ok = false;
        for (dispatched) |m| {
            if (std.mem.eql(u8, m.name, f)) {
                ok = true;
                break;
            }
        }
        if (!ok) {
            std.debug.print("router.zig dispatches '{s}' but the manifest omits it ", .{f});
            return error.TestUnexpectedResult;
        }
    }
    for (absent) |name| {
        for (found) |f| {
            if (std.mem.eql(u8, f, name)) {
                std.debug.print("'{s}' is documented as absent but is dispatched ", .{name});
                return error.TestUnexpectedResult;
            }
        }
    }
}
