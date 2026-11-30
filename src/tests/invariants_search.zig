const std = @import("std");
const fmt = @import("../index/fmt.zig");
const fuzzy = @import("../search/fuzzy_simd.zig");
const query_mod = @import("../search/query.zig");
const bitmap = @import("../search/bitmap.zig");
const baseline = @import("../search/baseline.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const assert = std.debug.assert;

const Class = enum { lower, upper, digit, delim, other };

fn classOf(b: u8) Class {
    return switch (b) {
        'a'...'z' => .lower,
        'A'...'Z' => .upper,
        '0'...'9' => .digit,
        ' ', '_', '-', '.', '/', '(', ')', '[', ']', ',', '+', '@' => .delim,
        else => .other,
    };
}

fn bonusOf(prev: Class, cur: Class) i32 {
    if (prev == .delim and cur != .delim) return fuzzy.BONUS_BOUNDARY;
    if (prev == .lower and cur == .upper) return fuzzy.BONUS_CAMEL;
    if ((prev == .lower or prev == .upper) and cur == .digit) return fuzzy.BONUS_CAMEL;
    return 0;
}

fn lenPenaltyOf(len: usize) i32 {
    return @divTrunc(@min(@as(i32, @intCast(len)), 80), 3);
}

fn stemOf(name: []const u8, off: usize) usize {
    const p = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name.len;
    return if (p > off) p else name.len;
}

fn placedOf(name: []const u8, off: usize, start: usize, end_incl: usize, qlen: usize) i32 {
    if (start != off or end_incl + 1 - start != qlen) return 0;
    if (end_incl + 1 == name.len) return 100;
    if (end_incl + 1 == stemOf(name, off)) return 80;
    return 30;
}

fn foldedAt(name: []const u8, from: usize, to: usize, c: u8) ?usize {
    var i = from;
    while (i < to) : (i += 1) {
        if (fmt.fold(name[i]) == c) return i;
    }
    return null;
}

fn scalarOracle(name: []const u8, q: []const u8, cap: i32) ?i32 {
    if (q.len == 0) return 0;
    if (fuzzy.prefixScore(name, q, cap)) |s| return s;
    var end: usize = 0;
    var from: usize = 0;
    for (q) |c| {
        end = foldedAt(name, from, name.len, c) orelse return null;
        from = end + 1;
    }
    const off: usize = @intFromBool(name.len > 1 and name[0] == '.');
    if (q.len == 1) {
        const prev = if (end == 0) Class.delim else classOf(name[end - 1]);
        var single = fuzzy.SCORE_MATCH + bonusOf(prev, classOf(name[end])) * 2;
        if (end == off) single += @min(cap, placedOf(name, off, end, end, 1));
        return single - lenPenaltyOf(name.len);
    }
    var start = end + 1;
    var k = q.len;
    while (k > 0) {
        k -= 1;
        var j = start;
        var found: ?usize = null;
        while (j > 0) {
            j -= 1;
            if (fmt.fold(name[j]) == q[k]) {
                found = j;
                break;
            }
        }
        start = found orelse return null;
    }
    return scoreFrom(name, q, cap, start, end, off);
}

fn scoreFrom(name: []const u8, q: []const u8, cap: i32, start: usize, end: usize, off: usize) ?i32 {
    var score: i32 = 0;
    var at = start;
    var first: i32 = 0;
    for (q, 0..) |c, ki| {
        var run = false;
        if (ki > 0) {
            const last = at;
            at = foldedAt(name, last + 1, end + 1, c) orelse return null;
            run = at == last + 1;
            if (!run) score += fuzzy.GAP_START + @as(i32, @intCast(at - last - 2)) * fuzzy.GAP_EXT;
        }
        const prev = if (at == 0) Class.delim else classOf(name[at - 1]);
        var b = bonusOf(prev, classOf(name[at]));
        if (run) {
            if (b >= fuzzy.BONUS_BOUNDARY and b > first) first = b;
            b = @max(@max(b, first), fuzzy.BONUS_CONSEC);
        } else first = b;
        score += fuzzy.SCORE_MATCH + (if (ki == 0) b * 2 else b);
    }
    return score + @min(placedOf(name, off, start, end, q.len), cap) - lenPenaltyOf(name.len);
}

const Odometer = struct {
    digits: [8]u8 = @splat(0),
    buf: [8]u8 = undefined,
    len: usize,
    len_max: usize,
    chars: []const u8,
    done: bool = false,

    fn init(chars: []const u8, len_min: usize, len_max: usize) Odometer {
        assert(len_max <= 8);
        assert(len_min <= len_max);
        var o: Odometer = .{ .len = len_min, .len_max = len_max, .chars = chars };
        for (0..len_min) |i| o.buf[i] = chars[0];
        return o;
    }

    fn next(o: *Odometer, out: *[8]u8) ?[]const u8 {
        if (o.done) return null;
        const emitted = o.len;
        @memcpy(out[0..emitted], o.buf[0..emitted]);
        var i: usize = 0;
        while (i < o.len) : (i += 1) {
            o.digits[i] += 1;
            if (o.digits[i] < o.chars.len) break;
            o.digits[i] = 0;
        }
        if (i == o.len) {
            if (o.len == o.len_max) o.done = true else o.len += 1;
        }
        for (0..o.len) |k| o.buf[k] = o.chars[o.digits[k]];
        return out[0..emitted];
    }
};

fn checkFuzzyPair(name: []const u8, q: []const u8, cap: i32) !void {
    const want = scalarOracle(name, q, cap);
    const got = fuzzy.fuzzyScoreCapped(name, null, q, cap);
    try ensure(std.meta.eql(got, want), "fuzzy({s}, {s}, {d}) = {any}, scalar {any}", .{ name, q, cap, got, want });
    if (name.len > 64) return;
    for ([_]u8{ 'a', '.' }) |fill| {
        var wide: [64]u8 = @splat(fill);
        @memcpy(wide[0..name.len], name);
        const g = fuzzy.fuzzyScoreCapped(name, &wide, q, cap);
        try ensure(std.meta.eql(g, want), "fuzzy({s}, {s}) reads past the name with fill {c}", .{ name, q, fill });
    }
}

test "invariant: the SIMD fuzzy scorer equals the scalar scorer on every name up to 6 bytes over aB.1 and every query up to 3 bytes" {
    var pairs: usize = 0;
    var names = Odometer.init("aB.1", 0, 6);
    var nbuf: [8]u8 = undefined;
    while (names.next(&nbuf)) |name| {
        var queries = Odometer.init("ab.1", 1, 3);
        var qbuf: [8]u8 = undefined;
        while (queries.next(&qbuf)) |q| {
            try checkFuzzyPair(name, q, 100);
            try checkFuzzyPair(name, q, 30);
            pairs += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 5461 * 84), pairs);
}

const long_chars = "aAbB._- 1z";
const boundary_lens = [_]usize{ 16, 17, 32, 33, 63, 64, 65 };

test "invariant: the SIMD fuzzy scorer equals the scalar scorer on 6000 random names of 7 to 90 bytes" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var nbuf: [90]u8 = undefined;
    var qbuf: [33]u8 = undefined;
    for (0..6000) |case| {
        const nlen = if (case % 4 == 0) boundary_lens[case % boundary_lens.len] else 7 + r.uintLessThan(usize, 84);
        for (nbuf[0..nlen]) |*b| b.* = long_chars[r.uintLessThan(usize, long_chars.len)];
        const qlen = 1 + r.uintLessThan(usize, if (case % 9 == 0) 33 else 6);
        for (qbuf[0..qlen], 0..) |*b, i| {
            const pick = r.uintLessThan(usize, 3);
            b.* = if (pick == 0 and i < nlen) fmt.fold(nbuf[r.uintLessThan(usize, nlen)]) else fmt.fold(long_chars[r.uintLessThan(usize, long_chars.len)]);
        }
        try checkFuzzyPair(nbuf[0..nlen], qbuf[0..qlen], 100);
    }
}

