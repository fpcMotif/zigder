const std = @import("std");
const live_mod = @import("../index/live.zig");
const live_sync = @import("../index/live_sync.zig");
const index_read = @import("../index/read.zig");
const engine_mod = @import("../index/engine.zig");
const fsevents = @import("../index/fsevents.zig");
const search_mod = @import("../search/search.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;

const chain_extra = [_][]const u8{ "c1", "c2", "c3" };
const unknown_parts = [_][]const u8{ "u0", "u1", "u2", "u3" };
const parts_max: usize = 12;
const ancestor_cap: usize = 2;

pub const SyncDirOp = struct { known: u8, file: bool, extra: u8, blocked: u16 };

const PathParts = struct {
    parts: [parts_max][]const u8 = undefined,
    count: usize = 0,
    known_count: usize = 0,

    fn push(pp: *PathParts, part: []const u8) void {
        std.debug.assert(pp.count < parts_max);
        pp.parts[pp.count] = part;
        pp.count += 1;
    }

    fn prefix(pp: *const PathParts, buf: []u8, depth: usize) []const u8 {
        std.debug.assert(depth <= pp.count);
        if (depth == 0) return "/";
        var len: usize = 0;
        for (pp.parts[0..depth]) |part| {
            buf[len] = '/';
            @memcpy(buf[len + 1 ..][0..part.len], part);
            len += 1 + part.len;
        }
        return buf[0..len];
    }
};

fn buildParts(root: []const u8, op: SyncDirOp) PathParts {
    var pp: PathParts = .{};
    var it = std.mem.tokenizeScalar(u8, root, '/');
    while (it.next()) |part| pp.push(part);
    for (chain_extra) |part| pp.push(part);
    pp.count = op.known % (pp.count + 1);
    pp.known_count = pp.count;
    if (op.file) pp.push("f.txt");
    for (unknown_parts[0 .. op.extra % (unknown_parts.len + 1)]) |part| pp.push(part);
    return pp;
}

fn blockedAt(op: SyncDirOp, depth: usize) bool {
    if (depth >= 16) return false;
    return (op.blocked >> @intCast(depth)) & 1 == 1;
}

fn pathBlocked(op: SyncDirOp, depth: usize) bool {
    for (0..depth + 1) |d| {
        if (blockedAt(op, d)) return true;
    }
    return false;
}

fn expectedSyncDepth(pp: *const PathParts, op: SyncDirOp) ?usize {
    const depth = pp.count;
    if (pathBlocked(op, depth)) return null;
    var candidates: [1 + ancestor_cap]usize = undefined;
    var n: usize = 0;
    candidates[n] = depth;
    n += 1;
    var up: usize = 1;
    while (up <= ancestor_cap and up <= depth) : (up += 1) {
        const ancestor = depth - up;
        if (ancestor == 0 and depth > 1) break;
        candidates[n] = ancestor;
        n += 1;
    }
    for (candidates[0..n]) |d| {
        if (d <= pp.known_count and !pathBlocked(op, d)) return d;
    }
    return null;
}

fn checkSyncDir(lv: *const live_mod.Live, root: []const u8, op: SyncDirOp, step: usize) !void {
    const pp = buildParts(root, op);
    var path_buf: [512]u8 = undefined;
    const path = pp.prefix(&path_buf, pp.count);
    var skip_bufs: [16][512]u8 = undefined;
    var skips: [16][]const u8 = undefined;
    var skip_count: usize = 0;
    for (0..pp.count + 1) |d| {
        if (!blockedAt(op, d)) continue;
        skips[skip_count] = pp.prefix(&skip_bufs[skip_count], d);
        skip_count += 1;
    }
    const got = live_sync.resolveSyncDir(lv, path, skips[0..skip_count]);
    var want_buf: [512]u8 = undefined;
    const want: ?[]const u8 = if (expectedSyncDepth(&pp, op)) |d| pp.prefix(&want_buf, d) else null;
    if (want) |w| {
        try ensure(got != null and std.mem.eql(u8, got.?, w), "step {d}: sync of {s} resolved to {?s}, expected {s}", .{ step, path, got, w });
    } else {
        try ensure(got == null, "step {d}: sync of {s} resolved to {?s}, expected none", .{ step, path, got });
    }
}

pub const SyncDirCap = struct {
    pub const name = "sync resolves an event to its nearest indexed folder within two levels";
    pub const steps: usize = 200;
    pub const seeds = [_]u64{ 111, 222, 333, 444 };
    pub const Op = SyncDirOp;

    pub fn gen(r: std.Random) Op {
        const blocked: u16 = if (prop.pick(r, 3) == 0) @as(u16, 1) << @intCast(prop.pick(r, 12)) else 0;
        return .{ .known = prop.pick(r, 16), .file = prop.pick(r, 4) == 0, .extra = prop.pick(r, 8), .blocked = blocked };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        const tmp = try support.TempDir.create("/tmp/zigder-psync");
        defer tmp.cleanup();
        try prop.makeDir(tmp.path(), "/c1");
        try prop.makeDir(tmp.path(), "/c1/c2");
        try prop.makeDir(tmp.path(), "/c1/c2/c3");
        try prop.putFile(tmp.path(), "/c1/f.txt", "f");
        const idx_tmp = try support.TempDir.create("/tmp/zigder-psidx");
        defer idx_tmp.cleanup();
        var ib: [256]u8 = undefined;
        const idx_path = prop.pathOf(&ib, idx_tmp.path(), "/sync.zidx");
        try support.buildRootedIndex(gpa, tmp.path(), idx_path, 1);
        var lv = try live_mod.Live.init(gpa, try index_read.Index.load(idx_path));
        defer lv.deinit();
        for (ops, 0..) |op, step| try checkSyncDir(&lv, tmp.path(), op, step);
    }
};

test "property: sync resolves an event to its nearest indexed folder within two levels (bde1e65)" {
    try prop.check(SyncDirCap, std.testing.allocator);
}

const event_path_count: u8 = 8;

pub const RawEvent = struct { path: u8, flags: u8 };

pub const EventOp = union(enum) {
    batch: struct { len: u8, events: [3]RawEvent },
    start,
    wait,
};

const EventPaths = struct {
    bufs: [event_path_count][256]u8 = undefined,
    lens: [event_path_count]usize = @splat(0),

    fn make(root: []const u8) EventPaths {
        var ep: EventPaths = .{};
        const fixed = [_][]const u8{ "/", "/System/Volumes/Data", "/System/Volumes/Data/", "relative" };
        for (fixed, 0..) |f, i| ep.set(i, "{s}", .{f});
        ep.set(4, "{s}/a", .{root});
        ep.set(5, "{s}/b/", .{root});
        ep.set(6, "{s}/a/deep/none", .{root});
        ep.set(7, "{s}/zz", .{root});
        return ep;
    }

    fn set(ep: *EventPaths, i: usize, comptime fmt_str: []const u8, args: anytype) void {
        ep.lens[i] = (std.fmt.bufPrint(&ep.bufs[i], fmt_str, args) catch unreachable).len;
    }

    fn get(ep: *EventPaths, i: usize) []u8 {
        return ep.bufs[i][0..ep.lens[i]];
    }
};

fn eventFlags(raw: u8) u32 {
    return switch (raw % 12) {
        0, 1, 2, 3 => 0x100,
        4, 5, 6 => fsevents.MUST_SCAN_SUBDIRS,
        7 => fsevents.USER_DROPPED,
        8 => fsevents.KERNEL_DROPPED,
        9 => fsevents.HISTORY_DONE,
        10 => fsevents.HISTORY_DONE | fsevents.USER_DROPPED,
        else => fsevents.MUST_SCAN_SUBDIRS | fsevents.HISTORY_DONE,
    };
}

fn rootEventPath(index: u8) bool {
    return index < 3;
}

fn batchWantsRescan(len: usize, events: []const RawEvent) bool {
    for (events[0..len]) |ev| {
        const flags = eventFlags(ev.flags);
        if ((flags & fsevents.HISTORY_DONE) != 0) continue;
        if ((flags & (fsevents.USER_DROPPED | fsevents.KERNEL_DROPPED)) != 0) return true;
        if ((flags & fsevents.MUST_SCAN_SUBDIRS) != 0 and rootEventPath(ev.path % event_path_count)) return true;
    }
    return false;
}

fn indexHas(gpa: std.mem.Allocator, engine: *engine_mod.Engine, root: []const u8, name: []const u8) !bool {
    var res: search_mod.SearchResults = .{};
    defer res.deinit(gpa);
    try engine.runSearch(gpa, root, name, null, 50, &res);
    for (res.hits.items) |h| {
        if (std.mem.eql(u8, std.fs.path.basename(res.pathOf(h)), name)) return true;
    }
    return false;
}

const EventRun = struct {
    root: []const u8,
    idx_path: []const u8,
    paths: EventPaths,
    late: u16 = 0,
};

fn applyEventOp(gpa: std.mem.Allocator, engine: *engine_mod.Engine, run: *EventRun, op: EventOp, step: usize) !void {
    switch (op) {
        .start => engine.startAsync(run.idx_path, null, run.root, run.root, false) catch {},
        .wait => {
            engine.waitIdle();
            try ensure(!engine.status().indexing, "step {d}: the engine still indexes after waitIdle", .{step});
            try ensure(engine.worker == null, "step {d}: a worker handle outlived waitIdle", .{step});
        },
        .batch => |b| {
            run.late += 1;
            var nb: [32]u8 = undefined;
            const late_name = std.fmt.bufPrint(&nb, "latecomer{d}", .{run.late}) catch unreachable;
            var rb: [64]u8 = undefined;
            try prop.putFile(run.root, std.fmt.bufPrint(&rb, "/late/{s}", .{late_name}) catch unreachable, "z");
            var events: [3]fsevents.Event = undefined;
            const len = 1 + b.len % 3;
            for (b.events[0..len], 0..) |ev, i| {
                events[i] = .{ .path = run.paths.get(ev.path % event_path_count), .flags = eventFlags(ev.flags), .id = 10 + step };
            }
            engine.applyEvents(events[0..len]);
            engine.waitIdle();
            const want = batchWantsRescan(len, &b.events);
            const found = try indexHas(gpa, engine, run.root, late_name);
            try ensure(found == want, "step {d}: rescan expected {}, latecomer indexed {}", .{ step, want, found });
        },
    }
}

pub const EventsRequestRescan = struct {
    pub const name = "a batch requests a rescan exactly when it drops events or rescans the root";
    pub const steps: usize = 24;
    pub const seeds = [_]u64{ 501, 502, 503, 504, 505 };
    pub const Op = EventOp;

    pub fn gen(r: std.Random) Op {
        const roll = prop.pick(r, 10);
        if (roll == 0) return .start;
        if (roll == 1) return .wait;
        var events: [3]RawEvent = undefined;
        for (&events) |*ev| {
            const path = prop.pick(r, event_path_count);
            const flags = prop.pick(r, 12);
            ev.* = .{ .path = path, .flags = if (rootEventPath(path) and flags < 4) flags + 4 else flags };
        }
        return .{ .batch = .{ .len = prop.pick(r, 3), .events = events } };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        const tmp = try support.TempDir.create("/tmp/zigder-pev");
        defer tmp.cleanup();
        try prop.makeDir(tmp.path(), "/a");
        try prop.makeDir(tmp.path(), "/b");
        try prop.makeDir(tmp.path(), "/late");
        try prop.putFile(tmp.path(), "/a/x.txt", "x");
        const idx_tmp = try support.TempDir.create("/tmp/zigder-pevidx");
        defer idx_tmp.cleanup();
        var ib: [256]u8 = undefined;
        const idx_path = prop.pathOf(&ib, idx_tmp.path(), "/ev.zidx");
        try support.buildFlatIndex(gpa, tmp.path(), idx_path, 1);
        var engine = try engine_mod.Engine.initHeadlessWithIndex(gpa, idx_path);
        defer engine.deinit();
        try engine.configure(idx_path, null, tmp.path(), tmp.path(), false);
        var state: EventRun = .{ .root = tmp.path(), .idx_path = idx_path, .paths = EventPaths.make(tmp.path()) };
        for (ops, 0..) |op, step| try applyEventOp(gpa, &engine, &state, op, step);
    }
};

test "property: a batch requests a rescan exactly when it drops events or rescans the root (D1, E3)" {
    try prop.check(EventsRequestRescan, std.testing.allocator);
}
