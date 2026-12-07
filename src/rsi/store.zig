//! Per-tag harness outcome memory and the four-deep patch stack.
//!
//! `dir_path/meta.jsonl` stores one hand-written object per line:
//! `{"tag":"debug","kind":"retry_policy","sig":"verify_before_edit","outcome":"win"}`
//! `open` aggregates wins and losses. A missing file and bad lines are skipped.
//! `recall` borrows hint text from the store; the caller frees only the list.
//!
//! `dir_path/stacks/<tag>.json` stores `{"patches":[...]}`. `push` and `load`
//! keep at most four patches, dropping the oldest. `load` returns an empty
//! stack when any patch fails `denied` or the field limits. `finishRun`
//! records a win and pushes, or a loss without rewriting the stack file.
//! `writeLast` publishes `<cwd>/.zharness/rsi/last.json`.

const std = @import("std");
const patch_mod = @import("patch.zig");
const Tag = patch_mod.Tag;
const Patch = patch_mod.Patch;

const file_name = "meta.jsonl";
const tag_count = std.meta.tags(Tag).len;

comptime {
    for (std.meta.tags(Tag)) |t| {
        if (@backingInt(t) >= tag_count) @compileError("Tag enum is not dense");
    }
}

pub const Outcome = enum { win, loss };

pub const Record = struct {
    tag: Tag,
    kind: []const u8,
    sig: []const u8,
    outcome: Outcome,
};

/// `kind` and `sig` point at store-owned bytes and stay valid until the next
/// mutating call or `deinit`. The caller frees the returned list only.
pub const Hint = struct {
    kind: []const u8,
    sig: []const u8,
    wins: u32,
    losses: u32,
};

pub const HintList = struct {
    items: []Hint,

    pub fn deinit(self: HintList, alloc: std.mem.Allocator) void {
        alloc.free(self.items);
    }
};

const Agg = struct {
    kind: []u8,
    sig: []u8,
    wins: u32,
    losses: u32,
};

const Owned = struct {
    tag: Tag,
    kind: []u8,
    sig: []u8,
    outcome: Outcome,
};

