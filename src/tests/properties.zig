const std = @import("std");
const engine_mod = @import("../index/engine.zig");
const app_mod = @import("../app/app.zig");
const app_sel = @import("../app/sel.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;

const folder_count: u8 = 6;
const folder_rel = [folder_count][]const u8{ "", "/a", "/b", "/c", "/a/x", "/a/x/y" };
const folder_parent = [folder_count]u8{ 0, 0, 0, 0, 1, 4 };
const tabs_max: u8 = 8;
const history_max: u8 = 64;
const ping_count: u8 = 24;

const ModelTab = struct {
    hist: [history_max]u8 = undefined,
    len: u8 = 0,
    pos: u8 = 0,

    fn current(t: *const ModelTab) u8 {
        std.debug.assert(t.len > 0);
        std.debug.assert(t.pos < t.len);
        return t.hist[t.pos];
    }

    fn push(t: *ModelTab, folder: u8) void {
        if (t.current() == folder) return;
        t.len = t.pos + 1;
        if (t.len >= history_max) {
            std.mem.copyForwards(u8, t.hist[0 .. t.len - 1], t.hist[1..t.len]);
            t.len -= 1;
        }
        t.hist[t.len] = folder;
        t.len += 1;
        t.pos = t.len - 1;
        std.debug.assert(t.len <= history_max);
    }
};

const TabModel = struct {
    tabs: [tabs_max]ModelTab = undefined,
    count: u8 = 1,
    active: u8 = 0,
    exists: [folder_count]bool = @splat(true),

    fn init() TabModel {
        var m: TabModel = .{};
        m.tabs[0] = .{};
        m.tabs[0].hist[0] = 0;
        m.tabs[0].len = 1;
        return m;
    }

    fn tab(m: *TabModel) *ModelTab {
        std.debug.assert(m.active < m.count);
        return &m.tabs[m.active];
    }

    fn nearestExisting(m: *const TabModel, folder: u8) u8 {
        var f = folder;
        var hops: u8 = 0;
        while (!m.exists[f]) : (hops += 1) {
            std.debug.assert(hops < folder_count);
            f = folder_parent[f];
        }
        std.debug.assert(m.exists[0]);
        return f;
    }

    fn settle(m: *TabModel) void {
        const cur = m.tab().current();
        if (!m.exists[cur]) m.tab().push(m.nearestExisting(cur));
    }

    fn remove(m: *TabModel, folder: u8) void {
        std.debug.assert(folder != 0);
        for (0..folder_count) |i| {
            var f: u8 = @intCast(i);
            var hops: u8 = 0;
            while (f != 0 and f != folder) : (hops += 1) {
                std.debug.assert(hops < folder_count);
                f = folder_parent[f];
            }
            if (f == folder) m.exists[i] = false;
        }
    }
};

const TabOp = union(enum) {
    navigate: u8,
    navigate_slash: u8,
    renavigate,
    ping: u8,
    navigate_history: u8,
    back,
    forward,
    parent,
    new_tab,
    close_tab: u8,
    switch_tab: u8,
    remove: u8,
    restore: u8,
    reload,
};

const TabEnv = struct {
    tmp: support.TempDir,
    engine: engine_mod.Engine,

    fn make(gpa: std.mem.Allocator, out: *TabEnv) !void {
        out.tmp = try support.TempDir.create("/tmp/zigder-ptab");
        errdefer out.tmp.cleanup();
        try support.sh(
            "cd '{s}' && mkdir -p a/x/y b c && printf 1 > a/f && printf 2 > b/f && printf 3 > a/x/f",
            .{out.tmp.path()},
        );
        out.engine = try support.initFixtureEngine(gpa, out.tmp.path(), ".p.zidx");
    }

    fn drop(e: *TabEnv) void {
        e.engine.deinit();
        e.tmp.cleanup();
    }
};

const TabHistory = struct {
    pub const name = "tab history and tab set";
    pub const steps: usize = 220;
    pub const seeds = [_]u64{ 1, 2, 3, 5, 8, 13, 21, 34, 55, 89 };
    pub const Op = TabOp;

    pub fn gen(r: std.Random) Op {
        const roll = prop.pick(r, 100);
        const folder = prop.pick(r, folder_count);
        const any = prop.pick(r, 64);
        if (roll < 30) return .{ .navigate = folder };
        if (roll < 33) return .{ .navigate_slash = folder };
        if (roll < 35) return .renavigate;
        if (roll < 41) return .{ .ping = 1 + prop.pick(r, folder_count - 1) };
        if (roll < 46) return .{ .navigate_history = any };
        if (roll < 56) return .back;
        if (roll < 62) return .forward;
        if (roll < 67) return .parent;
        if (roll < 72) return .new_tab;
        if (roll < 77) return .{ .close_tab = any };
        if (roll < 83) return .{ .switch_tab = any };
        if (roll < 89) return .{ .remove = 1 + prop.pick(r, folder_count - 1) };
        if (roll < 95) return .{ .restore = 1 + prop.pick(r, folder_count - 1) };
        return .reload;
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var env: TabEnv = undefined;
        try TabEnv.make(gpa, &env);
        defer env.drop();
        var state = try app_mod.AppState.init(gpa, &env.engine, env.tmp.path(), env.tmp.path());
        defer state.deinit();
        var model = TabModel.init();
        for (ops, 0..) |op, step| {
            try apply(&state, &model, env.tmp.path(), op);
            try checkTabs(&state, &model, env.tmp.path(), step);
        }
    }
};

fn folderPath(buf: []u8, root: []const u8, folder: u8) []const u8 {
    return prop.pathOf(buf, root, folder_rel[folder]);
}

fn apply(s: *app_mod.AppState, m: *TabModel, root: []const u8, op: TabOp) !void {
    var buf: [1024]u8 = undefined;
    switch (op) {
        .navigate => |f| {
            s.navigateTo(folderPath(&buf, root, f), true) catch {};
            if (m.exists[f]) m.tab().push(f);
        },
        .navigate_slash => |f| {
            const p = std.fmt.bufPrint(&buf, "{s}{s}/", .{ root, folder_rel[f] }) catch unreachable;
            s.navigateTo(p, true) catch {};
            if (m.exists[f]) m.tab().push(f);
        },
        .renavigate => s.navigateTo(s.currentPath(), true) catch {},
        .ping => |f| {
            for (0..ping_count) |i| {
                const target: u8 = if (i % 2 == 0) f else 0;
                s.navigateTo(folderPath(&buf, root, target), true) catch {};
                if (m.exists[target]) m.tab().push(target);
            }
        },
        .navigate_history => |j| {
            const t = s.tab();
            const target_index = j % t.history.items.len;
            s.navigateTo(t.history.items[target_index], true) catch {};
            const target = m.tab().hist[j % m.tab().len];
            if (m.exists[target]) m.tab().push(target);
        },
        .back => applyStep(s, m, -1),
        .forward => applyStep(s, m, 1),
        .parent => applyParent(s, m),
        .new_tab => {
            if (m.count >= tabs_max) return;
            s.newTab();
            m.tabs[m.count] = .{};
            m.tabs[m.count].hist[0] = m.tab().current();
            m.tabs[m.count].len = 1;
            m.active = m.count;
            m.count += 1;
            m.settle();
        },
        .close_tab => |i| applyClose(s, m, i),
        .switch_tab => |i| {
            const idx = i % m.count;
            s.switchTab(idx);
            if (idx == m.active) return;
            m.active = idx;
            m.settle();
        },
        .remove => |f| {
            try support.sh("rm -rf '{s}'", .{folderPath(&buf, root, f)});
            m.remove(f);
        },
        .restore => |f| {
            if (!m.exists[folder_parent[f]]) return;
            try support.sh("mkdir -p '{s}'", .{folderPath(&buf, root, f)});
            m.exists[f] = true;
        },
        .reload => {
            app_sel.reload(s) catch {};
            m.settle();
        },
    }
}

fn applyStep(s: *app_mod.AppState, m: *TabModel, delta: i8) void {
    const t = m.tab();
    if (delta < 0) s.goBack() else s.goForward();
    if (delta < 0 and t.pos == 0) return;
    if (delta > 0 and t.pos + 1 >= t.len) return;
    const next: u8 = if (delta < 0) t.pos - 1 else t.pos + 1;
    if (m.exists[t.hist[next]]) t.pos = next;
}

fn applyParent(s: *app_mod.AppState, m: *TabModel) void {
    const cur = m.tab().current();
    if (cur == 0) return;
    s.goParent();
    const up = folder_parent[cur];
    if (m.exists[up]) m.tab().push(up);
}

fn applyClose(s: *app_mod.AppState, m: *TabModel, i: u8) void {
    const idx = i % m.count;
    s.closeTab(idx);
    if (m.count <= 1) return;
    std.mem.copyForwards(ModelTab, m.tabs[idx .. m.count - 1], m.tabs[idx + 1 .. m.count]);
    m.count -= 1;
    if (idx < m.active) {
        m.active -= 1;
    } else if (m.active >= m.count) {
        m.active = m.count - 1;
    }
    m.settle();
}

fn checkTabs(s: *app_mod.AppState, m: *TabModel, root: []const u8, step: usize) !void {
    try ensure(s.tabs.items.len >= 1, "step {d}: no tabs", .{step});
    try ensure(s.active_tab < s.tabs.items.len, "step {d}: active_tab {d} >= {d}", .{ step, s.active_tab, s.tabs.items.len });
    try ensure(s.tabs.items.len == m.count, "step {d}: tab count expected {d}, found {d}", .{ step, m.count, s.tabs.items.len });
    try ensure(s.active_tab == m.active, "step {d}: active tab expected {d}, found {d}", .{ step, m.active, s.active_tab });
    try ensure(std.mem.eql(u8, s.listing.path, s.currentPath()), "step {d}: listing path {s} != tab path {s}", .{ step, s.listing.path, s.currentPath() });
    var buf: [1024]u8 = undefined;
    for (s.tabs.items, 0..) |*t, ti| {
        const mt = &m.tabs[ti];
        const n = t.history.items.len;
        try ensure(n >= 1 and n <= history_max, "step {d}: tab {d} history length {d}", .{ step, ti, n });
        try ensure(t.hist_pos < n, "step {d}: tab {d} hist_pos {d} >= {d}", .{ step, ti, t.hist_pos, n });
        try ensure(std.mem.eql(u8, t.history.items[t.hist_pos], t.path), "step {d}: tab {d} history[pos] {s} != path {s}", .{ step, ti, t.history.items[t.hist_pos], t.path });
        try ensure(n == mt.len, "step {d}: tab {d} history length expected {d}, found {d}", .{ step, ti, mt.len, n });
        try ensure(t.hist_pos == mt.pos, "step {d}: tab {d} hist_pos expected {d}, found {d}", .{ step, ti, mt.pos, t.hist_pos });
        for (t.history.items, 0..) |h, hi| {
            const want = folderPath(&buf, root, mt.hist[hi]);
            try ensure(std.mem.eql(u8, h, want), "step {d}: tab {d} history[{d}] expected {s}, found {s}", .{ step, ti, hi, want, h });
        }
    }
}

test "property: tab history and tab set match the model (C1, C2, C3, C4)" {
    try prop.check(TabHistory, std.testing.allocator);
}
