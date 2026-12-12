const std = @import("std");
const app_mod = @import("../app/app.zig");
const commands = @import("../app/commands.zig");
const session = @import("../app/session.zig");
const index_read = @import("../index/read.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const AppState = app_mod.AppState;
const OverlayKind = session.OverlayKind;

const rename_targets = [_][]const u8{ "n0", "n1.txt", "n2" };

pub const OverlayOp = union(enum) {
    open_go,
    open_quick,
    open_new_folder,
    open_delete,
    close,
    modal_commit,
    commit_new_folder,
    confirm_delete,
    select: u8,
    select_all,
    move: i8,
    duplicate,
    begin_rename,
    commit_rename: u8,
    undo,
    redo,
    reload,
    new_tab,
    close_tab,
    go_back,
    user_create: u8,
};

const Fingerprint = struct {
    tabs: usize,
    active: usize,
    cursor: usize,
    selected: u32,
    renaming: bool,
    path_hash: u64,
};

fn fingerprint(s: *AppState) Fingerprint {
    return .{
        .tabs = s.tabs.items.len,
        .active = s.active_tab,
        .cursor = s.tab().cursor,
        .selected = s.tab().selected.count(),
        .renaming = s.rename.isActive(),
        .path_hash = std.hash.Wyhash.hash(0, s.currentPath()),
    };
}

const Targets = struct {
    paths: std.ArrayList([]u8) = .empty,

    fn reset(t: *Targets, gpa: std.mem.Allocator) void {
        for (t.paths.items) |p| gpa.free(p);
        t.paths.clearRetainingCapacity();
    }

    fn deinit(t: *Targets, gpa: std.mem.Allocator) void {
        t.reset(gpa);
        t.paths.deinit(gpa);
    }
};

pub const OverlayModality = struct {
    pub const name = "overlay modality";
    pub const steps: usize = 90;
    pub const seeds = [_]u64{ 101, 202, 303, 404, 505, 606 };
    pub const Op = OverlayOp;

    pub fn gen(r: std.Random) Op {
        const roll = prop.pick(r, 21);
        const arg = prop.pick(r, 16);
        return switch (roll) {
            0 => .open_go,
            1 => .open_quick,
            2 => .open_new_folder,
            3, 4 => .open_delete,
            5 => .close,
            6 => .modal_commit,
            7 => .commit_new_folder,
            8 => .confirm_delete,
            9 => .{ .select = arg },
            10 => .select_all,
            11 => .{ .move = @as(i8, @intCast(arg % 3)) - 1 },
            12 => .duplicate,
            13 => .begin_rename,
            14 => .{ .commit_rename = arg % @as(u8, rename_targets.len) },
            15 => .undo,
            16 => .redo,
            17 => .reload,
            18 => .new_tab,
            19 => if (arg % 2 == 0) .close_tab else .go_back,
            else => .{ .user_create = arg },
        };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var env: prop.AppEnv = undefined;
        try prop.AppEnv.make(gpa, &env);
        defer env.drop();
        try support.sh("cd '{s}' && mkdir sub && printf 1 > a.txt && printf 22 > b.txt && printf 333 > sub/c.txt", .{env.root()});
        var state = try AppState.init(gpa, &env.engine, env.root(), env.root());
        defer state.deinit();
        var targets: Targets = .{};
        defer targets.deinit(gpa);
        var user_files: u16 = 0;
        for (ops, 0..) |op, step| {
            try runStep(gpa, &state, env.root(), &targets, &user_files, op, step);
        }
    }
};

fn runStep(
    gpa: std.mem.Allocator,
    s: *AppState,
    root: []const u8,
    targets: *Targets,
    user_files: *u16,
    op: OverlayOp,
    step: usize,
) !void {
    if (op == .user_create) {
        user_files.* += 1;
        try support.writeAt(.{ .text = "u" }, "{s}/{d}_user_{d}.txt", .{ root, op.user_create, user_files.* });
        if (op.user_create % 2 == 0) return;
        const kind = s.overlay.kind();
        s.engine.recordChange(root);
        s.syncWithEngine();
        try ensure(s.overlay.kind() == kind, "step {d}: a background reload changed the overlay", .{step});
        return;
    }
    const kind_before = s.overlay.kind();
    const print_before = fingerprint(s);
    var tree_before = try prop.snapshot(gpa, root, "");
    defer tree_before.deinit(gpa);

    apply(s, op);
    const kind_after = s.overlay.kind();
    try ensure(
        kind_before == .none or kind_after == .none or kind_before == kind_after,
        "step {d}: overlay went from {t} to {t}",
        .{ step, kind_before, kind_after },
    );
    try ensure((s.overlay.deleteTargets() != null) == (kind_after == .confirm_delete), "step {d}: delete targets outside the dialog", .{step});
    if (kind_before == .none and kind_after != .none) {
        try ensure(!s.rename.isActive(), "step {d}: {t} opened {t} and left the inline rename open", .{ step, op, kind_after });
    }

    var tree_after = try prop.snapshot(gpa, root, "");
    defer tree_after.deinit(gpa);
    if (kind_before != .none and !ownsOp(kind_before, op)) {
        const same = std.meta.eql(print_before, fingerprint(s));
        if (!tree_before.eql(&tree_after)) {
            tree_before.dump("disk before");
            tree_after.dump("disk after");
        }
        try ensure(same, "step {d}: {t} changed app state under {t}", .{ step, op, kind_before });
        try ensure(tree_before.eql(&tree_after), "step {d}: {t} changed the disk under {t}", .{ step, op, kind_before });
    }
    if (op == .open_delete and kind_before == .none and kind_after == .confirm_delete) {
        try recordTargets(gpa, s, targets);
    }
    if (op == .confirm_delete and kind_before == .confirm_delete) {
        try checkDeleted(gpa, &tree_before, &tree_after, root, targets, step);
    }
}

pub const finding_rename_commits_under_overlay = false;

fn ownsOp(kind: OverlayKind, op: OverlayOp) bool {
    return switch (op) {
        .close => true,
        .commit_rename => finding_rename_commits_under_overlay,
        .modal_commit => kind == .go_or_search,
        .commit_new_folder => kind == .new_folder,
        .confirm_delete => kind == .confirm_delete,
        else => false,
    };
}

fn apply(s: *AppState, op: OverlayOp) void {
    switch (op) {
        .open_go => _ = commands.dispatchFromMenu(s, .open_go_to_folder),
        .open_quick => _ = commands.dispatchFromMenu(s, .open_quick_open),
        .open_new_folder => _ = commands.dispatchFromMenu(s, .open_new_folder),
        .open_delete => _ = commands.dispatchFromMenu(s, .open_delete_modal),
        .close => _ = commands.dispatch(s, .close_overlay),
        .modal_commit => _ = commands.dispatch(s, .modal_commit),
        .commit_new_folder => _ = commands.dispatch(s, .commit_new_folder),
        .confirm_delete => _ = commands.dispatch(s, .confirm_delete),
        .select => |row| _ = commands.dispatch(s, .{ .select_row = .{ .row = row % 6 } }),
        .select_all => _ = commands.dispatchFromMenu(s, .select_all),
        .move => |d| _ = commands.dispatch(s, .{ .move_cursor = d }),
        .duplicate => _ = commands.dispatchFromMenu(s, .duplicate),
        .begin_rename => _ = commands.dispatchFromMenu(s, .begin_rename),
        .commit_rename => |t| {
            s.rename.buf.set(rename_targets[t]);
            _ = commands.dispatch(s, .commit_rename);
        },
        .undo => _ = commands.dispatchFromMenu(s, .undo),
        .redo => _ = commands.dispatchFromMenu(s, .redo),
        .reload => _ = commands.dispatchFromMenu(s, .reload),
        .new_tab => _ = commands.dispatchFromMenu(s, .new_tab),
        .close_tab => _ = commands.dispatchFromMenu(s, .close_tab_or_window),
        .go_back => _ = commands.dispatchFromMenu(s, .go_back),
        .user_create => unreachable,
    }
}

fn recordTargets(gpa: std.mem.Allocator, s: *AppState, targets: *Targets) !void {
    targets.reset(gpa);
    const listed = s.overlay.deleteTargets() orelse return error.NoTargets;
    const chosen = try s.selectedPathsAlloc(gpa);
    defer index_read.freePaths(gpa, chosen);
    try ensure(chosen.len == listed.len, "delete dialog holds {d} targets, selection has {d}", .{ listed.len, chosen.len });
    for (listed, chosen) |p, c| {
        try ensure(std.mem.eql(u8, p, c), "delete dialog target {s} is not the selected {s}", .{ p, c });
        const copy = try gpa.dupe(u8, p);
        errdefer gpa.free(copy);
        try targets.paths.append(gpa, copy);
    }
}

fn underTarget(line: []const u8, root: []const u8, targets: *const Targets) bool {
    for (targets.paths.items) |t| {
        if (t.len <= root.len) continue;
        const rel = t[root.len..];
        if (!std.mem.startsWith(u8, line, rel)) continue;
        const rest = line[rel.len..];
        if (rest.len == 0 or rest[0] == '|' or rest[0] == '/') return true;
    }
    return false;
}

fn checkDeleted(
    gpa: std.mem.Allocator,
    before: *const prop.Tree,
    after: *const prop.Tree,
    root: []const u8,
    targets: *const Targets,
    step: usize,
) !void {
    var want: prop.Tree = .{};
    defer want.deinit(gpa);
    for (before.lines.items) |line| {
        if (underTarget(line, root, targets)) continue;
        try want.add(gpa, "{s}", .{line});
    }
    want.sort();
    if (!want.eql(after)) {
        want.dump("expected after delete");
        after.dump("found after delete");
    }
    try ensure(want.eql(after), "step {d}: Delete removed other items than the dialog targets", .{step});
}

test "property: an open overlay is modal and Delete removes its own targets (A1, A5, A7)" {
    try prop.check(OverlayModality, std.testing.allocator);
}

test "counterexample: an inline rename started before Quick Open commits under the overlay" {
    if (finding_rename_commits_under_overlay) return error.SkipZigTest;
    try prop.replay(OverlayModality, std.testing.allocator, &.{ .begin_rename, .open_quick, .{ .commit_rename = 1 } });
}