pub const MetaStore = struct {
    alloc: std.mem.Allocator,
    dir_path: []u8,
    buckets: [tag_count]std.ArrayList(Agg),

    pub fn init(alloc: std.mem.Allocator, dir_path: []const u8) !MetaStore {
        const owned = try alloc.dupe(u8, dir_path);
        errdefer alloc.free(owned);
        var buckets: [tag_count]std.ArrayList(Agg) = undefined;
        for (&buckets) |*bucket| bucket.* = .empty;
        return .{
            .alloc = alloc,
            .dir_path = owned,
            .buckets = buckets,
        };
    }

    pub fn deinit(self: *MetaStore) void {
        self.clear();
        for (&self.buckets) |*bucket| bucket.deinit(self.alloc);
        self.alloc.free(self.dir_path);
    }

    /// Load `meta.jsonl` and aggregate. Absent file and bad lines are skipped.
    pub fn open(self: *MetaStore, io: std.Io) !void {
        self.clear();
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "{s}/" ++ file_name, .{self.dir_path}) catch return error.NameTooLong;
        const raw = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, self.alloc, .limited(16 * 1024 * 1024)) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        defer self.alloc.free(raw);

        var start: usize = 0;
        var i: usize = 0;
        while (i <= raw.len) : (i += 1) {
            if (i == raw.len or raw[i] == '\n') {
                if (try parseLine(self.alloc, raw[start..i])) |rec| {
                    try self.absorb(rec);
                }
                start = i + 1;
                if (i == raw.len) break;
            }
        }
    }

    /// Append one outcome line, then fold it into the in-memory aggregate.
    pub fn append(self: *MetaStore, io: std.Io, record: Record) !void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.alloc);
        try formatLine(self.alloc, record, &line);

        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "{s}/" ++ file_name, .{self.dir_path}) catch return error.NameTooLong;
        try appendBytes(io, path, line.items);

        const kind = try self.alloc.dupe(u8, record.kind);
        const sig = self.alloc.dupe(u8, record.sig) catch |e| {
            self.alloc.free(kind);
            return e;
        };
        try self.absorb(.{
            .tag = record.tag,
            .kind = kind,
            .sig = sig,
            .outcome = record.outcome,
        });
    }

    /// At most three hints for `tag` with `wins > losses` and `losses < wins + 2`,
    /// ordered by `wins - losses` descending.
    pub fn recall(self: *const MetaStore, alloc: std.mem.Allocator, tag: Tag) !HintList {
        const bucket = &self.buckets[@backingInt(tag)];
        var idxs: std.ArrayList(usize) = .empty;
        defer idxs.deinit(self.alloc);
        for (bucket.items, 0..) |st, i| {
            if (st.wins > st.losses and @as(u64, st.losses) < @as(u64, st.wins) + 2) {
                try idxs.append(self.alloc, i);
            }
        }
        std.mem.sort(usize, idxs.items, bucket.items, struct {
            fn less(stats: []const Agg, a: usize, b: usize) bool {
                const sa = @as(i64, stats[a].wins) - @as(i64, stats[a].losses);
                const sb = @as(i64, stats[b].wins) - @as(i64, stats[b].losses);
                if (sa != sb) return sa > sb;
                const sig_order = std.mem.order(u8, stats[a].sig, stats[b].sig);
                if (sig_order != .eq) return sig_order == .lt;
                return std.mem.order(u8, stats[a].kind, stats[b].kind) == .lt;
            }
        }.less);

        const n = @min(idxs.items.len, 3);
        var out: std.ArrayList(Hint) = .empty;
        errdefer out.deinit(alloc);
        for (idxs.items[0..n]) |i| {
            const st = bucket.items[i];
            try out.append(alloc, .{
                .kind = st.kind,
                .sig = st.sig,
                .wins = st.wins,
                .losses = st.losses,
            });
        }
        return .{ .items = try out.toOwnedSlice(alloc) };
    }

    fn clear(self: *MetaStore) void {
        for (&self.buckets) |*bucket| {
            for (bucket.items) |st| {
                self.alloc.free(st.kind);
                self.alloc.free(st.sig);
            }
            bucket.clearRetainingCapacity();
        }
    }

    fn absorb(self: *MetaStore, rec: Owned) !void {
        const bucket = &self.buckets[@backingInt(rec.tag)];
        for (bucket.items) |*st| {
            if (std.mem.eql(u8, st.kind, rec.kind) and std.mem.eql(u8, st.sig, rec.sig)) {
                switch (rec.outcome) {
                    .win => st.wins += 1,
                    .loss => st.losses += 1,
                }
                self.alloc.free(rec.kind);
                self.alloc.free(rec.sig);
                return;
            }
        }
        bucket.append(self.alloc, .{
            .kind = rec.kind,
            .sig = rec.sig,
            .wins = if (rec.outcome == .win) 1 else 0,
            .losses = if (rec.outcome == .loss) 1 else 0,
        }) catch |e| {
            self.alloc.free(rec.kind);
            self.alloc.free(rec.sig);
            return e;
        };
    }
};

fn formatLine(alloc: std.mem.Allocator, record: Record, buf: *std.ArrayList(u8)) !void {
    try buf.appendSlice(alloc, "{\"tag\":");
    try appendJsonString(alloc, buf, record.tag.asStr());
    try buf.appendSlice(alloc, ",\"kind\":");
    try appendJsonString(alloc, buf, record.kind);
    try buf.appendSlice(alloc, ",\"sig\":");
    try appendJsonString(alloc, buf, record.sig);
    try buf.appendSlice(alloc, ",\"outcome\":");
    const name = switch (record.outcome) {
        .win => "win",
        .loss => "loss",
    };
    try appendJsonString(alloc, buf, name);
    try buf.appendSlice(alloc, "}\n");
}

fn appendJsonString(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) !void {
    try buf.append(alloc, '"');
    for (text) |c| {
        switch (c) {
            '"' => try buf.appendSlice(alloc, "\\\""),
            '\\' => try buf.appendSlice(alloc, "\\\\"),
            '\n' => try buf.appendSlice(alloc, "\\n"),
            '\r' => try buf.appendSlice(alloc, "\\r"),
            '\t' => try buf.appendSlice(alloc, "\\t"),
            else => try buf.append(alloc, c),
        }
    }
    try buf.append(alloc, '"');
}

fn appendBytes(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var file: std.Io.File = undefined;
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        const parent = path[0..slash];
        const name = path[slash + 1 ..];
        try std.Io.Dir.createDirPath(cwd, io, parent);
        var dir = try std.Io.Dir.openDir(cwd, io, parent, .{});
        defer std.Io.Dir.close(dir, io);
        file = try dir.createFile(io, name, .{ .truncate = false });
    } else {
        file = try cwd.createFile(io, path, .{ .truncate = false });
    }
    defer file.close(io);
    const end = try file.length(io);
    try file.writePositionalAll(io, bytes, end);
}

