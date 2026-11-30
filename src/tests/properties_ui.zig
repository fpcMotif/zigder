const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const app_mod = @import("../app/app.zig");
const view_mod = @import("../ui/view.zig");
const index_read = @import("../index/read.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const AppState = app_mod.AppState;

const top_level: u8 = 255;
const content_y_min: f32 = 60;
const content_y_max: f32 = 715;

const Node = struct { name: []const u8, parent: u8, dir: bool };

const nodes = [_]Node{
    .{ .name = "alpha", .parent = top_level, .dir = true },
    .{ .name = "delta", .parent = 0, .dir = true },
    .{ .name = "zeta", .parent = 1, .dir = true },
    .{ .name = "theta.txt", .parent = 2, .dir = false },
    .{ .name = "eta.txt", .parent = 1, .dir = false },
    .{ .name = "eps.txt", .parent = 0, .dir = false },
    .{ .name = "iota", .parent = 0, .dir = true },
    .{ .name = "beta.txt", .parent = top_level, .dir = false },
    .{ .name = "gamma.txt", .parent = top_level, .dir = false },
    .{ .name = "kappa", .parent = top_level, .dir = true },
    .{ .name = "lambda.txt", .parent = 9, .dir = false },
};
const node_count: u8 = nodes.len;

const ViewChoice = enum(u8) { icon, list, column };
const view_keys = [_]u8{ '1', '2', '3' };

pub const PointerOp = union(enum) {
    click: u8,
    double_click: u8,
    view: u8,
    parent,
};

fn relPath(buf: []u8, node: u8) []const u8 {
    var chain: [8]u8 = undefined;
    var depth: usize = 0;
    var cur = node;
    while (cur != top_level) : (depth += 1) {
        std.debug.assert(depth < chain.len);
        chain[depth] = cur;
        cur = nodes[cur].parent;
    }
    var len: usize = 0;
    while (depth > 0) {
        depth -= 1;
        const nm = nodes[chain[depth]].name;
        buf[len] = '/';
        @memcpy(buf[len + 1 ..][0..nm.len], nm);
        len += 1 + nm.len;
    }
    return buf[0..len];
}

fn isAncestorOrSelf(folder: u8, of: u8) bool {
    var cur = of;
    var hops: u8 = 0;
    while (true) : (hops += 1) {
        std.debug.assert(hops <= node_count);
        if (cur == folder) return true;
        if (cur == top_level) return false;
        cur = nodes[cur].parent;
    }
}

const PointerModel = struct {
    current: u8 = top_level,
    view: ViewChoice = .list,

    fn visible(m: *const PointerModel, node: u8) bool {
        const parent = nodes[node].parent;
        if (m.view != .column) return parent == m.current;
        return isAncestorOrSelf(parent, m.current);
    }

    fn visibleAt(m: *const PointerModel, raw: u8) ?u8 {
        var shown: [node_count]u8 = undefined;
        var count: u8 = 0;
        for (0..node_count) |i| {
            if (!m.visible(@intCast(i))) continue;
            shown[count] = @intCast(i);
            count += 1;
        }
        if (count == 0) return null;
        return shown[raw % count];
    }
};

fn findLabel(t: *ui.Tester, text: []const u8) ?ui.Rect {
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| {
            if (!std.mem.eql(u8, tx.str, text)) continue;
            if (n.rect.y < content_y_min or n.rect.y > content_y_max) continue;
            return n.rect;
        },
        .icon, .image, .texture, .hole, .canvas, .none => {},
    };
    return null;
}

fn checkTarget(gpa: std.mem.Allocator, s: *AppState, root: []const u8, node: u8, step: usize) !void {
    const paths = try s.selectedPathsAlloc(gpa);
    defer index_read.freePaths(gpa, paths);
    var rb: [256]u8 = undefined;
    var pb: [512]u8 = undefined;
    const want = prop.pathOf(&pb, root, relPath(&rb, node));
    const same = paths.len == 1 and std.mem.eql(u8, paths[0], want);
    if (!same and prop.verbose) {
        for (paths) |p| std.debug.print("    target {s}\n", .{p});
    }
    try ensure(same, "step {d}: action target is not the clicked {s}", .{ step, want });
}

