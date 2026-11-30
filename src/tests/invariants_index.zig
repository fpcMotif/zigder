const std = @import("std");
const walk = @import("../index/walk.zig");
const fmt = @import("../index/fmt.zig");
const index_read = @import("../index/read.zig");
const index_build = @import("../index/build.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const assert = std.debug.assert;
const Index = index_read.Index;

const node_count_max: usize = 72;
const name_len_max: usize = 80;
const name_chars = "aAbBcz.-_ 19";
const tree_seeds = [_]u64{ 3, 7, 11, 19, 23, 31, 42, 57, 64, 77, 88, 97, 101, 113, 127, 131, 149, 151, 163, 173 };

const Node = struct {
    parent: u32,
    name: [name_len_max]u8 = undefined,
    name_len: u8 = 0,
    kind: u8,
    listed: bool,
    size: u64,
    alloc: u64,
    mtime: u32,

    fn nameOf(n: *const Node) []const u8 {
        return n.name[0..n.name_len];
    }
};

const TreeModel = struct {
    nodes: [node_count_max]Node = undefined,
    count: u32 = 0,

    fn pathOf(t: *const TreeModel, i: u32, buf: []u8) []const u8 {
        var chain: [node_count_max]u32 = undefined;
        var depth: usize = 0;
        var cur = i;
        while (cur != 0) : (depth += 1) {
            assert(depth < node_count_max);
            chain[depth] = cur;
            cur = t.nodes[cur].parent;
        }
        if (depth == 0) return "/";
        var len: usize = 0;
        while (depth > 0) {
            depth -= 1;
            const nm = t.nodes[chain[depth]].nameOf();
            buf[len] = '/';
            @memcpy(buf[len + 1 ..][0..nm.len], nm);
            len += 1 + nm.len;
        }
        return buf[0..len];
    }

    fn hasChildNamed(t: *const TreeModel, parent: u32, name: []const u8) bool {
        for (t.nodes[1..t.count]) |*n| {
            if (n.parent == parent and std.mem.eql(u8, n.nameOf(), name)) return true;
        }
        return false;
    }
};

const size_choices = [_]u64{ 0, 1, 4095, 4096, 8192, 123_456, 0x7fff_ffff, 0x8000_0000, 0x1_0000_0003, 1 << 44 };

fn randomName(r: std.Random, out: []u8) []const u8 {
    const long = r.uintLessThan(u8, 10) == 0;
    const len: usize = if (long) 60 + r.uintLessThan(usize, 20) else 1 + r.uintLessThan(usize, 8);
    for (out[0..len]) |*b| b.* = name_chars[r.uintLessThan(usize, name_chars.len)];
    return out[0..len];
}

fn generateTree(seed: u64, t: *TreeModel) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    t.nodes[0] = .{ .parent = 0, .kind = walk.KIND_DIR, .listed = true, .size = 0, .alloc = 0, .mtime = 0 };
    t.count = 1;
    const target = 8 + r.uintLessThan(u32, node_count_max - 8);
    var attempts: u32 = 0;
    while (t.count < target and attempts < 4 * node_count_max) : (attempts += 1) {
        const parent = r.uintLessThan(u32, t.count);
        const p = &t.nodes[parent];
        if (p.kind != walk.KIND_DIR or !p.listed) continue;
        var nbuf: [name_len_max]u8 = undefined;
        const nm = randomName(r, &nbuf);
        if (t.hasChildNamed(parent, nm)) continue;
        const dir = r.uintLessThan(u8, 10) < 4;
        var n: Node = .{
            .parent = parent,
            .kind = if (dir) walk.KIND_DIR else walk.KIND_FILE,
            .listed = dir and r.uintLessThan(u8, 10) < 9,
            .size = size_choices[r.uintLessThan(usize, size_choices.len)],
            .alloc = size_choices[r.uintLessThan(usize, size_choices.len)],
            .mtime = r.int(u32),
        };
        @memcpy(n.name[0..nm.len], nm);
        n.name_len = @intCast(nm.len);
        t.nodes[t.count] = n;
        t.count += 1;
    }
    assert(t.count >= 1);
}