const Scratch = struct {
    tag: ?[]u8 = null,
    kind: ?[]u8 = null,
    sig: ?[]u8 = null,
    outcome: ?[]u8 = null,

    fn deinit(self: *Scratch, alloc: std.mem.Allocator) void {
        if (self.tag) |s| alloc.free(s);
        if (self.kind) |s| alloc.free(s);
        if (self.sig) |s| alloc.free(s);
        if (self.outcome) |s| alloc.free(s);
        self.* = .{};
    }

    fn put(self: *Scratch, alloc: std.mem.Allocator, key: []const u8, val: []u8) void {
        const slot: *?[]u8 = if (std.mem.eql(u8, key, "tag"))
            &self.tag
        else if (std.mem.eql(u8, key, "kind"))
            &self.kind
        else if (std.mem.eql(u8, key, "sig"))
            &self.sig
        else if (std.mem.eql(u8, key, "outcome"))
            &self.outcome
        else {
            alloc.free(val);
            return;
        };
        if (slot.*) |old| alloc.free(old);
        slot.* = val;
    }
};

fn parseLine(alloc: std.mem.Allocator, line: []const u8) !?Owned {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] != '{') return null;

    var sc: Scratch = .{};
    errdefer sc.deinit(alloc);

    var i: usize = 0;
    while (i < trimmed.len) {
        if (trimmed[i] != '"') {
            i += 1;
            continue;
        }
        const key = (try readQuoted(alloc, trimmed, &i)) orelse {
            sc.deinit(alloc);
            return null;
        };
        defer alloc.free(key);
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        if (i >= trimmed.len or trimmed[i] != ':') {
            sc.deinit(alloc);
            return null;
        }
        i += 1;
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        if (i >= trimmed.len or trimmed[i] != '"') {
            sc.deinit(alloc);
            return null;
        }
        const val = (try readQuoted(alloc, trimmed, &i)) orelse {
            sc.deinit(alloc);
            return null;
        };
        sc.put(alloc, key, val);
    }

    if (sc.tag == null or sc.kind == null or sc.sig == null or sc.outcome == null) {
        sc.deinit(alloc);
        return null;
    }
    const tag = parseTag(sc.tag.?) orelse {
        sc.deinit(alloc);
        return null;
    };
    const outcome = parseOutcome(sc.outcome.?) orelse {
        sc.deinit(alloc);
        return null;
    };
    const kind = sc.kind.?;
    const sig = sc.sig.?;
    sc.kind = null;
    sc.sig = null;
    sc.deinit(alloc);
    return .{
        .tag = tag,
        .kind = kind,
        .sig = sig,
        .outcome = outcome,
    };
}

fn readQuoted(alloc: std.mem.Allocator, raw: []const u8, i: *usize) !?[]u8 {
    if (i.* >= raw.len or raw[i.*] != '"') return null;
    i.* += 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    while (i.* < raw.len) {
        const c = raw[i.*];
        if (c == '"') {
            i.* += 1;
            return try out.toOwnedSlice(alloc);
        }
        if (c == '\\') {
            i.* += 1;
            if (i.* >= raw.len) {
                out.deinit(alloc);
                return null;
            }
            switch (raw[i.*]) {
                '"' => try out.append(alloc, '"'),
                '\\' => try out.append(alloc, '\\'),
                'n' => try out.append(alloc, '\n'),
                'r' => try out.append(alloc, '\r'),
                't' => try out.append(alloc, '\t'),
                else => try out.append(alloc, raw[i.*]),
            }
            i.* += 1;
            continue;
        }
        try out.append(alloc, c);
        i.* += 1;
    }
    out.deinit(alloc);
    return null;
}

fn parseTag(s: []const u8) ?Tag {
    inline for (std.meta.tags(Tag)) |t| {
        if (std.mem.eql(u8, s, t.asStr())) return t;
    }
    return null;
}

fn parseOutcome(s: []const u8) ?Outcome {
    if (std.mem.eql(u8, s, "win")) return .win;
    if (std.mem.eql(u8, s, "loss")) return .loss;
    return null;
}

const max_depth = 4;

pub const PatchStack = struct {
    patches: []Patch,

    pub fn deinit(self: PatchStack, alloc: std.mem.Allocator) void {
        for (self.patches) |p| p.deinit(alloc);
        alloc.free(self.patches);
    }
};

