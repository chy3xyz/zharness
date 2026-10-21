//! Per-tag harness outcome memory.
//!
//! `dir_path/meta.jsonl` stores one hand-written object per line:
//! `{"tag":"debug","kind":"retry_policy","sig":"verify_before_edit","outcome":"win"}`
//! `open` aggregates wins and losses. A missing file and bad lines are skipped.
//! `recall` borrows hint text from the store; the caller frees only the list.

const std = @import("std");
const Tag = @import("patch.zig").Tag;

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