fn tokenFrom(gpa: std.mem.Allocator, q: *query_mod.Query, word: []const u8) !?*const fuzzy.Token {
    const before = q.tokens.items.len;
    try q.pushToken(gpa, word);
    if (q.tokens.items.len == before) return null;
    return &q.tokens.items[q.tokens.items.len - 1];
}

fn checkPruning(name: []const u8, tok: *const fuzzy.Token) !void {
    const full = fuzzy.tokenScore(name, null, std.math.maxInt(u64), tok);
    const m = fmt.nameMask(name);
    const masked = fuzzy.tokenScore(name, null, m, tok);
    try ensure(std.meta.eql(full, masked), "tokenScore({s}, {s}) depends on the mask", .{ name, tok.text });
    if (full != null) try ensure(tok.fits(m), "fits prunes {s} for {s}", .{ name, tok.text });
}

const prune_words = [_][]const u8{ "'a", "'ab", "^a", "^b.", "a$", ".a$", "'a b" };

fn pruneTokens(gpa: std.mem.Allocator, q: *query_mod.Query) !void {
    var wbuf: [8]u8 = undefined;
    var short = Odometer.init("abc. ", 1, 2);
    while (short.next(&wbuf)) |w| {
        if (std.mem.indexOfScalar(u8, w, ' ') != null) continue;
        _ = try tokenFrom(gpa, q, w);
        q.tokens.items[q.tokens.items.len - 1].negate = true;
    }
    for (prune_words) |w| {
        _ = try tokenFrom(gpa, q, w);
        q.tokens.items[q.tokens.items.len - 1].negate = true;
    }
    var typo = Odometer.init("abc", 5, 6);
    while (typo.next(&wbuf)) |w| {
        _ = try tokenFrom(gpa, q, w);
        q.tokens.items[q.tokens.items.len - 1].negate = true;
    }
}

