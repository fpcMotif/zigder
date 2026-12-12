const std = @import("std");
const walk = @import("../index/walk.zig");
const index_read = @import("../index/read.zig");
const live_mod = @import("../index/live.zig");
const live_sync = @import("../index/live_sync.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const Live = live_mod.Live;

const dir_count: u8 = 5;
const dir_rel = [dir_count][]const u8{ "", "/p", "/p/q", "/r", "/s" };
const leaf_count: u8 = 4;
const leaf_names = [leaf_count][]const u8{ "n1", "n2", "n3.txt", "k" };
const universe_max: usize = dir_count + 2 * dir_count * leaf_count;
const dirty_max: usize = 16;

pub const LiveOp = union(enum) {
    write: struct { dir: u8, leaf: u8, size: u8 },
    mkdir: struct { dir: u8, leaf: u8, fill: bool },
    remove: struct { dir: u8, leaf: u8 },
    remove_dir: u8,
    make_dir: u8,
    rescan: u8,
    hold,
    flush,
};

const Dirty = struct {
    paths: [dirty_max][256]u8 = undefined,
    lens: [dirty_max]usize = @splat(0),
    recursive: [dirty_max]bool = @splat(false),
    count: usize = 0,
    holding: bool = false,

    fn mark(d: *Dirty, path: []const u8, recursive: bool) void {
        for (0..d.count) |i| {
            if (std.mem.eql(u8, d.paths[i][0..d.lens[i]], path)) {
                d.recursive[i] = d.recursive[i] or recursive;
                return;
            }
        }
        std.debug.assert(d.count < dirty_max);
        @memcpy(d.paths[d.count][0..path.len], path);
        d.lens[d.count] = path.len;
        d.recursive[d.count] = recursive;
        d.count += 1;
    }
};

fn leafRel(buf: []u8, dir: u8, leaf: u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir_rel[dir], leaf_names[leaf] }) catch unreachable;
}

fn parentOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "/";
}

fn applyDisk(root: []const u8, dirty: *Dirty, op: LiveOp) !void {
    var rb: [256]u8 = undefined;
    var ab: [512]u8 = undefined;
    switch (op) {
        .write => |w| {
            const p = prop.pathOf(&ab, root, leafRel(&rb, w.dir, w.leaf));
            if (!support.existsAt("{s}", .{parentOf(p)})) return;
            try support.removeTree("{s}", .{p});
            try support.writeAt(.{ .zeros = 1 + @as(u32, w.size) * 7 }, "{s}", .{p});
            dirty.mark(parentOf(p), false);
        },
        .mkdir => |m| {
            const p = prop.pathOf(&ab, root, leafRel(&rb, m.dir, m.leaf));
            if (!support.existsAt("{s}", .{parentOf(p)})) return;
            try support.removeTree("{s}", .{p});
            try support.makeDirs("{s}", .{p});
            if (m.fill) try support.writeAt(.{ .text = "abc" }, "{s}/inner", .{p});
            dirty.mark(parentOf(p), false);
            dirty.mark(p, false);
        },
        .remove => |r| {
            const p = prop.pathOf(&ab, root, leafRel(&rb, r.dir, r.leaf));
            if (!support.existsAt("{s}", .{p})) return;
            try support.removeTree("{s}", .{p});
            dirty.mark(parentOf(p), false);
        },
        .remove_dir => |d| {
            if (d == 0) return;
            const p = prop.pathOf(&ab, root, dir_rel[d]);
            if (!support.existsAt("{s}", .{p})) return;
            try support.removeTree("{s}", .{p});
            dirty.mark(parentOf(p), false);
            dirty.mark(p, false);
        },
        .make_dir => |d| {
            const p = prop.pathOf(&ab, root, dir_rel[d]);
            if (support.existsAt("{s}", .{p})) return;
            try support.makeDirs("{s}", .{p});
            dirty.mark(parentOf(p), false);
        },
        .rescan => |d| {
            const p = prop.pathOf(&ab, root, dir_rel[d]);
            if (!support.existsAt("{s}", .{p})) return;
            dirty.mark(p, true);
        },
        .hold => dirty.holding = true,
        .flush => dirty.holding = false,
    }
}

fn syncDirty(gpa: std.mem.Allocator, lv: *Live, dirty: *Dirty) !void {
    var dirs: std.StringHashMapUnmanaged(bool) = .empty;
    defer dirs.deinit(gpa);
    for (0..dirty.count) |i| try dirs.put(gpa, dirty.paths[i][0..dirty.lens[i]], dirty.recursive[i]);
    var specs = live_sync.resolveTargets(gpa, lv, &dirs, &.{});
    defer live_sync.freeSpecs(gpa, &specs);
    var stopping: std.atomic.Value(bool) = .init(false);
    var fetched = live_sync.fetchTargets(gpa, specs.items, &.{}, &stopping);
    defer live_sync.freeFetched(gpa, &fetched);
    var pending: std.ArrayList([]u8) = .empty;
    defer live_sync.freePaths(gpa, &pending);
    for (fetched.items) |*ft| {
        const outcome = try live_sync.applyFetched(lv, ft, &.{}, &pending);
        try ensure(!outcome.need_rebuild, "sync asked for a full rebuild", .{});
    }
    if (pending.items.len > 0) {
        var subs = try live_sync.fetchSubtrees(gpa, pending.items, &.{}, &stopping);
        defer live_sync.freeSubtrees(gpa, &subs);
        try live_sync.applySubtrees(lv, subs.items);
    }
    dirty.count = 0;
}