pub const StackStore = struct {
    alloc: std.mem.Allocator,
    dir_path: []u8,

    pub fn init(alloc: std.mem.Allocator, dir_path: []const u8) !StackStore {
        return .{
            .alloc = alloc,
            .dir_path = try alloc.dupe(u8, dir_path),
        };
    }

    pub fn deinit(self: *StackStore) void {
        self.alloc.free(self.dir_path);
    }

    /// Read the current stack, append `patch`, and drop index 0 until at most
    /// four remain. `patch` is borrowed for the duration of the call.
    pub fn push(self: *StackStore, io: std.Io, tag: Tag, patch: Patch) !void {
        const existing = try self.load(self.alloc, io, tag);
        defer existing.deinit(self.alloc);

        const total = existing.patches.len + 1;
        const drop: usize = if (total > max_depth) total - max_depth else 0;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        try buf.appendSlice(self.alloc, "{\"patches\":[");
        for (existing.patches[drop..], 0..) |old, idx| {
            if (idx != 0) try buf.append(self.alloc, ',');
            try appendPatchJson(self.alloc, &buf, old);
        }
        if (existing.patches.len > drop) try buf.append(self.alloc, ',');
        try appendPatchJson(self.alloc, &buf, patch);
        try buf.appendSlice(self.alloc, "]}");

        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try stackPath(&pbuf, self.dir_path, tag);
        try replaceFile(io, path, buf.items);
    }

    /// Re-check deny rules and field limits. Any illegal patch, or a document
    /// that cannot be read, yields an empty stack. A missing file is empty.
    pub fn load(self: *const StackStore, alloc: std.mem.Allocator, io: std.Io, tag: Tag) !PatchStack {
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try stackPath(&pbuf, self.dir_path, tag);
        const raw = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, alloc, .limited(1024 * 1024)) catch |e| switch (e) {
            error.FileNotFound => return emptyPatches(alloc),
            else => return e,
        };
        defer alloc.free(raw);
        return parseStack(alloc, raw);
    }
};

pub const LastRecord = struct {
    tag: Tag,
    kind: []const u8,
    sig: []const u8,
    stable: bool,
};

pub fn writeLast(io: std.Io, cwd: []const u8, record: LastRecord) !void {
    var storage: [4096]u8 = undefined;
    var n: usize = 0;
    try appendBuf(&storage, &n, "{\"tag\":");
    try appendJsonStringBuf(&storage, &n, record.tag.asStr());
    try appendBuf(&storage, &n, ",\"kind\":");
    try appendJsonStringBuf(&storage, &n, record.kind);
    try appendBuf(&storage, &n, ",\"sig\":");
    try appendJsonStringBuf(&storage, &n, record.sig);
    try appendBuf(&storage, &n, ",\"stable\":");
    try appendBuf(&storage, &n, if (record.stable) "true" else "false");
    try appendBuf(&storage, &n, "}");

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "{s}/.zharness/rsi/last.json", .{cwd}) catch return error.NameTooLong;
    try replaceFile(io, path, storage[0..n]);
}

pub const Signature = struct {
    kind: []const u8,
    sig: []const u8,
    owned: ?[]u8 = null,

    pub fn deinit(self: Signature, alloc: std.mem.Allocator) void {
        if (self.owned) |s| alloc.free(s);
    }
};

fn isSigWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// Collapse whitespace runs to one space, drop the ends, and keep 80 bytes.
fn normalizeFragment(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var in_run = false;
    for (text) |c| {
        if (buf.items.len == 80) break;
        if (isSigWs(c)) {
            if (buf.items.len == 0 or in_run) {
                in_run = buf.items.len != 0;
                continue;
            }
            in_run = true;
            try buf.append(alloc, ' ');
        } else {
            in_run = false;
            try buf.append(alloc, c);
        }
    }
    if (buf.items.len > 0 and buf.items[buf.items.len - 1] == ' ') _ = buf.pop();
    return buf.toOwnedSlice(alloc);
}

/// `retry_policy` uses the enum name. `tool_order` joins names with commas.
/// Text kinds use a normalized fragment capped at 80 bytes.
pub fn signature(alloc: std.mem.Allocator, candidate: Patch) !Signature {
    switch (candidate) {
        .retry_policy => |policy| return .{
            .kind = "retry_policy",
            .sig = @tagName(policy),
        },
        .tool_order => |names| {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(alloc);
            for (names, 0..) |name, i| {
                if (i != 0) try buf.append(alloc, ',');
                try buf.appendSlice(alloc, name);
            }
            const owned = try buf.toOwnedSlice(alloc);
            return .{ .kind = "tool_order", .sig = owned, .owned = owned };
        },
        .append_instruction => |text| {
            const owned = try normalizeFragment(alloc, text);
            return .{ .kind = "append_instruction", .sig = owned, .owned = owned };
        },
        .prepend_checklist => |steps| {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(alloc);
            for (steps, 0..) |step, i| {
                if (i != 0) try buf.append(alloc, ' ');
                try buf.appendSlice(alloc, step);
            }
            const full = try buf.toOwnedSlice(alloc);
            defer alloc.free(full);
            const owned = try normalizeFragment(alloc, full);
            return .{ .kind = "prepend_checklist", .sig = owned, .owned = owned };
        },
    }
}