test "invariant: mask pruning never drops a name that scores, on every name up to 6 bytes over ab . and 999 tokens" {
    const gpa = std.testing.allocator;
    var q: query_mod.Query = .{};
    defer q.deinit(gpa);
    try pruneTokens(gpa, &q);
    try std.testing.expectEqual(@as(usize, 999), q.tokens.items.len);
    var names = Odometer.init("ab .", 0, 6);
    var count: usize = 0;
    var nbuf: [8]u8 = undefined;
    while (names.next(&nbuf)) |name| {
        for (q.tokens.items) |*tok| try checkPruning(name, tok);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 5461), count);
}

fn keyLess(_: void, a: u64, b: u64) bool {
    return a > b;
}

fn topKCase(gpa: std.mem.Allocator, r: std.Random, k: usize, pushes: usize) !void {
    var top: bitmap.TopK = .{ .k = k };
    defer top.deinit(gpa);
    var all: std.ArrayList(u64) = .empty;
    defer all.deinit(gpa);
    for (0..pushes) |i| {
        const score: i32 = @as(i32, r.uintLessThan(u16, 200)) - 100;
        const idx: u32 = @intCast(i * 7 + r.uintLessThan(u32, 7));
        try top.push(gpa, score, idx, 0);
        try all.append(gpa, baseline.packKey(score, idx));
        if (r.uintLessThan(u8, 16) == 0) top.compact();
        if (top.full and i % 8 == 0) {
            const sorted = try gpa.dupe(u64, all.items);
            defer gpa.free(sorted);
            std.mem.sort(u64, sorted, {}, keyLess);
            try ensure(top.floor <= sorted[k - 1], "floor {d} above the k-th key {d}", .{ top.floor, sorted[k - 1] });
            try ensure(top.floor_score == baseline.unpackScore(top.floor), "floor_score stale", .{});
        }
    }
    std.mem.sort(u64, all.items, {}, keyLess);
    const got = top.finish();
    const want = all.items[0..@min(k, all.items.len)];
    try ensure(got.len == want.len, "TopK kept {d}, want {d}", .{ got.len, want.len });
    for (got, want) |g, w| try ensure(g.key == w, "TopK key {d}, want {d}", .{ g.key, w });
}

test "invariant: TopK returns the k largest keys in order and its floor never passes the k-th key, 400 random runs" {
    var prng = std.Random.DefaultPrng.init(0x70b);
    const r = prng.random();
    const ks = [_]usize{ 1, 2, 3, 5, 15, 50 };
    for (0..400) |case| {
        try topKCase(std.testing.allocator, r, ks[case % ks.len], 1 + r.uintLessThan(usize, 220));
    }
}

pub const finding_range_filter_overflow_panics = false;