fn checkPath(lv: *const Live, path: []const u8, step: usize) !void {
    const disk = live_mod.lstatPath(path);
    const seen = lv.entry(path);
    try ensure((disk != null) == (seen != null), "step {d}: {s} on disk={} in live={}", .{ step, path, disk != null, seen != null });
    if (lv.baseAlive(path) != null) {
        if (lv.lookupOverlay(path)) |slot| {
            try ensure(!lv.overlay_items.items[slot].alive, "step {d}: {s} alive in base and overlay", .{ step, path });
        }
    }
    const d = disk orelse return;
    const e = seen.?;
    try ensure((d.kind & 3) == (e.kind & 3), "step {d}: {s} kind disk={d} live={d}", .{ step, path, d.kind & 3, e.kind & 3 });
    if ((d.kind & 3) == walk.KIND_FILE) {
        try ensure(d.size == e.size, "step {d}: {s} size disk={d} live={d}", .{ step, path, d.size, e.size });
    }
}

fn checkLive(lv: *const Live, root: []const u8, step: usize) !void {
    var ab: [512]u8 = undefined;
    var rb: [256]u8 = undefined;
    var ib: [256]u8 = undefined;
    for (0..dir_count) |di| {
        const d: u8 = @intCast(di);
        try checkPath(lv, prop.pathOf(&ab, root, dir_rel[d]), step);
        for (0..leaf_count) |li| {
            const leaf = leafRel(&rb, d, @intCast(li));
            try checkPath(lv, prop.pathOf(&ab, root, leaf), step);
            const inner = std.fmt.bufPrint(&ib, "{s}/inner", .{leaf}) catch unreachable;
            try checkPath(lv, prop.pathOf(&ab, root, inner), step);
        }
    }
}

const SeenPaths = struct {
    paths: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(seen: *SeenPaths, gpa: std.mem.Allocator) void {
        var it = seen.paths.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen.paths.deinit(gpa);
    }

    fn addAlive(seen: *SeenPaths, gpa: std.mem.Allocator, lv: *const Live) !void {
        for (lv.overlay_items.items) |o| {
            if (!o.alive) continue;
            const p = lv.overlayPath(o);
            if (seen.paths.contains(p)) continue;
            const copy = try gpa.dupe(u8, p);
            errdefer gpa.free(copy);
            try seen.paths.put(gpa, copy, {});
        }
    }
};

fn checkSlots(lv: *const Live, seen: *const SeenPaths, step: usize) !void {
    const slots = lv.overlay_items.items.len;
    try ensure(slots == lv.alive_overlay_count + lv.free_slots.items.len, "step {d}: {d} slots != {d} alive + {d} free", .{ step, slots, lv.alive_overlay_count, lv.free_slots.items.len });
    try ensure(slots <= universe_max, "step {d}: {d} overlay slots for {d} possible paths", .{ step, slots, universe_max });
    try ensure(slots <= seen.paths.count(), "step {d}: {d} overlay slots for {d} distinct overlay paths", .{ step, slots, seen.paths.count() });
    var alive: usize = 0;
    for (lv.overlay_items.items) |o| alive += @intFromBool(o.alive);
    try ensure(alive == lv.alive_overlay_count, "step {d}: alive count {d} != {d}", .{ step, lv.alive_overlay_count, alive });
}

pub const LiveOverlay = struct {
    pub const name = "live overlay mirrors the disk";
    pub const steps: usize = 80;
    pub const seeds = [_]u64{ 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008 };
    pub const Op = LiveOp;

    pub fn gen(r: std.Random) Op {
        const dir = prop.pick(r, dir_count);
        const leaf = prop.pick(r, leaf_count);
        return switch (prop.pick(r, 16)) {
            0, 1, 2, 3, 4 => .{ .write = .{ .dir = dir, .leaf = leaf, .size = prop.pick(r, 8) } },
            5, 6 => .{ .mkdir = .{ .dir = dir, .leaf = leaf, .fill = r.boolean() } },
            7, 8, 9 => .{ .remove = .{ .dir = dir, .leaf = leaf } },
            10 => .{ .remove_dir = dir },
            11 => .{ .make_dir = dir },
            12 => .{ .rescan = dir },
            13 => .hold,
            else => .flush,
        };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        const tmp = try support.TempDir.create("/tmp/zigder-plive");
        defer tmp.cleanup();
        const root = tmp.path();
        try support.sh("cd '{s}' && mkdir -p p/q r s && printf 12 > p/n1 && printf 123 > p/q/k && printf 1 > r/n2 && mkdir s/k", .{root});
        const idx_tmp = try support.TempDir.create("/tmp/zigder-plidx");
        defer idx_tmp.cleanup();
        var ib: [256]u8 = undefined;
        const idx_path = prop.pathOf(&ib, idx_tmp.path(), "/live.zidx");
        try support.buildRootedIndex(gpa, root, idx_path, 1);
        var lv = try Live.init(gpa, try index_read.Index.load(idx_path));
        defer lv.deinit();
        try checkLive(&lv, root, 0);
        var dirty: Dirty = .{};
        var seen: SeenPaths = .{};
        defer seen.deinit(gpa);
        for (ops, 1..) |op, step| {
            try applyDisk(root, &dirty, op);
            if (!dirty.holding or dirty.count >= dirty_max - 2) try syncDirty(gpa, &lv, &dirty);
            try seen.addAlive(gpa, &lv);
            try checkSlots(&lv, &seen, step);
            if (dirty.count == 0) try checkLive(&lv, root, step);
        }
    }
};

test "property: the live overlay mirrors the disk and reuses its slots (F1, H12)" {
    try prop.check(LiveOverlay, std.testing.allocator);
}
