const std = @import("std");
const walk = @import("../index/walk.zig");
const index_read = @import("../index/read.zig");
const index_build = @import("../index/build.zig");
const live_mod = @import("../index/live.zig");
const query_mod = @import("../search/query.zig");
const search_mod = @import("../search/search.zig");
const baseline = @import("../search/baseline.zig");
const engine_mod = @import("../index/engine.zig");
const app_mod = @import("../app/app.zig");
const commands = @import("../app/commands.zig");
const search_tests = @import("search.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;

const syllables = [_][]const u8{ "a", "b", "ab", "main", "src", "te", "x", "e", "zig", "Ma" };
const exts = [_][]const u8{ "", ".zig", ".txt", ".md", ".app" };
const fragments = [_][]const u8{ "a", "ab", "b", "ma", "main", "src", "te", "x", "e", "zi", "zig", "aba", "Ma", "srcm" };
const filters = [_][]const u8{ "", "ext:zig", "ext:txt", "kind:dir", "kind:file", "in:/d1", "in:/d0/d2", "type:app" };
const listings_max: usize = 24;

pub const SearchOp = union(enum) {
    add: struct { parent: u8, first: u8, second: u8, ext: u8, is_dir: bool, size: u8 },
    kill: u8,
    query: struct { first: u8, second: u8, words: u8, filter: u8, prefix: u8, negate: bool, limit: u8 },
};

const Tree = struct {
    listings: [listings_max]walk.Listing = undefined,
    count: usize = 0,
    dir_names: [listings_max][32]u8 = undefined,

    fn deinit(t: *Tree, gpa: std.mem.Allocator) void {
        for (t.listings[0..t.count]) |*l| l.deinit(gpa);
    }

    fn hasName(l: *const walk.Listing, name: []const u8) bool {
        for (l.ents.items) |r| {
            if (std.mem.eql(u8, l.entName(r), name)) return true;
        }
        return false;
    }

    fn add(t: *Tree, gpa: std.mem.Allocator, op: @FieldType(SearchOp, "add")) !void {
        var nb: [64]u8 = undefined;
        const dir_idx = op.parent % t.count;
        const l = &t.listings[dir_idx];
        const child: u32 = if (op.is_dir and t.count < listings_max) @intCast(t.count) else walk.NONE;
        const name = if (child != walk.NONE)
            std.fmt.bufPrint(&nb, "d{d}", .{child}) catch unreachable
        else
            std.fmt.bufPrint(&nb, "{s}{s}{s}", .{ syllables[op.first % syllables.len], syllables[op.second % syllables.len], exts[op.ext % exts.len] }) catch unreachable;
        if (hasName(l, name)) return;
        const off: u32 = @intCast(l.names.items.len);
        try l.names.appendSlice(gpa, name);
        try l.ents.append(gpa, .{
            .name_off = off,
            .name_len = @intCast(name.len),
            .kind = if (child != walk.NONE) walk.KIND_DIR else walk.KIND_FILE,
            .size = 10 * @as(u64, op.size),
            .alloc = 4096,
            .mtime = 1_700_000_000,
            .child = child,
        });
        if (child != walk.NONE) {
            t.listings[t.count] = .{ .id = child };
            t.count += 1;
        }
    }
};

fn queryText(buf: []u8, q: @FieldType(SearchOp, "query")) []const u8 {
    const prefixes = [_][]const u8{ "", "^", "'", "!" };
    const first = fragments[q.first % fragments.len];
    const second = fragments[q.second % fragments.len];
    const pre = prefixes[q.prefix % prefixes.len];
    const filter = filters[q.filter % filters.len];
    const neg = if (q.negate) " !x" else "";
    return switch (q.words % 3) {
        0 => std.fmt.bufPrint(buf, "{s} {s}{s}{s}", .{ filter, pre, first, neg }),
        1 => std.fmt.bufPrint(buf, "{s}{s} {s} {s}", .{ pre, first, second, filter }),
        else => std.fmt.bufPrint(buf, "{s}{s}$ {s}", .{ first, second, filter }),
    } catch unreachable;
}

fn compare(gpa: std.mem.Allocator, live: *const live_mod.Live, searcher: *search_mod.Searcher, text: []const u8, limit: usize, step: usize) !void {
    var q = query_mod.Query.parse(gpa, text, "/nohome") catch return;
    defer q.deinit(gpa);
    q.limit = limit;
    var res: search_mod.SearchResults = .{};
    defer res.deinit(gpa);
    try searcher.search(gpa, live, &q, &res);
    var oracle = try search_tests.bruteForceSearch(gpa, live, &q, query_mod.nowSecs());
    defer oracle.deinit(gpa);
    try ensure(oracle.items.len == res.hits.items.len, "step {d}: query \"{s}\" limit {d}: oracle {d} hits, searcher {d}", .{ step, text, limit, oracle.items.len, res.hits.items.len });
    for (oracle.items, res.hits.items, 0..) |want, got, i| {
        const same = baseline.unpackIdx(want) == got.idx and baseline.unpackScore(want) == got.score;
        try ensure(same, "step {d}: query \"{s}\" hit {d}: oracle idx {d} score {d}, searcher idx {d} score {d}", .{ step, text, i, baseline.unpackIdx(want), baseline.unpackScore(want), got.idx, got.score });
    }
}

pub const SearchOracle = struct {
    pub const name = "searcher matches the brute-force oracle";
    pub const steps: usize = 90;
    pub const seeds = [_]u64{ 31, 41, 59, 26, 53, 58, 97, 93, 23, 84 };
    pub const Op = SearchOp;

    pub fn gen(r: std.Random) Op {
        const roll = prop.pick(r, 10);
        if (roll < 6) return .{ .add = .{
            .parent = prop.pick(r, 32),
            .first = prop.pick(r, 32),
            .second = prop.pick(r, 32),
            .ext = prop.pick(r, 8),
            .is_dir = prop.pick(r, 4) == 0,
            .size = prop.pick(r, 200),
        } };
        if (roll < 7) return .{ .kill = prop.pick(r, 255) };
        return .{ .query = .{
            .first = prop.pick(r, 32),
            .second = prop.pick(r, 32),
            .words = prop.pick(r, 3),
            .filter = prop.pick(r, 16),
            .prefix = prop.pick(r, 8),
            .negate = prop.pick(r, 4) == 0,
            .limit = 1 + prop.pick(r, 30),
        } };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var tree: Tree = .{};
        defer tree.deinit(gpa);
        tree.listings[0] = .{ .id = 0 };
        tree.count = 1;
        for (ops) |op| switch (op) {
            .add => |a| try tree.add(gpa, a),
            else => {},
        };
        const tmp = try support.TempDir.create("/tmp/zigder-psearch");
        defer tmp.cleanup();
        var pb: [256]u8 = undefined;
        const idx_path = prop.pathOf(&pb, tmp.path(), "/s.zidx");
        try index_build.buildFromListings(tree.listings[0..tree.count], 7, 1_700_000_000, "/nohome", idx_path);
        var live = try live_mod.Live.init(gpa, try index_read.Index.load(idx_path));
        defer live.deinit();
        var searcher = search_mod.Searcher.init(gpa);
        defer searcher.deinit();
        var qb: [128]u8 = undefined;
        for (ops, 0..) |op, step| switch (op) {
            .add => {},
            .kill => |k| {
                if (live.base.n > 1) live.killSubtree(1 + @as(u32, k) % @as(u32, @intCast(live.base.n - 1)));
            },
            .query => |q| try compare(gpa, &live, &searcher, queryText(&qb, q), q.limit, step),
        };
    }
};

test "property: the searcher matches the brute-force oracle on random indexes and queries" {
    try prop.check(SearchOracle, std.testing.allocator);
}

const search_texts = [_][]const u8{ "a", "txt", "f", "sub", "zz" };

pub const SessionOp = union(enum) {
    type_text: u8,
    move: i8,
    add_file: bool,
    remove_file: u8,
    navigate: bool,
    clear,
    begin_rename,
};

const SessionEnv = struct {
    tmp: support.TempDir,
    idx_tmp: support.TempDir,
    engine: engine_mod.Engine,
    files: u16 = 0,

    fn make(gpa: std.mem.Allocator, out: *SessionEnv) !void {
        out.tmp = try support.TempDir.create("/tmp/zigder-psess");
        errdefer out.tmp.cleanup();
        try support.sh("cd '{s}' && mkdir sub && printf 1 > a.txt && printf 2 > b.txt && printf 3 > sub/fa.txt", .{out.tmp.path()});
        out.idx_tmp = try support.TempDir.create("/tmp/zigder-psidx");
        errdefer out.idx_tmp.cleanup();
        var pb: [256]u8 = undefined;
        const idx_path = prop.pathOf(&pb, out.idx_tmp.path(), "/s.zidx");
        try support.buildRootedIndex(gpa, out.tmp.path(), idx_path, 1);
        out.engine = try engine_mod.Engine.initHeadlessWithIndex(gpa, idx_path);
        out.files = 0;
    }

    fn drop(e: *SessionEnv) void {
        e.engine.deinit();
        e.idx_tmp.cleanup();
        e.tmp.cleanup();
    }
};

fn applySession(s: *app_mod.AppState, env: *SessionEnv, op: SessionOp) !void {
    var pb: [512]u8 = undefined;
    const root = env.tmp.path();
    switch (op) {
        .type_text => |t| {
            s.search.buf.set(search_texts[t % search_texts.len]);
            s.updateInlineSearch();
        },
        .move => |d| _ = commands.dispatch(s, .{ .move_cursor = d }),
        .add_file => |in_sub| {
            env.files += 1;
            const dir = if (in_sub) prop.pathOf(&pb, root, "/sub") else root;
            try support.writeAt(.{ .text = "n" }, "{s}/f{d}.txt", .{ dir, env.files });
            s.engine.recordChange(dir);
            s.syncWithEngine();
        },
        .remove_file => |k| {
            if (env.files == 0) return;
            const n = 1 + @as(u16, k) % env.files;
            try support.removeTree("{s}/f{d}.txt", .{ root, n });
            try support.removeTree("{s}/sub/f{d}.txt", .{ root, n });
            s.engine.recordChange(root);
            s.engine.recordChange(prop.pathOf(&pb, root, "/sub"));
            s.syncWithEngine();
        },
        .navigate => |in_sub| _ = commands.dispatch(s, .{ .navigate_to = if (in_sub) prop.pathOf(&pb, root, "/sub") else root }),
        .clear => _ = commands.dispatch(s, .clear_inline_search),
        .begin_rename => _ = commands.dispatch(s, .{ .action = .begin_rename }),
    }
}

fn checkSession(gpa: std.mem.Allocator, s: *app_mod.AppState, op: SessionOp, kept: ?[]const u8, renaming: bool, step: usize) !void {
    if (op == .navigate) {
        try ensure(!s.search.active(), "step {d}: navigation left search mode on", .{step});
        try ensure(s.search.results.hits.items.len == 0, "step {d}: navigation left search results", .{step});
    }
    if (!s.search.active()) return;
    const hits = s.search.results.hits.items;
    if (hits.len > 0) try ensure(s.search.cursor < hits.len, "step {d}: search cursor {d} >= {d}", .{ step, s.search.cursor, hits.len });
    if (op == .begin_rename) try ensure(s.rename.isActive() == renaming, "step {d}: inline rename started in search mode", .{step});
    const paths = try s.selectedPathsAlloc(gpa);
    defer index_read.freePaths(gpa, paths);
    if (s.search.selectedPath()) |p| {
        try ensure(paths.len == 1 and std.mem.eql(u8, paths[0], p), "step {d}: action target is not the highlighted hit {s}", .{ step, p });
    } else {
        try ensure(paths.len == 0, "step {d}: action targets without a highlighted hit", .{step});
    }
    const want = kept orelse return;
    if (op != .add_file and op != .remove_file) return;
    for (hits) |h| {
        if (!std.mem.eql(u8, s.search.results.pathOf(h), want)) continue;
        const now = s.search.selectedPath() orelse "";
        try ensure(std.mem.eql(u8, now, want), "step {d}: refresh moved the highlight from {s} to {s}", .{ step, want, now });
    }
}

pub const SearchSessionProperty = struct {
    pub const name = "inline search session";
    pub const steps: usize = 60;
    pub const seeds = [_]u64{ 61, 62, 63, 64, 65, 66 };
    pub const Op = SessionOp;

    pub fn gen(r: std.Random) Op {
        return switch (prop.pick(r, 12)) {
            0, 1, 2 => .{ .type_text = prop.pick(r, 8) },
            3, 4 => .{ .move = if (r.boolean()) 1 else -1 },
            5, 6 => .{ .add_file = r.boolean() },
            7 => .{ .remove_file = prop.pick(r, 32) },
            8 => .{ .navigate = r.boolean() },
            9 => .clear,
            else => .begin_rename,
        };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var env: SessionEnv = undefined;
        try SessionEnv.make(gpa, &env);
        defer env.drop();
        var state = try app_mod.AppState.init(gpa, &env.engine, env.tmp.path(), env.tmp.path());
        defer state.deinit();
        var keep: [512]u8 = undefined;
        for (ops, 0..) |op, step| {
            var kept: ?[]const u8 = null;
            if (state.search.active()) {
                if (state.search.selectedPath()) |p| {
                    @memcpy(keep[0..p.len], p);
                    kept = keep[0..p.len];
                }
            }
            const renaming = state.rename.isActive();
            try applySession(&state, &env, op);
            try checkSession(gpa, &state, op, kept, renaming, step);
        }
    }
};

test "property: inline search targets the highlighted hit and keeps it across refreshes (A4, C5, G1)" {
    try prop.check(SearchSessionProperty, std.testing.allocator);
}
