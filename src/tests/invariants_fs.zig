const std = @import("std");
const fs_ops = @import("../fs/ops.zig");
const media = @import("../fs/media.zig");
const walk = @import("../index/walk.zig");
const index_read = @import("../index/read.zig");
const index_build = @import("../index/build.zig");
const live_mod = @import("../index/live.zig");
const rebuild = @import("../index/rebuild.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const assert = std.debug.assert;

extern "c" fn symlink(target: [*:0]const u8, path: [*:0]const u8) c_int;
extern "c" fn lstat(path: [*:0]const u8, buf: *std.c.Stat) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: u16) c_int;
extern "c" fn clock_gettime_nsec_np(clock_id: c_int) u64;

const clock_uptime_raw: c_int = 8;

const Occupant = enum(u8) { none, file, dir, dangling };
const candidate_count: usize = 3;
const unique_names = [_][]const u8{ "a", "a.txt", ".h", "a.b.c" };

fn lexists(path: []const u8) bool {
    var buf: [1024]u8 = undefined;
    const pz = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    var st: std.c.Stat = undefined;
    return lstat(pz, &st) == 0;
}

fn candidateName(buf: []u8, name: []const u8, copy: bool, n: usize) []const u8 {
    assert(n >= 1);
    if (!copy) {
        if (n == 1) return std.fmt.bufPrint(buf, "{s}", .{name}) catch unreachable;
        return std.fmt.bufPrint(buf, "{s} {d}", .{ name, n }) catch unreachable;
    }
    var stem = name;
    var ext: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        if (dot > 0) {
            stem = name[0..dot];
            ext = name[dot..];
        }
    }
    if (n == 1) return std.fmt.bufPrint(buf, "{s} copy{s}", .{ stem, ext }) catch unreachable;
    return std.fmt.bufPrint(buf, "{s} copy {d}{s}", .{ stem, n, ext }) catch unreachable;
}

fn place(dir: []const u8, rel: []const u8, occ: Occupant) !void {
    var buf: [1024]u8 = undefined;
    const full = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, rel }, 0);
    switch (occ) {
        .none => {},
        .file => try prop.putFile(dir, try std.fmt.bufPrint(buf[600..], "/{s}", .{rel}), "keep"),
        .dir => try prop.makeDir(dir, try std.fmt.bufPrint(buf[600..], "/{s}", .{rel})),
        .dangling => if (symlink("/nonexistent/zigder-target", full) != 0) return error.SymlinkFailed,
    }
}

fn uniqueCase(gpa: std.mem.Allocator, root: []const u8, case: usize, name: []const u8, copy: bool, occ: [candidate_count]Occupant) !void {
    var dbuf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dbuf, "{s}/c{d}", .{ root, case });
    try prop.makeDir(root, dir[root.len..]);
    var cbuf: [128]u8 = undefined;
    for (occ, 1..) |o, n| try place(dir, candidateName(&cbuf, name, copy, n), o);
    if (copy) try place(dir, name, .file);
    var expected: usize = candidate_count + 1;
    for (occ, 1..) |o, n| {
        if (o == .none) {
            expected = n;
            break;
        }
    }
    var sbuf: [512]u8 = undefined;
    const got = if (copy)
        try fs_ops.duplicateItem(gpa, try std.fmt.bufPrint(&sbuf, "{s}/{s}", .{ dir, name }))
    else
        try fs_ops.createFolder(gpa, dir, name);
    defer gpa.free(got);
    var wbuf: [512]u8 = undefined;
    const want = try std.fmt.bufPrint(&wbuf, "{s}/{s}", .{ dir, candidateName(&cbuf, name, copy, expected) });
    try ensure(std.mem.eql(u8, got, want), "case {d}: got {s}, want {s}", .{ case, got, want });
    for (occ, 1..) |o, n| {
        if (o == .none) continue;
        const p = try std.fmt.bufPrint(&sbuf, "{s}/{s}", .{ dir, candidateName(&cbuf, name, copy, n) });
        try ensure(lexists(p), "case {d}: occupant {s} vanished", .{ case, p });
        if (o != .file) continue;
        var content: [16]u8 = undefined;
        try ensure(std.mem.eql(u8, prop.readSmall(p, &content), "keep"), "case {d}: {s} overwritten", .{ case, p });
    }
}