fn buildListings(gpa: std.mem.Allocator, t: *const TreeModel, out: *std.ArrayList(walk.Listing)) !void {
    for (0..t.count) |di| {
        const d = &t.nodes[di];
        if (d.kind != walk.KIND_DIR or !d.listed) continue;
        var l: walk.Listing = .{ .id = @intCast(di) };
        errdefer l.deinit(gpa);
        for (t.nodes[1..t.count], 1..) |*c, ci| {
            if (c.parent != di) continue;
            const off: u32 = @intCast(l.names.items.len);
            try l.names.appendSlice(gpa, c.nameOf());
            const child: u32 = if (c.kind == walk.KIND_DIR and c.listed) @intCast(ci) else walk.NONE;
            try l.ents.append(gpa, .{ .name_off = off, .name_len = c.name_len, .kind = c.kind, .size = c.size, .alloc = c.alloc, .mtime = c.mtime, .child = child });
        }
        try out.append(gpa, l);
    }
}

fn freeListings(gpa: std.mem.Allocator, ls: *std.ArrayList(walk.Listing)) void {
    for (ls.items) |*l| l.deinit(gpa);
    ls.deinit(gpa);
}

fn buildIndex(gpa: std.mem.Allocator, t: *const TreeModel, idx_path: []const u8) !Index {
    var ls: std.ArrayList(walk.Listing) = .empty;
    defer freeListings(gpa, &ls);
    try buildListings(gpa, t, &ls);
    try index_build.buildFromListings(ls.items, 1, 1_700_000_000, "/home", idx_path);
    return Index.load(idx_path);
}

fn checkDirTable(idx: *const Index) !void {
    const de = idx.dirEntry();
    const dp = idx.dirParent();
    try ensure(de[0] == 0, "dirEntry[0] = {d}", .{de[0]});
    for (0..idx.d) |k| {
        if (k > 0) try ensure(de[k - 1] < de[k], "dirEntry not increasing at {d}", .{k});
        try ensure(idx.dirOf(de[k]) == @as(u32, @intCast(k)), "dirOf(dirEntry[{d}]) wrong", .{k});
        if (k > 0) try ensure(dp[k] < k, "dirParent[{d}] = {d} not below", .{ k, dp[k] });
        try ensure(dp[k] == idx.parent()[de[k]] or k == 0, "dirParent[{d}] disagrees with parent", .{k});
        const ch = idx.children(@intCast(k));
        try ensure(ch.start >= 1 and ch.end <= idx.n, "children of {d} out of range", .{k});
        try ensure(idx.dirStart()[k] <= idx.dirEnd()[k] and idx.dirEnd()[k] <= idx.n, "dirEnd of {d}", .{k});
        for (ch.start..ch.end) |c| {
            try ensure(idx.parent()[c] == k, "child {d} of dir {d} has parent {d}", .{ c, k, idx.parent()[c] });
            if (c > ch.start) try ensure(std.mem.order(u8, idx.name(c - 1), idx.name(c)) == .lt, "children of {d} not sorted", .{k});
        }
    }
}

fn isDescendant(idx: *const Index, i: usize, k: usize) bool {
    var d: usize = idx.parent()[i];
    var hops: usize = 0;
    while (hops <= idx.d) : (hops += 1) {
        if (d == k) return true;
        if (d == 0) return false;
        d = idx.dirParent()[d];
    }
    return false;
}

fn checkSubtrees(idx: *const Index) !void {
    for (0..idx.d) |k| {
        var bytes: u64 = 0;
        var alloc: u64 = 0;
        for (1..idx.n) |i| {
            const inside = i >= idx.dirStart()[k] and i < idx.dirEnd()[k];
            try ensure(inside == isDescendant(idx, i, k), "entry {d} vs subtree of dir {d}", .{ i, k });
            if (!inside) continue;
            bytes += idx.sizeOf(i);
            alloc += idx.allocOf(i);
        }
        try ensure(idx.dirBytes()[k] == bytes, "dirBytes[{d}] = {d}, sum {d}", .{ k, idx.dirBytes()[k], bytes });
        try ensure(idx.dirAlloc()[k] == alloc, "dirAlloc[{d}]", .{k});
    }
    for (1..idx.n) |i| try ensure(idx.dirEntry()[idx.parent()[i]] < i, "parent entry of {d} not below it", .{i});
}

