const std = @import("std");
const index_read = @import("../index/read.zig");
const fuzzy = @import("fuzzy_simd.zig");
const live_mod = @import("../index/live.zig");
const search_nfa = @import("nfa.zig");
const memo = @import("memo.zig");
const bitmap_tier = @import("bitmap.zig");

const BUCKETS: usize = 2048;
const BUDGET_DIV: usize = 6;
const BUDGET_MIN: usize = 4096;
const PROJECT_MIN: usize = 2048;
const MULTI_NAMES_DIV: usize = 2;
const MULTI_DIRS_DIV: usize = 16;
const MULTI_DIRECT_MAX: usize = 2048;
const NO_SCORE: i16 = std.math.minInt(i16);

pub const Outcome = enum { skipped, partial, done };

pub const Pruner = struct {
    miss: [256]i32 = @splat(0),
    done: []const u8 = &.{},

    pub inline fn skip(p: *const Pruner, m: search_nfa.NameHitEntry, mi: usize, top: *const bitmap_tier.TopK) bool {
        if (p.done[mi] != 0) return true;
        return top.full and nameBound(m, &p.miss) < top.floor_score;
    }
};

inline fn nameBound(m: search_nfa.NameHitEntry, miss: *const [256]i32) i32 {
    const tweak: i32 = 10 + @as(i32, if (m.is_app) 25 else 0) - @as(i32, if (m.is_dot) 8 else 0);
    return m.score + miss[m.bits] + tweak;
}

fn maxI8(xs: []const i8) i32 {
    const V = @Vector(64, i8);
    var acc: V = @splat(std.math.minInt(i8));
    var i: usize = 0;
    while (i + 64 <= xs.len) : (i += 64) acc = @max(acc, @as(V, xs[i..][0..64].*));
    var m: i8 = @reduce(.Max, acc);
    for (xs[i..]) |v| m = @max(m, v);
    return m;
}

inline fn foldColmax(
    gpa: std.mem.Allocator,
    idx: *const index_read.Index,
    pos: []const *const fuzzy.Token,
    m: search_nfa.NameHitEntry,
    multi_cache: *memo.MultiCache,
    colmax: *[8]i32,
) !void {
    if (m.bits == 0) return;
    if ((m.bits & (m.bits - 1)) == 0) {
        const t = @ctz(m.bits);
        colmax[t] = @max(colmax[t], memo.ownSingleScore(m));
        return;
    }
    const sc = try memo.multiScores(gpa, idx, pos, m, multi_cache);
    for (0..pos.len) |t| colmax[t] = @max(colmax[t], sc[t]);
}

inline fn bucketOf(v: i32, base: i32) usize {
    if (v <= base) return 0;
    return @min(@as(usize, @intCast(v - base)), BUCKETS - 1);
}

const LazyMemo = struct {
    gpa: std.mem.Allocator,
    idx: *const index_read.Index,
    de: []const u32,
    en: []const u32,
    dp: []const u32,
    pos: []const *const fuzzy.Token,
    matched: []const search_nfa.NameHitEntry,
    name_lookup: []const i32,
    multi_cache: *memo.MultiCache,
    bits: []u8,
    best: []i16,
    npos: usize,
    gen: []u32,
    cur: u32,
    chain: *std.ArrayList(u32),

    fn ensure(l: *const LazyMemo, p: u32) !void {
        if (l.gen[p] == l.cur) return;
        l.chain.clearRetainingCapacity();
        var k = p;
        while (l.gen[k] != l.cur) : (k = l.dp[k]) {
            std.debug.assert(k != 0 and l.dp[k] < k);
            try l.chain.append(l.gpa, k);
        }
        var i = l.chain.items.len;
        while (i > 0) {
            i -= 1;
            const kk = l.chain.items[i];
            try memo.stepDirMemo(l.gpa, l.idx, l.de, l.en, l.pos, l.matched, l.name_lookup, l.multi_cache, l.bits, l.best, l.npos, kk, l.dp[kk]);
            l.gen[kk] = l.cur;
        }
    }
};