test "invariant: uniqueDest picks the first free name and never reuses a taken one, for every occupancy of 3 slots by file, folder, or dangling link" {
    const tmp = try support.TempDir.create("/tmp/zigder-iuniq");
    defer tmp.cleanup();
    var case: usize = 0;
    for (unique_names) |name| {
        for ([_]bool{ false, true }) |copy| {
            var code: usize = 0;
            while (code < 64) : (code += 1) {
                const occ = [candidate_count]Occupant{ @fromBackingInt(@intCast(code % 4)), @fromBackingInt(@intCast((code / 4) % 4)), @fromBackingInt(@intCast(code / 16)) };
                try uniqueCase(std.testing.allocator, tmp.path(), case, name, copy, occ);
                case += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 512), case);
}

const FakeIcons = struct {
    calls: usize = 0,

    fn draw(ctx: ?*anyopaque, gpa: std.mem.Allocator, full: []const u8, side: u32) ?[]u8 {
        const self: *FakeIcons = @ptrCast(@alignCast(ctx orelse return null));
        self.calls += 1;
        if (std.mem.indexOf(u8, full, "none") != null) return null;
        const bytes = gpa.alloc(u8, @as(usize, side) * side * 4) catch return null;
        @memset(bytes, @truncate(full.len));
        return bytes;
    }
};

const icon_paths = [_][]const u8{ "/a/x.png", "/b/y.png", "/a/dir", "/a/dir2", "/none/q", "/c/z.TXT", "/c/longer-name.md" };
const icon_pts = [_]f32{ 12, 40, 100 };

fn checkIconMaps(live: *const std.AutoHashMapUnmanaged(u64, ?u64), px: *const std.AutoHashMapUnmanaged(u64, []u8)) !usize {
    var bytes: usize = 0;
    var it = px.valueIterator();
    while (it.next()) |b| bytes += b.len;
    var lit = live.valueIterator();
    while (lit.next()) |content| {
        const c = content.* orelse continue;
        try ensure(px.contains(c), "path entry points at missing pixels {d}", .{c});
    }
    return bytes;
}

fn iconRun(gpa: std.mem.Allocator, seed: u64) !void {
    var fake: FakeIcons = .{};
    var cache: media.IconCache = .{
        .gpa = gpa,
        .live_bytes_max = 200_000,
        .live_entries_max = 6,
        .frame_budget_ns = std.math.maxInt(u64),
        .rasterizer = .{ .ctx = &fake, .icon = FakeIcons.draw },
    };
    defer cache.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    for (0..300) |_| {
        if (r.uintLessThan(u8, 6) == 0) {
            cache.beginFrame();
        } else {
            const path = icon_paths[r.uintLessThan(usize, icon_paths.len)];
            const pt = icon_pts[r.uintLessThan(usize, icon_pts.len)];
            const container = std.mem.indexOfScalar(u8, path, '.') == null;
            if (cache.lookup(path, container, pt)) |px| {
                try ensure(px.bgra.len == @as(usize, px.side) * px.side * 4, "pixel size", .{});
                try ensure(px.side == media.sideForPt(pt), "side for {d}", .{pt});
            }
        }
        const live_bytes = try checkIconMaps(&cache.live, &cache.live_px);
        _ = try checkIconMaps(&cache.retired, &cache.retired_px);
        try ensure(cache.live_bytes == live_bytes, "live_bytes {d}, pixels hold {d}", .{ cache.live_bytes, live_bytes });
    }
}

test "invariant: IconCache live_bytes equals the bytes it holds and every path entry has its pixels, 30 random runs of 300 steps" {
    for (0..30) |seed| try iconRun(std.testing.allocator, seed);
}

const base_names = [_][]const u8{ "a", "c" };
const overlay_paths = [_][]const u8{ "/a", "/a/b", "/c", "/a/n1", "/a/n2", "/a/n2/x", "/n3", "/n3/y", "/aa", "/a/n2/xx" };
const drop_paths = [_][]const u8{ "/a", "/a/n2", "/n3", "/", "/a/n", "/aa" };

fn baseListings(gpa: std.mem.Allocator, ls: *std.ArrayList(walk.Listing)) !void {
    var root: walk.Listing = .{ .id = 0 };
    errdefer root.deinit(gpa);
    try root.names.appendSlice(gpa, "ac");
    try root.ents.append(gpa, .{ .name_off = 0, .name_len = 1, .kind = walk.KIND_DIR, .size = 0, .alloc = 0, .mtime = 1, .child = 1 });
    try root.ents.append(gpa, .{ .name_off = 1, .name_len = 1, .kind = walk.KIND_FILE, .size = 5, .alloc = 4096, .mtime = 1, .child = walk.NONE });
    try ls.append(gpa, root);
    var sub: walk.Listing = .{ .id = 1 };
    errdefer sub.deinit(gpa);
    try sub.names.append(gpa, 'b');
    try sub.ents.append(gpa, .{ .name_off = 0, .name_len = 1, .kind = walk.KIND_FILE, .size = 7, .alloc = 4096, .mtime = 1, .child = walk.NONE });
    try ls.append(gpa, sub);
}

fn checkLive(lv: *const live_mod.Live) !void {
    var alive: usize = 0;
    var dead: usize = 0;
    for (lv.overlay_items.items, 0..) |item, slot| {
        if (!item.alive) {
            dead += 1;
            try ensure(std.mem.indexOfScalar(u32, lv.free_slots.items, @intCast(slot)) != null, "dead slot {d} not free", .{slot});
            continue;
        }
        alive += 1;
        const path = lv.overlayPath(item);
        try ensure(lv.lookupOverlay(path) == @as(u32, @intCast(slot)), "lookup({s}) misses slot {d}", .{ path, slot });
        try ensure(std.mem.eql(u8, lv.overlayName(item), std.fs.path.basename(path)), "name of {s}", .{path});
    }
    try ensure(lv.alive_overlay_count == alive, "alive_overlay_count {d}, alive {d}", .{ lv.alive_overlay_count, alive });
    try ensure(lv.overlay_map.count() == alive, "overlay_map holds {d}, alive {d}", .{ lv.overlay_map.count(), alive });
    try ensure(lv.free_slots.items.len == dead, "free_slots {d}, dead {d}", .{ lv.free_slots.items.len, dead });
    var bits: usize = 0;
    for (lv.dead) |w| bits += @popCount(w);
    try ensure(lv.dead_count == bits, "dead_count {d}, bits {d}", .{ lv.dead_count, bits });
}

fn liveRun(gpa: std.mem.Allocator, idx_path: []const u8, seed: u64) !void {
    const idx = try index_read.Index.load(idx_path);
    var lv = try live_mod.Live.init(gpa, idx);
    defer lv.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    for (0..200) |_| {
        const roll = r.uintLessThan(u8, 10);
        if (roll < 6) {
            const p = overlay_paths[r.uintLessThan(usize, overlay_paths.len)];
            const kind: u8 = if (r.boolean()) walk.KIND_DIR else walk.KIND_FILE;
            try lv.putOverlay(p, kind, r.uintLessThan(u64, 1 << 20), 4096, r.int(u32));
        } else if (roll < 8) {
            lv.removePath(overlay_paths[r.uintLessThan(usize, overlay_paths.len)]);
        } else {
            lv.dropOverlaySubtree(drop_paths[r.uintLessThan(usize, drop_paths.len)]);
        }
        try checkLive(&lv);
    }
}

test "invariant: Live overlay counters, map, and free slots agree with a recount, 40 random runs of 200 steps" {
    const gpa = std.testing.allocator;
    const tmp = try support.TempDir.create("/tmp/zigder-ilive");
    defer tmp.cleanup();
    var ls: std.ArrayList(walk.Listing) = .empty;
    defer {
        for (ls.items) |*l| l.deinit(gpa);
        ls.deinit(gpa);
    }
    try baseListings(gpa, &ls);
    var pbuf: [256]u8 = undefined;
    const idx_path = try std.fmt.bufPrint(&pbuf, "{s}/l.zidx", .{tmp.path()});
    try index_build.buildFromListings(ls.items, 1, 1_700_000_000, "/home", idx_path);
    for (0..40) |seed| try liveRun(gpa, idx_path, seed);
}

fn writeScript(dir: []const u8, rel: []const u8, body: []const u8) ![]const u8 {
    try prop.putFile(dir, rel, body);
    var buf: [512]u8 = undefined;
    const pz = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ dir, rel }, 0);
    if (chmod(pz, 0o755) != 0) return error.ChmodFailed;
    return rel;
}