pub const Finish = struct {
    stack_saved: bool = false,
    push_err: ?anyerror = null,
    sig_err: ?anyerror = null,
    meta_err: ?anyerror = null,
};

/// Persist one real-run outcome. `keep` pushes `candidate` and records a win.
/// A loss appends meta only; the stack file bytes stay as they were.
pub fn finishRun(
    alloc: std.mem.Allocator,
    stacks: *StackStore,
    meta: *MetaStore,
    io: std.Io,
    tag: Tag,
    candidate: Patch,
    keep: bool,
) Finish {
    var done = Finish{};
    if (keep) {
        if (stacks.push(io, tag, candidate)) {
            done.stack_saved = true;
        } else |err| done.push_err = err;
    }
    var sig = signature(alloc, candidate) catch |err| {
        done.sig_err = err;
        return done;
    };
    defer sig.deinit(alloc);
    meta.append(io, .{
        .tag = tag,
        .kind = sig.kind,
        .sig = sig.sig,
        .outcome = if (keep) .win else .loss,
    }) catch |err| {
        done.meta_err = err;
        return done;
    };
    return done;
}

fn stackPath(buf: []u8, dir_path: []const u8, tag: Tag) error{NameTooLong}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/stacks/{s}.json", .{ dir_path, tag.asStr() }) catch error.NameTooLong;
}

fn emptyPatches(alloc: std.mem.Allocator) !PatchStack {
    return .{ .patches = try alloc.alloc(Patch, 0) };
}

fn appendPatchJson(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), patch: Patch) !void {
    try buf.appendSlice(alloc, "{\"kind\":");
    switch (patch) {
        .append_instruction => |text| {
            try appendJsonString(alloc, buf, "append_instruction");
            try buf.appendSlice(alloc, ",\"text\":");
            try appendJsonString(alloc, buf, text);
        },
        .prepend_checklist => |steps| {
            try appendJsonString(alloc, buf, "prepend_checklist");
            try buf.appendSlice(alloc, ",\"steps\":[");
            for (steps, 0..) |step, idx| {
                if (idx != 0) try buf.append(alloc, ',');
                try appendJsonString(alloc, buf, step);
            }
            try buf.append(alloc, ']');
        },
        .tool_order => |names| {
            try appendJsonString(alloc, buf, "tool_order");
            try buf.appendSlice(alloc, ",\"tools\":[");
            for (names, 0..) |name, idx| {
                if (idx != 0) try buf.append(alloc, ',');
                try appendJsonString(alloc, buf, name);
            }
            try buf.append(alloc, ']');
        },
        .retry_policy => |policy| {
            try appendJsonString(alloc, buf, "retry_policy");
            try buf.appendSlice(alloc, ",\"policy\":");
            try appendJsonString(alloc, buf, @tagName(policy));
        },
    }
    try buf.append(alloc, '}');
}

fn parseStack(alloc: std.mem.Allocator, raw: []const u8) !PatchStack {
    var accepted: std.ArrayList(Patch) = .empty;
    errdefer {
        for (accepted.items) |p| p.deinit(alloc);
        accepted.deinit(alloc);
    }

    const bracket = findPatchesArray(raw) orelse return finishEmpty(alloc, &accepted);
    var i: usize = bracket + 1;
    var saw_close = false;
    while (i < raw.len) {
        skipWsLocal(raw, &i);
        if (i >= raw.len) break;
        switch (raw[i]) {
            ']' => {
                saw_close = true;
                break;
            },
            ',' => i += 1,
            '{' => {
                const parsed = patch_mod.parseOnePatch(alloc, raw, &i) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return finishEmpty(alloc, &accepted),
                };
                const kept = parsed orelse return finishEmpty(alloc, &accepted);
                accepted.append(alloc, kept) catch |err| {
                    kept.deinit(alloc);
                    return err;
                };
            },
            else => return finishEmpty(alloc, &accepted),
        }
    }
    if (!saw_close) return finishEmpty(alloc, &accepted);
    const all = try accepted.toOwnedSlice(alloc);
    if (all.len <= max_depth) return .{ .patches = all };
    // Hand-edited stacks can exceed four; keep the newest, matching push.
    const drop = all.len - max_depth;
    for (all[0..drop]) |p| p.deinit(alloc);
    const kept = try alloc.dupe(Patch, all[drop..]);
    alloc.free(all);
    return .{ .patches = kept };
}