fn checkFolder(s: *AppState, root: []const u8, node: u8, step: usize) !void {
    var rb: [256]u8 = undefined;
    var pb: [512]u8 = undefined;
    const want = if (node == top_level) root else prop.pathOf(&pb, root, relPath(&rb, node));
    try ensure(std.mem.eql(u8, s.currentPath(), want), "step {d}: folder is {s}, expected {s}", .{ step, s.currentPath(), want });
}

fn applyPointer(gpa: std.mem.Allocator, t: *ui.Tester, s: *AppState, root: []const u8, m: *PointerModel, op: PointerOp, step: usize) !void {
    switch (op) {
        .view => |raw| {
            const choice: ViewChoice = @fromBackingInt(@intCast(raw % view_keys.len));
            _ = t.shortcut(.{ .key = view_keys[@backingInt(choice)], .cmd = true });
            t.settle(0.2);
            m.view = choice;
        },
        .parent => {
            if (m.current == top_level) return;
            _ = t.shortcut(.{ .key = ui.Shortcut.up, .cmd = true });
            t.settle(0.2);
            m.current = nodes[m.current].parent;
        },
        .click, .double_click => |raw| {
            const node = m.visibleAt(raw) orelse return;
            const rect = findLabel(t, nodes[node].name) orelse
                return ensure(false, "step {d}: {s} is visible in the model but not drawn", .{ step, nodes[node].name });
            const x = rect.x + rect.w / 2;
            const y = rect.y + rect.h / 2;
            if (op == .click) t.click(x, y) else t.doubleClick(x, y);
            t.settle(0.2);
            try expectPointer(gpa, s, root, m, node, op == .double_click, step);
        },
    }
    try checkFolder(s, root, m.current, step);
}

fn expectPointer(gpa: std.mem.Allocator, s: *AppState, root: []const u8, m: *PointerModel, node: u8, double: bool, step: usize) !void {
    const n = nodes[node];
    if (!n.dir) {
        if (m.view == .column) m.current = n.parent;
        try checkFolder(s, root, m.current, step);
        return checkTarget(gpa, s, root, node, step);
    }
    if (double or m.view == .column) {
        m.current = node;
        return;
    }
    try checkTarget(gpa, s, root, node, step);
}

fn buildTree(root: []const u8) !void {
    for (nodes, 0..) |n, i| {
        var rb: [256]u8 = undefined;
        const rel = relPath(&rb, @intCast(i));
        if (n.dir) try prop.makeDir(root, rel) else try prop.putFile(root, rel, n.name);
    }
}

pub const PointerTargets = struct {
    pub const name = "a clicked item is the action target in every view";
    pub const steps: usize = 30;
    pub const seeds = [_]u64{ 131, 132, 133, 134 };
    pub const Op = PointerOp;

    pub fn gen(r: std.Random) Op {
        return switch (prop.pick(r, 10)) {
            0, 1, 2, 3 => .{ .click = prop.pick(r, node_count) },
            4, 5, 6 => .{ .double_click = prop.pick(r, node_count) },
            7, 8 => .{ .view = prop.pick(r, view_keys.len) },
            else => .parent,
        };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var env: prop.AppEnv = undefined;
        try prop.AppEnv.make(gpa, &env);
        defer env.drop();
        try buildTree(env.root());
        var state = try AppState.init(gpa, &env.engine, env.root(), env.root());
        defer state.deinit();
        state.show_inspector = false;
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&state, view_mod.view), .{ .width = 1220, .height = 780 });
        defer t.deinit();
        t.settle(0.5);
        var model: PointerModel = .{};
        for (ops, 0..) |op, step| try applyPointer(gpa, &t, &state, env.root(), &model, op, step);
    }
};

test "property: a clicked item is the action target in every view, and double-click enters folders (A6, 5f70909)" {
    try prop.check(PointerTargets, std.testing.allocator);
}
