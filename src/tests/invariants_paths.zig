const std = @import("std");
const index_read = @import("../index/read.zig");
const baseline = @import("../search/baseline.zig");
const media = @import("../fs/media.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const assert = std.debug.assert;

const alphabet = "/ab";
const raw_len_max: usize = 7;
const component_count_max: usize = 8;

const Strings = struct {
    buf: [raw_len_max]u8 = undefined,
    len: usize = 0,
    digits: [raw_len_max]u8 = @splat(0),
    started: bool = false,

    fn next(s: *Strings) ?[]const u8 {
        if (!s.started) {
            s.started = true;
            return s.buf[0..0];
        }
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            s.digits[i] += 1;
            if (s.digits[i] < alphabet.len) break;
            s.digits[i] = 0;
        }
        if (i == s.len) {
            if (s.len == raw_len_max) return null;
            s.len += 1;
        }
        for (0..s.len) |k| s.buf[k] = alphabet[s.digits[k]];
        return s.buf[0..s.len];
    }
};

fn countStrings() usize {
    var total: usize = 0;
    var power: usize = 1;
    for (0..raw_len_max + 1) |_| {
        total += power;
        power *= alphabet.len;
    }
    return total;
}

fn isNormalized(p: []const u8) bool {
    if (p.len == 0 or p[0] != '/') return false;
    if (p.len == 1) return true;
    if (p[p.len - 1] == '/') return false;
    return std.mem.indexOf(u8, p, "//") == null;
}