fn checkEntries(t: *const TreeModel, idx: *const Index) !void {
    try ensure(idx.n == t.count, "index has {d} entries, model {d}", .{ idx.n, t.count });
    var mbuf: [4096]u8 = undefined;
    var ibuf: [4096]u8 = undefined;
    for (1..t.count) |ni| {
        const node = &t.nodes[ni];
        const path = t.pathOf(@intCast(ni), &mbuf);
        const e = idx.lookup(path) orelse return ensure(false, "lookup({s}) failed", .{path});
        try ensure(std.mem.eql(u8, idx.name(e), node.nameOf()), "name of {s}", .{path});
        try ensure((idx.kind()[e] & 3) == node.kind, "kind of {s}", .{path});
        try ensure(idx.sizeOf(e) == node.size, "size of {s}: {d} vs {d}", .{ path, idx.sizeOf(e), node.size });
        try ensure(idx.allocOf(e) == node.alloc, "alloc of {s}", .{path});
        try ensure(idx.mtime()[e] == node.mtime, "mtime of {s}", .{path});
        const back = idx.pathBuf(e, &ibuf) orelse return ensure(false, "pathBuf({d}) failed", .{e});
        try ensure(std.mem.eql(u8, back, path), "pathBuf({d}) = {s}, want {s}", .{ e, back, path });
        try ensure((idx.dirOf(e) != null) == (node.kind == walk.KIND_DIR and node.listed), "dirOf({s})", .{path});
    }
}

fn checkNames(idx: *const Index) !void {
    const off = idx.nameEntsOff();
    const ne = idx.nameEnts();
    const seen = try std.testing.allocator.alloc(bool, idx.n);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);
    var seen_count: usize = 0;
    for (0..idx.u) |id| {
        const want = fmt.nameInfoOf(idx.uname(@intCast(id)), idx.namePrior()[id]);
        try ensure(std.meta.eql(want, idx.nameInfo()[id]), "nameInfo[{d}] stale", .{id});
        for (ne[off[id]..off[id + 1]], 0..) |e, j| {
            try ensure(idx.entName()[e] == id, "nameEnts group {d} holds entry {d}", .{ id, e });
            try ensure(!seen[e], "entry {d} listed twice", .{e});
            seen[e] = true;
            seen_count += 1;
            if (j == 0) continue;
            const prev = ne[off[id] + j - 1];
            const pp = idx.dirPrior()[idx.parent()[prev]];
            const pc = idx.dirPrior()[idx.parent()[e]];
            try ensure(pp > pc or (pp == pc and prev < e), "nameEnts group {d} out of order", .{id});
        }
    }
    try ensure(seen_count == idx.n, "nameEnts covers {d} of {d}", .{ seen_count, idx.n });
    try checkUniqueNames(idx);
}

fn checkUniqueNames(idx: *const Index) !void {
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    defer ids.deinit(std.testing.allocator);
    for (0..idx.u) |id| {
        const gop = try ids.getOrPut(std.testing.allocator, idx.uname(@intCast(id)));
        try ensure(!gop.found_existing, "name {s} has two ids", .{idx.uname(@intCast(id))});
    }
    for (0..idx.n) |e| try ensure(idx.entName()[e] < idx.u, "entName[{d}] out of range", .{e});
}

fn ranksBefore(info: []const fmt.NameInfo, a: u32, b: u32) bool {
    if (info[a].key != info[b].key) return info[a].key > info[b].key;
    return a < b;
}

fn checkTrigrams(idx: *const Index) !void {
    const info = idx.nameInfo();
    var posts: usize = 0;
    for (0..fmt.TRIGRAM_BUCKETS) |t| {
        const list = idx.trigramSlice(@intCast(t));
        posts += list.len;
        for (list, 0..) |id, j| {
            if (j > 0) try ensure(ranksBefore(info, list[j - 1], id), "trigram {d} postings out of order", .{t});
            try ensure(hasTrigram(idx.uname(id), @intCast(t)), "trigram {d} lists name {d}", .{ t, id });
        }
    }
    for (0..idx.u) |id| {
        const nm = idx.uname(@intCast(id));
        if (nm.len < 3) continue;
        for (0..nm.len - 2) |i| {
            const t = fmt.trigramId(nm[i], nm[i + 1], nm[i + 2]);
            const list = idx.trigramSlice(t);
            try ensure(std.mem.indexOfScalar(u32, list, @intCast(id)) != null, "name {s} missing from trigram {d}", .{ nm, t });
        }
    }
    try ensure(posts == idx.ntri_posts, "posting count {d} vs header {d}", .{ posts, idx.ntri_posts });
}