fn readLines(path: []const u8, store: []u8, out: [][:0]const u8) !usize {
    const text = prop.readSmall(path, store);
    var count: usize = 0;
    var start: usize = 0;
    for (0..text.len) |i| {
        if (store[i] != '\n') continue;
        if (count == out.len) return error.TooManyLines;
        store[i] = 0;
        out[count] = store[start..i :0];
        count += 1;
        start = i + 1;
    }
    return count;
}

test "invariant: the rebuild parent passes root, index, and home in the order childMain reads them" {
    const gpa = std.testing.allocator;
    const tmp = try support.TempDir.create("/tmp/zigder-ireb");
    defer tmp.cleanup();
    const dir = tmp.path();
    try prop.makeDir(dir, "/root");
    try prop.putFile(dir, "/root/f.txt", "x");
    var abuf: [512]u8 = undefined;
    const args_path = try std.fmt.bufPrint(&abuf, "{s}/args", .{dir});
    var bbuf: [700]u8 = undefined;
    const body = try std.fmt.bufPrint(&bbuf, "#!/bin/sh\nprintf '%s\\n' \"$@\" > '{s}'\nexit 0\n", .{args_path});
    _ = try writeScript(dir, "/helper.sh", body);
    var ebuf: [512]u8 = undefined;
    const exe = try std.fmt.bufPrint(&ebuf, "{s}/helper.sh", .{dir});
    var rbuf: [512]u8 = undefined;
    const root = try std.fmt.bufPrint(&rbuf, "{s}/root", .{dir});
    var zbuf: [512]u8 = undefined;
    const zidx = try std.fmt.bufPrint(&zbuf, "{s}/out/r.zidx", .{dir});
    try rebuild.run(gpa, exe, root, "/home/x", zidx, null);
    var store: [2048]u8 = undefined;
    var lines: [6][:0]const u8 = undefined;
    const n = try readLines(args_path, &store, &lines);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings(rebuild.build_flag, lines[0]);
    try std.testing.expectEqual(@as(u8, 0), rebuild.childMain(gpa, lines[1..n]));
    var idx = try index_read.Index.load(zidx);
    defer idx.deinit();
    try std.testing.expect(idx.lookup("/f.txt") != null);
}