const Components = struct {
    items: [component_count_max][]const u8 = undefined,
    count: usize = 0,

    fn of(p: []const u8) Components {
        var c: Components = .{};
        var it = std.mem.tokenizeScalar(u8, p, '/');
        while (it.next()) |comp| {
            assert(c.count < component_count_max);
            c.items[c.count] = comp;
            c.count += 1;
        }
        return c;
    }

    fn startsWith(whole: *const Components, part: *const Components) bool {
        if (part.count > whole.count) return false;
        for (whole.items[0..part.count], part.items[0..part.count]) |a, b| {
            if (!std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }
};

const NormalizedSet = struct {
    store: [2200][raw_len_max]u8 = undefined,
    lens: [2200]u8 = undefined,
    count: usize = 0,

    fn build(set: *NormalizedSet) void {
        var it: Strings = .{};
        var seen: usize = 0;
        while (it.next()) |p| : (seen += 1) {
            assert(seen <= countStrings());
            if (!isNormalized(p)) continue;
            @memcpy(set.store[set.count][0..p.len], p);
            set.lens[set.count] = @intCast(p.len);
            set.count += 1;
        }
        assert(seen == countStrings());
    }

    fn get(set: *const NormalizedSet, i: usize) []const u8 {
        return set.store[i][0..set.lens[i]];
    }
};

test "invariant: hasPathPrefix matches whole components on every normalized path pair up to 7 bytes" {
    var set: NormalizedSet = .{};
    set.build();
    try std.testing.expect(set.count > 100);
    var pairs: usize = 0;
    for (0..set.count) |i| {
        const path = set.get(i);
        const pc = Components.of(path);
        for (0..set.count) |j| {
            const prefix = set.get(j);
            const want = pc.startsWith(&Components.of(prefix));
            const got = index_read.hasPathPrefix(path, prefix);
            try ensure(got == want, "hasPathPrefix({s}, {s}) = {}, components say {}", .{ path, prefix, got, want });
            pairs += 1;
        }
    }
    try std.testing.expectEqual(set.count * set.count, pairs);
}

fn trimOracle(p: []const u8) []const u8 {
    if (p.len <= 1) return p;
    var end = p.len;
    while (end > 0 and p[end - 1] == '/') end -= 1;
    if (end == 0) return "/";
    return p[0..end];
}

test "invariant: trimTrailingSlash strips trailing slashes, keeps the root, and is idempotent on every string up to 7 bytes" {
    var it: Strings = .{};
    var seen: usize = 0;
    while (it.next()) |p| : (seen += 1) {
        const got = index_read.trimTrailingSlash(p);
        try ensure(std.mem.eql(u8, got, trimOracle(p)), "trim({s}) = {s}", .{ p, got });
        try ensure(std.mem.eql(u8, index_read.trimTrailingSlash(got), got), "trim not idempotent on {s}", .{p});
        if (got.len > 1) try ensure(got[got.len - 1] != '/', "trim({s}) ends in a slash", .{p});
        try ensure(Components.of(got).count == Components.of(p).count, "trim({s}) changed the components", .{p});
    }
    try std.testing.expectEqual(countStrings(), seen);
}

const join_names = [_][]const u8{ "a", "b", "ab", "a b", ".x", "x.y.z" };

fn joinOracle(buf: []u8, dir: []const u8, name: []const u8) []const u8 {
    if (std.mem.eql(u8, dir, "/")) return std.fmt.bufPrint(buf, "/{s}", .{name}) catch unreachable;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch unreachable;
}

fn checkJoin(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) !void {
    var want_buf: [64]u8 = undefined;
    const want = joinOracle(&want_buf, dir, name);
    const alloc = try index_read.joinAlloc(gpa, dir, name);
    defer gpa.free(alloc);
    try ensure(std.mem.eql(u8, alloc, want), "joinAlloc({s}, {s}) = {s}", .{ dir, name, alloc });
    try ensure(isNormalized(want), "join({s}, {s}) = {s} is not normalized", .{ dir, name, want });
    try ensure(index_read.hasPathPrefix(want, dir), "join({s}, {s}) is not under the folder", .{ dir, name });
    try ensure(std.mem.eql(u8, std.fs.path.basename(want), name), "basename of {s}", .{want});
    var buf: [64]u8 = undefined;
    for (0..want.len + 2) |size| {
        const got = index_read.joinBuf(buf[0..size], dir, name);
        if (size < want.len) {
            try ensure(got == null, "joinBuf fit {s} in {d} bytes", .{ want, size });
        } else {
            const g = got orelse return ensure(false, "joinBuf refused {s} in {d} bytes", .{ want, size });
            try ensure(std.mem.eql(u8, g, want), "joinBuf({s}, {s}) = {s}", .{ dir, name, g });
        }
    }
}

test "invariant: joinBuf agrees with joinAlloc, fits exactly, and stays under the folder for every normalized folder up to 7 bytes" {
    var set: NormalizedSet = .{};
    set.build();
    for (0..set.count) |i| {
        for (join_names) |name| try checkJoin(std.testing.allocator, set.get(i), name);
    }
}

const score_span: i32 = 1 << 21;
const idx_span: u32 = 1 << 21;
const edge_scores = [_]i32{ std.math.minInt(i32), std.math.minInt(i32) + 1, -1, 0, 1, std.math.maxInt(i32) - 1, std.math.maxInt(i32) };
const edge_idx = [_]u32{ 0, 1, 2, 0x7fff_ffff, 0x8000_0000, std.math.maxInt(u32) - 1, std.math.maxInt(u32) };

fn checkKey(score: i32, idx: u32) !void {
    const k = baseline.packKey(score, idx);
    try ensure(baseline.unpackScore(k) == score, "unpackScore(packKey({d}, {d}))", .{ score, idx });
    try ensure(baseline.unpackIdx(k) == idx, "unpackIdx(packKey({d}, {d}))", .{ score, idx });
}

test "invariant: packKey round-trips and orders by score then lower index on a 2^22 score band and the extremes" {
    var s: i32 = -score_span;
    while (s < score_span) : (s += 1) {
        try checkKey(s, 7);
        try ensure(baseline.packKey(s, 0) < baseline.packKey(s + 1, std.math.maxInt(u32)), "score {d} not below {d}", .{ s, s + 1 });
    }
    var i: u32 = 0;
    while (i < idx_span) : (i += 1) {
        try checkKey(-3, i);
        try checkKey(-3, std.math.maxInt(u32) - i);
        try ensure(baseline.packKey(-3, i) > baseline.packKey(-3, i + 1), "index {d} not above {d}", .{ i, i + 1 });
    }
    for (edge_scores) |es| {
        for (edge_idx) |ei| try checkKey(es, ei);
        if (es < std.math.maxInt(i32)) {
            try ensure(baseline.packKey(es, 0) < baseline.packKey(es + 1, std.math.maxInt(u32)), "edge score {d}", .{es});
        }
    }
}

const icon_dirs = [_][]const u8{ "/a", "/Users/x/Desktop", "/" };
const icon_stems = [_][]const u8{ "f", "report", "x.y" };
const icon_exts = [_][]const u8{ "png", "PNG", "Png", "txt", "app", "tar.gz" };
const icon_sides = [_]u32{ 32, 128, 256 };

test "invariant: cacheKey shares a key per extension and separates containers and sides" {
    var buf_a: [128]u8 = undefined;
    var buf_b: [128]u8 = undefined;
    var keys: std.AutoHashMapUnmanaged(u64, [128]u8) = .empty;
    defer keys.deinit(std.testing.allocator);
    for (icon_dirs) |dir| {
        for (icon_stems) |stem| {
            for (icon_exts) |ext| {
                const a = try std.fmt.bufPrint(&buf_a, "{s}/{s}.{s}", .{ dir, stem, ext });
                const b = try std.fmt.bufPrint(&buf_b, "/other/{s}z.{s}", .{ stem, ext });
                try ensure(media.cacheKey(a, false) == media.cacheKey(b, false), "{s} and {s} differ", .{ a, b });
                try ensure(media.cacheKey(a, true) != media.cacheKey(b, true), "containers {s} and {s} share", .{ a, b });
                for (icon_sides) |side| {
                    const gop = try keys.getOrPut(std.testing.allocator, media.cacheKey(a, true) ^ side);
                    try ensure(!gop.found_existing, "container key collision at {s} side {d}", .{ a, side });
                    gop.value_ptr.* = @splat(0);
                }
            }
        }
    }
    try std.testing.expectEqual(icon_dirs.len * icon_stems.len * icon_exts.len * icon_sides.len, keys.count());
}

test "invariant: pageAfter clamps into the page range for every page, count, and delta in a 41x41x91 box" {
    var count: u32 = 0;
    while (count <= 40) : (count += 1) {
        var current: u32 = 0;
        while (current <= 40) : (current += 1) {
            var delta: i32 = -45;
            while (delta <= 45) : (delta += 1) {
                const got = media.pageAfter(current, count, delta);
                const want: i64 = if (count == 0) 0 else std.math.clamp(@as(i64, current) + delta, 0, @as(i64, count) - 1);
                try ensure(got == want, "pageAfter({d}, {d}, {d}) = {d}", .{ current, count, delta, got });
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 0), media.pageAfter(std.math.maxInt(u32), 0, std.math.minInt(i32)));
    try std.testing.expectEqual(@as(u32, 9), media.pageAfter(std.math.maxInt(u32), 10, std.math.maxInt(i32)));
}