fn hasTrigram(nm: []const u8, t: u32) bool {
    if (nm.len < 3) return false;
    for (0..nm.len - 2) |i| {
        if (fmt.trigramId(nm[i], nm[i + 1], nm[i + 2]) == t) return true;
    }
    return false;
}

fn checkHeadsAndKeys(idx: *const Index) !void {
    const info = idx.nameInfo();
    var total: usize = 0;
    for (0..fmt.HEAD_BUCKETS) |h| {
        const list = idx.headSlice(@intCast(h));
        total += list.len;
        for (list, 0..) |id, j| {
            try ensure(fmt.charClass(info[id].head) == h, "head list {d} holds {d}", .{ h, id });
            if (j > 0) try ensure(ranksBefore(info, list[j - 1], id), "head list {d} out of order", .{h});
        }
    }
    try ensure(total == idx.u, "head lists hold {d} of {d}", .{ total, idx.u });
    const by_key = idx.byKey();
    var covered: usize = 0;
    for (0..idx.u) |id| {
        if (info[id].key >= idx.by_key_cover) covered += 1;
    }
    try ensure(by_key.len == covered, "byKey holds {d}, keys at or above cover {d}", .{ by_key.len, covered });
    for (by_key, 0..) |id, j| {
        try ensure(info[id].key >= idx.by_key_cover, "byKey holds key below cover", .{});
        if (j > 0) try ensure(ranksBefore(info, by_key[j - 1], id), "byKey out of order", .{});
    }
}

fn checkZones(idx: *const Index) !void {
    for (idx.zones(), 0..) |z, zi| {
        const s = zi * fmt.ZONE;
        const e = @min(s + fmt.ZONE, idx.n);
        for (s..e) |i| {
            try ensure(idx.sizeOf(i) <= z.max_size, "zone {d} max_size below entry {d}", .{ zi, i });
            try ensure(idx.mtime()[i] >= z.min_mtime and idx.mtime()[i] <= z.max_mtime, "zone {d} mtime", .{zi});
            try ensure((z.kinds & (@as(u32, 1) << @intCast(idx.kind()[i] & 3))) != 0, "zone {d} kinds", .{zi});
        }
    }
}

fn checkSeed(gpa: std.mem.Allocator, dir: []const u8, seed: u64) !void {
    var t: TreeModel = .{};
    generateTree(seed, &t);
    var pbuf: [256]u8 = undefined;
    const idx_path = try std.fmt.bufPrint(&pbuf, "{s}/t{d}.zidx", .{ dir, seed });
    var idx = try buildIndex(gpa, &t, idx_path);
    defer idx.deinit();
    try checkDirTable(&idx);
    try checkSubtrees(&idx);
    try checkEntries(&t, &idx);
    try checkNames(&idx);
    try checkTrigrams(&idx);
    try checkHeadsAndKeys(&idx);
    try checkZones(&idx);
}

test "invariant: a built index keeps its preorder layout, sorted tables, sums, and posting order" {
    const tmp = try support.TempDir.create("/tmp/zigder-iidx");
    defer tmp.cleanup();
    for (tree_seeds) |seed| {
        checkSeed(std.testing.allocator, tmp.path(), seed) catch |err| {
            std.debug.print("\nindex invariant failed for tree seed {d}\n", .{seed});
            prop.verbose = true;
            defer prop.verbose = false;
            checkSeed(std.testing.allocator, tmp.path(), seed) catch {};
            return err;
        };
    }
}

fn chainListings(gpa: std.mem.Allocator, depth: u32, ls: *std.ArrayList(walk.Listing)) !void {
    assert(depth > 0);
    var id: u32 = 0;
    while (id < depth) : (id += 1) {
        var l: walk.Listing = .{ .id = id };
        errdefer l.deinit(gpa);
        try l.names.append(gpa, 'd');
        const child: u32 = if (id + 1 < depth) id + 1 else walk.NONE;
        try l.ents.append(gpa, .{ .name_off = 0, .name_len = 1, .kind = walk.KIND_DIR, .size = 0, .alloc = 0, .mtime = 0, .child = child });
        try ls.append(gpa, l);
    }
    assert(ls.items.len == depth);
}

