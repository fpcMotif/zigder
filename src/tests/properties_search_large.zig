const std = @import("std");
const walk = @import("../index/walk.zig");
const index_read = @import("../index/read.zig");
const index_build = @import("../index/build.zig");
const live_mod = @import("../index/live.zig");
const query_mod = @import("../search/query.zig");
const search_mod = @import("../search/search.zig");
const baseline = @import("../search/baseline.zig");
const search_tests = @import("search.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;

const group_count: usize = 4;
const pack_count: usize = 300;
const packs_per_group: usize = pack_count / group_count;
const pack_files: usize = 220;
const pack_src_files: usize = 10;
const pack_base: usize = 1 + group_count;
const src_base: usize = pack_base + pack_count;
const listing_count: usize = src_base + pack_count;
const large_entries_min: u32 = 60_001;

const syllables = [_][]const u8{ "e", "main", "src", "test", "beta", "rep", "con" };
const exts = [_][]const u8{ ".txt", ".zig", ".md", "" };
const words = [_][]const u8{ "e", "ma", "mai", "main", "src", "rep", "con", "bet", "beta", "test", "pk0", "pk01", "_1", "x", "tes" };
const broad_words = [_][]const u8{ "e", "_e", "e1", "tes", "mai" };
const filters = [_][]const u8{ "ext:zig", "kind:file", "!pk003", "kind:dir", "!src" };

pub const LargeOp = union(enum) {
    query: struct { shape: u8, first: u8, second: u8, scope: u16, filter: u8, wide: bool },
    kill: u32,
};

fn addEntry(gpa: std.mem.Allocator, l: *walk.Listing, name: []const u8, kind: u8, size: u64, child: u32) !void {
    const off: u32 = @intCast(l.names.items.len);
    try l.names.appendSlice(gpa, name);
    try l.ents.append(gpa, .{ .name_off = off, .name_len = @intCast(name.len), .kind = kind, .size = size, .alloc = 4096, .mtime = 1_700_000_000, .child = child });
}

fn fillPack(gpa: std.mem.Allocator, listings: []walk.Listing, p: usize) !void {
    var nb: [64]u8 = undefined;
    const pack = &listings[pack_base + p];
    const src_id: u32 = @intCast(src_base + p);
    try addEntry(gpa, pack, "src", walk.KIND_DIR, 0, src_id);
    for (0..pack_files) |j| {
        const first = syllables[(j + p) % syllables.len];
        const second = syllables[(j / syllables.len) % syllables.len];
        const name = try std.fmt.bufPrint(&nb, "{s}{s}_e{d}{s}", .{ first, second, j, exts[j % exts.len] });
        try addEntry(gpa, pack, name, walk.KIND_FILE, 10 * j, walk.NONE);
    }
    for (0..pack_src_files) |j| {
        const name = try std.fmt.bufPrint(&nb, "main_{d}.zig", .{j});
        try addEntry(gpa, &listings[src_id], name, walk.KIND_FILE, 7 * j, walk.NONE);
    }
}

fn buildLargeIndex(gpa: std.mem.Allocator, idx_path: []const u8) !void {
    var listings: [listing_count]walk.Listing = undefined;
    for (&listings, 0..) |*l, i| l.* = .{ .id = @intCast(i) };
    defer for (&listings) |*l| l.deinit(gpa);
    var nb: [32]u8 = undefined;
    for (0..group_count) |g| {
        const group_name = try std.fmt.bufPrint(&nb, "g{d}", .{g});
        try addEntry(gpa, &listings[0], group_name, walk.KIND_DIR, 0, @intCast(1 + g));
    }
    for (0..pack_count) |p| {
        const pack_name = try std.fmt.bufPrint(&nb, "pk{d:0>3}", .{p});
        try addEntry(gpa, &listings[1 + p / packs_per_group], pack_name, walk.KIND_DIR, 0, @intCast(pack_base + p));
        try fillPack(gpa, &listings, p);
    }
    try index_build.buildFromListings(&listings, 7, 1_700_000_000, "/nohome", idx_path);
}

var large_tmp: ?support.TempDir = null;
var large_path_buf: [256]u8 = undefined;
var large_path_len: usize = 0;

fn largeIndexPath(gpa: std.mem.Allocator) ![]const u8 {
    if (large_tmp == null) {
        const tmp = try support.TempDir.create("/tmp/zigder-plarge");
        errdefer tmp.cleanup();
        const path = prop.pathOf(&large_path_buf, tmp.path(), "/large.zidx");
        try buildLargeIndex(gpa, path);
        large_path_len = path.len;
        large_tmp = tmp;
    }
    return large_path_buf[0..large_path_len];
}

fn dropLargeIndex() void {
    if (large_tmp) |tmp| tmp.cleanup();
    large_tmp = null;
}

fn queryText(buf: []u8, q: @FieldType(LargeOp, "query")) []const u8 {
    const first = words[q.first % words.len];
    const second = words[q.second % words.len];
    const filter = filters[q.filter % filters.len];
    var sb: [32]u8 = undefined;
    const pack = q.scope % pack_count;
    const group = pack / packs_per_group;
    const scope = switch (q.scope % 3) {
        0 => std.fmt.bufPrint(&sb, "in:/g{d}", .{group}),
        1 => std.fmt.bufPrint(&sb, "in:/g{d}/pk{d:0>3}", .{ group, pack }),
        else => std.fmt.bufPrint(&sb, "in:/g{d}/pk{d:0>3}/src", .{ group, pack }),
    } catch unreachable;
    var gb: [16]u8 = undefined;
    const group_scope = std.fmt.bufPrint(&gb, "in:/g{d}", .{group}) catch unreachable;
    return switch (q.shape % 7) {
        0 => std.fmt.bufPrint(buf, "{s} {s}", .{ group_scope, broad_words[q.first % broad_words.len] }),
        6 => std.fmt.bufPrint(buf, "{s} {s}", .{ scope, first }),
        1 => std.fmt.bufPrint(buf, "{s}", .{first}),
        2 => std.fmt.bufPrint(buf, "{s} {s}", .{ first, second }),
        3 => std.fmt.bufPrint(buf, "{s} {s} {s}", .{ scope, first, second }),
        4 => std.fmt.bufPrint(buf, "{s} {s} {s}", .{ first, second, filter }),
        else => std.fmt.bufPrint(buf, "{s} {s}", .{ first, filter }),
    } catch unreachable;
}

fn compareLarge(gpa: std.mem.Allocator, live: *const live_mod.Live, searcher: *search_mod.Searcher, text: []const u8, limit: usize, step: usize) !void {
    var q = query_mod.Query.parse(gpa, text, "/nohome") catch return;
    defer q.deinit(gpa);
    q.limit = limit;
    var res: search_mod.SearchResults = .{};
    defer res.deinit(gpa);
    try searcher.search(gpa, live, &q, &res);
    var oracle = try search_tests.bruteForceSearch(gpa, live, &q, query_mod.nowSecs());
    defer oracle.deinit(gpa);
    try ensure(oracle.items.len == res.hits.items.len, "step {d}: query \"{s}\" limit {d} tier {d}: oracle {d} hits, searcher {d}", .{ step, text, limit, res.tier_used, oracle.items.len, res.hits.items.len });
    for (oracle.items, res.hits.items, 0..) |want, got, i| {
        const same = baseline.unpackIdx(want) == got.idx and baseline.unpackScore(want) == got.score;
        try ensure(same, "step {d}: query \"{s}\" tier {d} hit {d}: oracle idx {d} score {d}, searcher idx {d} score {d}", .{ step, text, res.tier_used, i, baseline.unpackIdx(want), baseline.unpackScore(want), got.idx, got.score });
    }
}

const small_scope_max: usize = 16_384;
const selective_max: usize = 60_000;

fn checkThresholds(gpa: std.mem.Allocator, live: *const live_mod.Live) !void {
    var q = try query_mod.Query.parse(gpa, "e", "/nohome");
    defer q.deinit(gpa);
    q.limit = std.math.maxInt(u32);
    var all = try search_tests.bruteForceSearch(gpa, live, &q, query_mod.nowSecs());
    defer all.deinit(gpa);
    const range = search_mod.scopeRange(&live.base, "/g0") orelse return error.NoScope;
    const range_len = range[1] - range[0];
    try ensure(all.items.len > selective_max, "only {d} entries match \"e\"", .{all.items.len});
    try ensure(range_len > small_scope_max, "scope g0 holds {d} entries, inside the small-scope tier", .{range_len});
    try ensure(range_len < all.items.len / 2, "scope g0 holds {d} of {d} matches", .{ range_len, all.items.len });
}

pub const LargeSearchOracle = struct {
    pub const name = "searcher matches the brute-force oracle above the large-index thresholds";
    pub const steps: usize = 24;
    pub const seeds = [_]u64{ 1201, 1202, 1203 };
    pub const Op = LargeOp;

    pub fn gen(r: std.Random) Op {
        if (prop.pick(r, 8) == 0) return .{ .kill = r.int(u32) };
        return .{ .query = .{
            .shape = prop.pick(r, 7),
            .first = prop.pick(r, words.len),
            .second = prop.pick(r, words.len),
            .scope = r.int(u16),
            .filter = prop.pick(r, filters.len),
            .wide = r.boolean(),
        } };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        const idx_path = try largeIndexPath(gpa);
        var live = try live_mod.Live.init(gpa, try index_read.Index.load(idx_path));
        defer live.deinit();
        try ensure(live.base.n >= large_entries_min, "large index has only {d} entries", .{live.base.n});
        if (ops.len == steps) try checkThresholds(gpa, &live);
        var searcher = search_mod.Searcher.init(gpa);
        defer searcher.deinit();
        var qb: [128]u8 = undefined;
        for (ops, 0..) |op, step| switch (op) {
            .kill => |k| live.killSubtree(1 + k % @as(u32, @intCast(live.base.n - 1))),
            .query => |q| try compareLarge(gpa, &live, &searcher, queryText(&qb, q), if (q.wide) 200 else 15, step),
        };
    }
};

test "property: the searcher matches the brute-force oracle above the large-index thresholds (plans 002, 005, 006)" {
    defer dropLargeIndex();
    try prop.check(LargeSearchOracle, std.testing.allocator);
}