pub fn emitByBound(
    gpa: std.mem.Allocator,
    live: *const live_mod.Live,
    pos: []const *const fuzzy.Token,
    lo: usize,
    hi: usize,
    matched: []const search_nfa.NameHitEntry,
    name_lookup: []const i32,
    multi_cache: *memo.MultiCache,
    scratch: *memo.Scratch,
    ctx: *const memo.EmitCtx,
    pruner: *Pruner,
) !Outcome {
    const idx = &live.base;
    const npos = pos.len;
    const de = idx.dirEntry();
    const dirs = memo.lowerBoundEntry(de, hi) - memo.lowerBoundEntry(de, lo);
    const budget = @max(dirs / BUDGET_DIV, BUDGET_MIN);

    var multi: usize = 0;
    for (matched) |m| {
        if (m.bits != 0 and (m.bits & (m.bits - 1)) != 0) multi += 1;
    }
    if (multi > budget / MULTI_NAMES_DIV) return .skipped;

    const en = idx.entName();
    var colmax: [8]i32 = @splat(NO_SCORE);
    const max_dprior = maxI8(ctx.dprior);
    if (multi <= MULTI_DIRECT_MAX) {
        for (matched) |m| try foldColmax(gpa, idx, pos, m, multi_cache, &colmax);
    } else {
        var multi_dirs: usize = 0;
        for (1..idx.d) |k| {
            const mi = name_lookup[en[de[k]]];
            if (mi < 0) continue;
            const m = matched[@intCast(mi)];
            if (m.bits != 0 and (m.bits & (m.bits - 1)) != 0) {
                multi_dirs += 1;
                if (multi_dirs > budget / MULTI_DIRS_DIV) return .skipped;
            }
            try foldColmax(gpa, idx, pos, m, multi_cache, &colmax);
        }
    }

    const state_count = @as(usize, 1) << @intCast(npos);
    const miss = &pruner.miss;
    for (1..state_count) |b| {
        var s: i32 = max_dprior;
        for (0..npos) |t| {
            if (((b >> @intCast(t)) & 1) == 0) s += @divTrunc(colmax[t] * 3, 4);
        }
        miss[b] = s;
    }

    var max_bound: i32 = std.math.minInt(i32);
    var live_names: usize = 0;
    for (matched) |m| {
        if (m.bits == 0) continue;
        max_bound = @max(max_bound, nameBound(m, miss));
        live_names += 1;
    }
    if (live_names == 0) return .done;

    const base = max_bound - @as(i32, BUCKETS - 1);
    const ne_off = idx.nameEntsOff();
    var counts: [BUCKETS]u32 = @splat(0);
    var cum: [BUCKETS]u64 = @splat(0);
    for (matched) |m| {
        if (m.bits == 0) continue;
        const b = bucketOf(nameBound(m, miss), base);
        counts[b] += 1;
        cum[b] += ne_off[m.id + 1] - ne_off[m.id];
    }
    for (1..BUCKETS) |b| cum[b] += cum[b - 1];
    var acc: u32 = 0;
    var bi = BUCKETS;
    while (bi > 0) {
        bi -= 1;
        const c = counts[bi];
        counts[bi] = acc;
        acc += c;
    }
    try scratch.order.resize(gpa, live_names);
    const order = scratch.order.items;
    for (matched, 0..) |m, mi| {
        if (m.bits == 0) continue;
        const b = bucketOf(nameBound(m, miss), base);
        order[counts[b]] = @intCast(mi);
        counts[b] += 1;
    }
    try scratch.done.resize(gpa, matched.len);
    const done = scratch.done.items;
    @memset(done, 0);
    pruner.done = done;

    const cur = try scratch.nextGen(gpa, idx.d);
    scratch.gen[0] = cur;
    scratch.bits[0] = 0;
    @memset(scratch.best[0..npos], NO_SCORE);
    const lazy: LazyMemo = .{
        .gpa = gpa,
        .idx = idx,
        .de = de,
        .en = en,
        .dp = idx.dirParent(),
        .pos = pos,
        .matched = matched,
        .name_lookup = name_lookup,
        .multi_cache = multi_cache,
        .bits = scratch.bits,
        .best = scratch.best,
        .npos = npos,
        .gen = scratch.gen,
        .cur = cur,
        .chain = &scratch.chain,
    };

    const ne = idx.nameEnts();
    const par = idx.parent();
    const top = ctx.top;
    var spent: usize = 0;
    var cur_b: usize = BUCKETS;
    for (order) |mi| {
        const m = matched[mi];
        const bnd = nameBound(m, miss);
        const b = bucketOf(bnd, base);
        if (b != cur_b) {
            cur_b = b;
            if (top.full and base + @as(i32, @intCast(b)) < top.floor_score) return .done;
            if (top.full and spent >= PROJECT_MIN) {
                const fb = bucketOf(top.floor_score, base);
                const rem = cum[b] - (if (fb > 0) cum[fb - 1] else 0);
                if (spent + rem > budget) return .partial;
            }
        }
        done[mi] = 1;
        if (top.full and bnd < top.floor_score) continue;
        const ents = ne[ne_off[m.id]..ne_off[m.id + 1]];
        spent += ents.len;
        for (ents) |e| {
            if (e < lo or e >= hi) continue;
            const p = par[e];
            try lazy.ensure(p);
            try ctx.entryAt(e, m, p);
        }
        if (spent > budget) return .partial;
    }
    return .done;
}