fn deepPathRoundTrip(gpa: std.mem.Allocator, dir: []const u8, depth: u32) !bool {
    var ls: std.ArrayList(walk.Listing) = .empty;
    defer freeListings(gpa, &ls);
    try chainListings(gpa, depth, &ls);
    var pbuf: [256]u8 = undefined;
    const idx_path = try std.fmt.bufPrint(&pbuf, "{s}/deep{d}.zidx", .{ dir, depth });
    try index_build.buildFromListings(ls.items, 1, 1_700_000_000, "/home", idx_path);
    var idx = try Index.load(idx_path);
    defer idx.deinit();
    var buf: [4096]u8 = undefined;
    const last: u32 = @intCast(idx.n - 1);
    const path = idx.pathBuf(last, &buf) orelse return false;
    return idx.lookup(path) == last and path.len == 2 * (idx.n - 1);
}

test "invariant: pathBuf round-trips through lookup at every depth up to 256" {
    const tmp = try support.TempDir.create("/tmp/zigder-ideep");
    defer tmp.cleanup();
    for ([_]u32{ 1, 2, 63, 64, 128, 255, 256 }) |depth| {
        try std.testing.expect(try deepPathRoundTrip(std.testing.allocator, tmp.path(), depth));
    }
}

pub const finding_deep_path_truncated = false;

test "counterexample: pathBuf drops the top folder of an entry 257 levels deep" {
    if (finding_deep_path_truncated) return error.SkipZigTest;
    const tmp = try support.TempDir.create("/tmp/zigder-ideep");
    defer tmp.cleanup();
    for ([_]u32{ 257, 1000, 2047 }) |depth| {
        try std.testing.expect(try deepPathRoundTrip(std.testing.allocator, tmp.path(), depth));
    }
}

const self_loop: u32 = std.math.maxInt(u32);

fn corruptParent(gpa: std.mem.Allocator, dir: []const u8, value: u32) !bool {
    return corruptSlot(gpa, dir, .parent, value);
}

fn corruptSlot(gpa: std.mem.Allocator, dir: []const u8, sec: fmt.ZSec, value: u32) !bool {
    var t: TreeModel = .{};
    generateTree(5, &t);
    var pbuf: [256]u8 = undefined;
    const idx_path = try std.fmt.bufPrint(&pbuf, "{s}/c.zidx", .{dir});
    var idx = try buildIndex(gpa, &t, idx_path);
    const slot = (if (sec == .dir_parent or sec == .dir_entry) idx.d else idx.n) - 1;
    assert(slot > 0);
    const at = idx.off[@backingInt(sec)] + 4 * slot;
    if (value == self_loop) return corruptWrite(gpa, dir, idx_path, &idx, at, @intCast(slot));
    return corruptWrite(gpa, dir, idx_path, &idx, at, value);
}

fn corruptWrite(gpa: std.mem.Allocator, dir: []const u8, idx_path: []const u8, idx: *Index, at: usize, value: u32) !bool {
    const bytes = try gpa.dupe(u8, idx.map);
    defer gpa.free(bytes);
    idx.deinit();
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
    try prop.putFile(dir, "/c.zidx", bytes);
    var bad = Index.load(idx_path) catch return true;
    bad.deinit();
    return false;
}

test "invariant: Index.load accepts a rewritten file whose parent pointer stays in the folder table" {
    const tmp = try support.TempDir.create("/tmp/zigder-icor");
    defer tmp.cleanup();
    try std.testing.expect(!try corruptParent(std.testing.allocator, tmp.path(), 0));
}

pub const finding_load_trusts_parent = false;

test "counterexample: Index.load accepts a parent pointer past the folder table" {
    if (finding_load_trusts_parent) return error.SkipZigTest;
    const tmp = try support.TempDir.create("/tmp/zigder-icor");
    defer tmp.cleanup();
    try std.testing.expect(try corruptParent(std.testing.allocator, tmp.path(), 0x7fff_fff0));
}

test "invariant: Index.load rejects a folder whose parent is itself or past the folder table" {
    const tmp = try support.TempDir.create("/tmp/zigder-icor");
    defer tmp.cleanup();
    try std.testing.expect(try corruptSlot(std.testing.allocator, tmp.path(), .dir_parent, self_loop));
    try std.testing.expect(try corruptSlot(std.testing.allocator, tmp.path(), .dir_parent, 0x7fff_fff0));
    try std.testing.expect(try corruptSlot(std.testing.allocator, tmp.path(), .dir_entry, 0x7fff_fff0));
    try std.testing.expect(try corruptSlot(std.testing.allocator, tmp.path(), .ent_name, 0x7fff_fff0));
}