fn spawnScript(dir: []const u8, rel: []const u8, body: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    _ = try writeScript(dir, rel, body);
    var buf: [512]u8 = undefined;
    const exe = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ dir, rel }, 0);
    return rebuild.spawnAndWait(&.{exe}, cancel);
}

test "invariant: spawnAndWait maps exit 0 to success, any other exit or signal to ChildFailed, and cancel to a prompt Canceled" {
    const tmp = try support.TempDir.create("/tmp/zigder-ispawn");
    defer tmp.cleanup();
    const dir = tmp.path();
    try spawnScript(dir, "/ok.sh", "#!/bin/sh\nexit 0\n", null);
    try std.testing.expectError(error.ChildFailed, spawnScript(dir, "/three.sh", "#!/bin/sh\nexit 3\n", null));
    try std.testing.expectError(error.ChildFailed, spawnScript(dir, "/kill.sh", "#!/bin/sh\nkill -9 $$\n", null));
    try std.testing.expectError(error.SpawnFailed, rebuild.spawnAndWait(&.{"/nonexistent/zigder-helper"}, null));
    var canceled: std.atomic.Value(bool) = .init(true);
    const t0 = clock_gettime_nsec_np(clock_uptime_raw);
    try std.testing.expectError(error.Canceled, spawnScript(dir, "/sleep.sh", "#!/bin/sh\nexec sleep 30\n", &canceled));
    const elapsed_ms = (clock_gettime_nsec_np(clock_uptime_raw) - t0) / 1_000_000;
    try std.testing.expect(elapsed_ms < 3000);
    const many = [_][*:0]const u8{ "/bin/true", "1", "2", "3", "4", "5", "6", "7" };
    try std.testing.expectError(error.TooManyArgs, rebuild.spawnAndWait(&many, null));
}