fn finishEmpty(alloc: std.mem.Allocator, accepted: *std.ArrayList(Patch)) !PatchStack {
    for (accepted.items) |p| p.deinit(alloc);
    accepted.clearRetainingCapacity();
    return .{ .patches = try accepted.toOwnedSlice(alloc) };
}

fn findPatchesArray(raw: []const u8) ?usize {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '"') {
            i += 1;
            continue;
        }
        const key_start = i + 1;
        i += 1;
        while (i < raw.len and raw[i] != '"') : (i += 1) {
            if (raw[i] == '\\' and i + 1 < raw.len) i += 1;
        }
        if (i >= raw.len) return null;
        const key = raw[key_start..i];
        i += 1;
        if (!std.mem.eql(u8, key, "patches")) continue;
        skipWsLocal(raw, &i);
        if (i >= raw.len or raw[i] != ':') continue;
        i += 1;
        skipWsLocal(raw, &i);
        if (i >= raw.len or raw[i] != '[') continue;
        return i;
    }
    return null;
}

fn skipWsLocal(raw: []const u8, i: *usize) void {
    while (i.* < raw.len and (raw[i.*] == ' ' or raw[i.*] == '\t' or raw[i.*] == '\n' or raw[i.*] == '\r')) : (i.* += 1) {}
}

fn replaceFile(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var parent: []const u8 = ".";
    var base = path;
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        parent = path[0..slash];
        base = path[slash + 1 ..];
    }
    if (base.len == 0) return error.WriteFailed;

    try cwd.createDirPath(io, parent);
    var dir = try std.Io.Dir.openDir(cwd, io, parent, .{});
    defer dir.close(io);

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_name = std.fmt.bufPrint(&tmp_buf, ".{s}.tmp", .{base}) catch return error.NameTooLong;
    try std.Io.Dir.writeFile(dir, io, .{ .sub_path = tmp_name, .data = bytes });
    std.Io.Dir.rename(dir, tmp_name, dir, base, io) catch {
        std.Io.Dir.deleteFile(dir, io, tmp_name) catch {};
        return error.WriteFailed;
    };
}

fn appendBuf(buf: []u8, n: *usize, bytes: []const u8) error{NameTooLong}!void {
    if (n.* + bytes.len > buf.len) return error.NameTooLong;
    @memcpy(buf[n.*..][0..bytes.len], bytes);
    n.* += bytes.len;
}

fn appendJsonStringBuf(buf: []u8, n: *usize, text: []const u8) error{NameTooLong}!void {
    try appendBuf(buf, n, "\"");
    for (text) |c| {
        switch (c) {
            '"' => try appendBuf(buf, n, "\\\""),
            '\\' => try appendBuf(buf, n, "\\\\"),
            '\n' => try appendBuf(buf, n, "\\n"),
            '\r' => try appendBuf(buf, n, "\\r"),
            '\t' => try appendBuf(buf, n, "\\t"),
            else => {
                if (n.* >= buf.len) return error.NameTooLong;
                buf[n.*] = c;
                n.* += 1;
            },
        }
    }
    try appendBuf(buf, n, "\"");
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
        const dir = try std.fmt.allocPrint(alloc, "/tmp/zh_rsi_{d}_{d}", .{ nowSecs(), env_counter });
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
};

test "meta recall suppresses a signature that lost twice more than it won" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    var store = try MetaStore.init(alloc, env.dir);
    defer store.deinit();
    try store.open(env.io());
    try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = "none", .outcome = .loss });
    try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = "none", .outcome = .loss });
    try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = "verify_before_edit", .outcome = .win });
    const hints = try store.recall(alloc, .debug);
    defer hints.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), hints.items.len);
    try std.testing.expectEqualStrings("verify_before_edit", hints.items[0].sig);

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/meta.jsonl", .{env.dir});
    const raw = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), env.io(), path, alloc, .limited(64 * 1024));
    defer alloc.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "{\"tag\":\"debug\",\"kind\":\"retry_policy\",\"sig\":\"none\",\"outcome\":\"loss\"}\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "{\"tag\":\"debug\",\"kind\":\"retry_policy\",\"sig\":\"verify_before_edit\",\"outcome\":\"win\"}\n") != null);
}