const filter_heads = [_][]const u8{ "ext:", "type:", "kind:", "size:", "mtime:", "modified:", "limit:", "in:/tmp", "zz:", "" };
const filter_tails = [_][]const u8{ "", "png", "app", "image,code", "nope", "file", "d", "x", ">", ">=", "<", "<=", "..", "k", "mb", "t", "w", "y", "mo", ".", "1.5", "!x", "'q", "^b", "e$", "a/b", "\"a b\"" };
const digit_chars = "0123456789";

fn genWord(r: std.Random, buf: []u8) []const u8 {
    var len: usize = 0;
    const head = filter_heads[r.uintLessThan(usize, filter_heads.len)];
    @memcpy(buf[len..][0..head.len], head);
    len += head.len;
    const parts = r.uintLessThan(usize, 4);
    var digit_budget: usize = if (finding_range_filter_overflow_panics) 6 else 72;
    for (0..parts) |_| {
        if (r.boolean() or digit_budget == 0) {
            const tail = filter_tails[r.uintLessThan(usize, filter_tails.len)];
            @memcpy(buf[len..][0..tail.len], tail);
            len += tail.len;
        } else {
            const n = 1 + r.uintLessThan(usize, digit_budget);
            digit_budget -= n;
            for (buf[len..][0..n]) |*b| b.* = digit_chars[r.uintLessThan(usize, digit_chars.len)];
            len += n;
        }
    }
    return buf[0..len];
}

fn checkParsed(q: *const query_mod.Query) !void {
    var positive: usize = 0;
    for (q.tokens.items) |*t| {
        if (!t.negate) positive += 1;
        try ensure(t.text.len > 0, "empty token", .{});
        var mask: u64 = 0;
        for (t.text) |b| {
            try ensure(std.ascii.toLower(b) == b, "token {s} not lowercased", .{t.text});
            mask |= fmt.charBit(b);
        }
        try ensure(mask == t.mask, "token {s} mask stale", .{t.text});
        try ensure((t.loose & ~t.mask) == 0, "token {s} loose outside mask", .{t.text});
        if (!fuzzy.takesTypos(t.text, t.mode)) try ensure(t.loose == 0 and t.start == 0, "token {s} typo bits", .{t.text});
    }
    try ensure(positive <= 8, "{d} positive tokens", .{positive});
}

test "invariant: Query.parse returns a well-formed query or a named error on 3000 generated queries and 3000 random byte strings" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x9a75e);
    const r = prng.random();
    var qbuf: [2048]u8 = undefined;
    var ok: usize = 0;
    for (0..parse_cases) |case| {
        var len: usize = 0;
        if (case % 2 == 0) {
            const words = 1 + r.uintLessThan(usize, 12);
            for (0..words) |_| {
                var wbuf: [128]u8 = undefined;
                const w = genWord(r, &wbuf);
                @memcpy(qbuf[len..][0..w.len], w);
                len += w.len;
                qbuf[len] = ' ';
                len += 1;
            }
        } else {
            len = r.uintLessThan(usize, 48);
            r.bytes(qbuf[0..len]);
        }
        var q = query_mod.Query.parse(gpa, qbuf[0..len], "/Users/x") catch |err| {
            const named = err == error.BadLimit or err == error.BadRange or err == error.UnknownKind or err == error.UnknownType;
            try ensure(named, "parse failed with {s}", .{@errorName(err)});
            continue;
        };
        defer q.deinit(gpa);
        try checkParsed(&q);
        ok += 1;
    }
    try std.testing.expect(ok > parse_cases / 4);
}

const parse_cases: usize = 6000;

test "counterexample: a size filter past 2^64 bytes panics in Query.parse" {
    if (finding_range_filter_overflow_panics) return error.SkipZigTest;
    var q = query_mod.Query.parse(std.testing.allocator, "size:99999999t", "/Users/x") catch return;
    q.deinit(std.testing.allocator);
}

test "counterexample: an mtime filter past 2^64 seconds panics in Query.parse" {
    if (finding_range_filter_overflow_panics) return error.SkipZigTest;
    var q = query_mod.Query.parse(std.testing.allocator, "mtime:999999999999y", "/Users/x") catch return;
    q.deinit(std.testing.allocator);
}