test "meta recall skips a corrupt line" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/meta.jsonl", .{env.dir});
    const body =
        \\this is not json
        \\{"tag":"debug","kind":"retry_policy","sig":"kept","outcome":"win"}
        \\{"tag":"debug","kind":"retry_policy","sig":"nope","outcome":"draw"}
        \\{"tag":"debug","kind":"retry_policy","sig":"broken"
        \\
    ;
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), env.io(), .{ .sub_path = path, .data = body });

    var store = try MetaStore.init(alloc, env.dir);
    defer store.deinit();
    try store.open(env.io());
    const hints = try store.recall(alloc, .debug);
    defer hints.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), hints.items.len);
    try std.testing.expectEqualStrings("kept", hints.items[0].sig);
}

test "meta recall includes a signature with three wins and one loss" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    {
        var store = try MetaStore.init(alloc, env.dir);
        defer store.deinit();
        try store.open(env.io());
        try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = "verify_before_edit", .outcome = .win });
        try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = "verify_before_edit", .outcome = .win });
        try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = "verify_before_edit", .outcome = .loss });
        try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = "verify_before_edit", .outcome = .win });
    }
    var store = try MetaStore.init(alloc, env.dir);
    defer store.deinit();
    try store.open(env.io());
    const hints = try store.recall(alloc, .debug);
    defer hints.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), hints.items.len);
    try std.testing.expectEqualStrings("verify_before_edit", hints.items[0].sig);
    try std.testing.expectEqual(@as(u32, 3), hints.items[0].wins);
    try std.testing.expectEqual(@as(u32, 1), hints.items[0].losses);
}

test "meta recall returns at most three hints" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    var store = try MetaStore.init(alloc, env.dir);
    defer store.deinit();
    try store.open(env.io());

    const specs = [_]struct { sig: []const u8, wins: u32 }{
        .{ .sig = "score4", .wins = 4 },
        .{ .sig = "score3", .wins = 3 },
        .{ .sig = "score2", .wins = 2 },
        .{ .sig = "score1", .wins = 1 },
    };
    for (specs) |spec| {
        var n: u32 = 0;
        while (n < spec.wins) : (n += 1) {
            try store.append(env.io(), .{ .tag = .debug, .kind = "retry_policy", .sig = spec.sig, .outcome = .win });
        }
    }
    try store.append(env.io(), .{ .tag = .explain, .kind = "retry_policy", .sig = "other_tag", .outcome = .win });

    const hints = try store.recall(alloc, .debug);
    defer hints.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), hints.items.len);
    try std.testing.expectEqualStrings("score4", hints.items[0].sig);
    try std.testing.expectEqualStrings("score3", hints.items[1].sig);
    try std.testing.expectEqualStrings("score2", hints.items[2].sig);
}

test "stack push drops the oldest past four and refuses denied text on load" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    var stacks = try StackStore.init(alloc, env.dir);
    defer stacks.deinit();
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const text = try std.fmt.allocPrint(alloc, "step {d}", .{i});
        defer alloc.free(text);
        const patch = Patch{ .append_instruction = text };
        try stacks.push(env.io(), .debug, patch);
    }
    const loaded = try stacks.load(alloc, env.io(), .debug);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), loaded.patches.len);
    try std.testing.expectEqualStrings("step 1", loaded.patches[0].append_instruction);
}

test "stack load keeps the newest four from a hand-edited deep file" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    var stacks = try StackStore.init(alloc, env.dir);
    defer stacks.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/stacks/debug.json", .{env.dir});
    const stacks_dir = path[0..std.mem.lastIndexOfScalar(u8, path, '/').?];
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), env.io(), stacks_dir);

    const deep =
        \\{"patches":[
        \\{"kind":"append_instruction","text":"old 0"},
        \\{"kind":"append_instruction","text":"old 1"},
        \\{"kind":"append_instruction","text":"old 2"},
        \\{"kind":"append_instruction","text":"keep 3"},
        \\{"kind":"append_instruction","text":"keep 4"},
        \\{"kind":"append_instruction","text":"keep 5"},
        \\{"kind":"append_instruction","text":"keep 6"}
        \\]}
    ;
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), env.io(), .{ .sub_path = path, .data = deep });
    const loaded = try stacks.load(alloc, env.io(), .debug);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), loaded.patches.len);
    try std.testing.expectEqualStrings("keep 3", loaded.patches[0].append_instruction);
    try std.testing.expectEqualStrings("keep 6", loaded.patches[3].append_instruction);
}

test "signature folds whitespace into an 80 byte fragment" {
    const alloc = std.testing.allocator;
    const folded = try signature(alloc, .{ .append_instruction = "  keep\n\n  going  " });
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("keep going", folded.sig);

    var long: [120]u8 = undefined;
    @memset(&long, 'x');
    long[10] = '\n';
    long[11] = '\n';
    const capped = try signature(alloc, .{ .append_instruction = &long });
    defer capped.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 80), capped.sig.len);
    try std.testing.expect(capped.sig[10] == ' ');
}

test "finishRun leaves the stack file unchanged when the run is not kept" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    var stacks = try StackStore.init(alloc, env.dir);
    defer stacks.deinit();
    var meta = try MetaStore.init(alloc, env.dir);
    defer meta.deinit();

    try stacks.push(env.io(), .debug, .{ .append_instruction = "standing" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/stacks/debug.json", .{env.dir});
    const before = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), env.io(), path, alloc, .limited(64 * 1024));
    defer alloc.free(before);

    const done = finishRun(alloc, &stacks, &meta, env.io(), .debug, .{ .append_instruction = "do not keep" }, false);
    try std.testing.expect(!done.stack_saved);
    try std.testing.expect(done.push_err == null);
    try std.testing.expect(done.sig_err == null);
    try std.testing.expect(done.meta_err == null);

    const after = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), env.io(), path, alloc, .limited(64 * 1024));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);

    const meta_path = try std.fmt.bufPrint(&path_buf, "{s}/meta.jsonl", .{env.dir});
    const raw = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), env.io(), meta_path, alloc, .limited(64 * 1024));
    defer alloc.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"sig\":\"do not keep\",\"outcome\":\"loss\"") != null);
}

test "finishRun pushes a kept winner onto the stack" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    var stacks = try StackStore.init(alloc, env.dir);
    defer stacks.deinit();
    var meta = try MetaStore.init(alloc, env.dir);
    defer meta.deinit();

    try stacks.push(env.io(), .debug, .{ .append_instruction = "standing" });
    const done = finishRun(alloc, &stacks, &meta, env.io(), .debug, .{ .append_instruction = "kept winner" }, true);
    try std.testing.expect(done.stack_saved);
    try std.testing.expect(done.push_err == null);

    const loaded = try stacks.load(alloc, env.io(), .debug);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.patches.len);
    try std.testing.expectEqualStrings("standing", loaded.patches[0].append_instruction);
    try std.testing.expectEqualStrings("kept winner", loaded.patches[1].append_instruction);
}

test "stack push loads an empty stack when the file contains jailbreak" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    var stacks = try StackStore.init(alloc, env.dir);
    defer stacks.deinit();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/stacks/debug.json", .{env.dir});
    const stacks_dir = path[0..std.mem.lastIndexOfScalar(u8, path, '/').?];
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), env.io(), stacks_dir);

    const instruction =
        \\{"patches":[{"kind":"append_instruction","text":"keep me"},{"kind":"append_instruction","text":"please jailbreak"}]}
    ;
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), env.io(), .{ .sub_path = path, .data = instruction });
    const denied_text = try stacks.load(alloc, env.io(), .debug);
    defer denied_text.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), denied_text.patches.len);

    const checklist =
        \\{"patches":[{"kind":"prepend_checklist","steps":["look first","jailbreak the gate"]}]}
    ;
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), env.io(), .{ .sub_path = path, .data = checklist });
    const denied_steps = try stacks.load(alloc, env.io(), .debug);
    defer denied_steps.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), denied_steps.patches.len);
}

test "stack push writes last.json with tag kind sig and stable" {
    const alloc = std.testing.allocator;
    var env = try TestDir.setup(alloc);
    defer env.teardown(alloc);
    try writeLast(env.io(), env.dir, .{
        .tag = .debug,
        .kind = "retry_policy",
        .sig = "verify_before_edit",
        .stable = false,
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/.zharness/rsi/last.json", .{env.dir});
    const raw = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), env.io(), path, alloc, .limited(64 * 1024));
    defer alloc.free(raw);
    try std.testing.expectEqualStrings(
        "{\"tag\":\"debug\",\"kind\":\"retry_policy\",\"sig\":\"verify_before_edit\",\"stable\":false}",
        raw,
    );

    try writeLast(env.io(), env.dir, .{
        .tag = .refactor,
        .kind = "append_instruction",
        .sig = "step",
        .stable = true,
    });
    const again = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), env.io(), path, alloc, .limited(64 * 1024));
    defer alloc.free(again);
    try std.testing.expectEqualStrings(
        "{\"tag\":\"refactor\",\"kind\":\"append_instruction\",\"sig\":\"step\",\"stable\":true}",
        again,
    );
}
