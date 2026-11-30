const std = @import("std");
const app_mod = @import("../app/app.zig");
const commands = @import("../app/commands.zig");
const session = @import("../app/session.zig");
const quicklook = @import("../fs/quicklook.zig");
const index_read = @import("../index/read.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const AppState = app_mod.AppState;
const Command = commands.Command;
const CommandTag = std.meta.Tag(Command);
const ActionId = commands.ActionId;

const Blocking = enum { never, by_overlay, by_overlay_or_text_focus };

fn modelAction(id: ActionId) Blocking {
    return switch (id) {
        .open_selected, .duplicate, .begin_rename, .quick_look, .trash, .open_delete_modal => .by_overlay_or_text_focus,
        .undo, .redo, .copy, .paste, .select_all => .by_overlay_or_text_focus,
        .new_tab, .open_new_folder, .close_tab_or_window, .focus_search => .by_overlay,
        .view_icon, .view_list, .view_column, .view_gallery => .by_overlay,
        .toggle_sidebar, .toggle_inspector, .toggle_hidden, .zoom_in, .zoom_out, .reload => .by_overlay,
        .go_back, .go_forward, .go_parent, .open_go_to_folder, .open_quick_open, .go_home => .by_overlay,
    };
}

fn modelCommand(tag: CommandTag) Blocking {
    return switch (tag) {
        .action => unreachable,
        .close_overlay, .cancel_rename, .commit_rename, .commit_new_folder, .confirm_delete => .never,
        .modal_move_cursor, .modal_search_changed, .modal_commit, .modal_pick_hit => .never,
        .inline_search_changed, .clear_inline_search, .open_active_search_hit, .set_search_scope => .never,
        .move_cursor => .by_overlay_or_text_focus,
        .switch_tab, .set_view_mode, .navigate_to, .navigate_and_select, .set_tag_filter, .toggle_sort => .by_overlay,
        .select_row, .activate_row, .select_search_hit, .open_search_hit, .select_column_row => .by_overlay,
        .select_only_name, .toggle_tag, .turn_preview_page => .by_overlay,
    };
}

fn allows(blocking: Blocking, overlay_open: bool, text_focused: bool) bool {
    return switch (blocking) {
        .never => true,
        .by_overlay => !overlay_open,
        .by_overlay_or_text_focus => !overlay_open and !text_focused,
    };
}

fn samplePayload(comptime T: type, root: []const u8) T {
    if (T == void) return {};
    if (T == []const u8) return root;
    if (T == commands.PathAndName) return .{ .path = root, .name = "a.txt" };
    if (T == commands.SelectRow) return .{ .row = 0 };
    if (T == commands.ColumnRow) return .{ .pane = 0, .row = 0 };
    return switch (@typeInfo(T)) {
        .int => 0,
        .optional => null,
        .@"enum" => @fromBackingInt(@intCast(0)),
        else => @compileError("no sample payload for " ++ @typeName(T)),
    };
}

const GuardState = struct {
    overlay: session.OverlayKind,
    quick: bool = false,
    text_focused: bool,
    renaming: bool = false,
};

const guard_states = blk: {
    var out: [12]GuardState = undefined;
    var n: usize = 0;
    for ([_]session.OverlayKind{ .none, .go_or_search, .new_folder, .confirm_delete }) |kind| {
        for ([_]bool{ false, true }) |focused| {
            out[n] = .{ .overlay = kind, .text_focused = focused };
            n += 1;
        }
    }
    for ([_]bool{ false, true }) |focused| {
        out[n] = .{ .overlay = .go_or_search, .quick = true, .text_focused = focused };
        out[n + 2] = .{ .overlay = .none, .text_focused = focused, .renaming = true };
        n += 1;
    }
    break :blk out;
};

const Fingerprint = struct {
    overlay: session.OverlayKind,
    renaming: bool,
    tabs: usize,
    cursor: usize,
    selected: u32,
    view: app_mod.ViewMode,
    hidden: bool,
    undo_count: usize,
    path_hash: u64,
};

fn fingerprint(s: *AppState) Fingerprint {
    return .{
        .overlay = s.overlay.kind(),
        .renaming = s.rename.isActive(),
        .tabs = s.tabs.items.len,
        .cursor = s.tab().cursor,
        .selected = s.tab().selected.count(),
        .view = s.view_mode,
        .hidden = s.show_hidden,
        .undo_count = s.undo.undo_list.items.len,
        .path_hash = std.hash.Wyhash.hash(0, s.currentPath()),
    };
}

fn enterState(s: *AppState, st: GuardState) !void {
    if (st.renaming) _ = commands.dispatch(s, .{ .action = .begin_rename });
    switch (st.overlay) {
        .none => {},
        .go_or_search => _ = commands.dispatch(s, .{ .action = if (st.quick) .open_quick_open else .open_go_to_folder }),
        .new_folder => _ = commands.dispatch(s, .{ .action = .open_new_folder }),
        .confirm_delete => _ = commands.dispatch(s, .{ .action = .open_delete_modal }),
    }
    s.text_focused = st.text_focused;
    try ensure(s.overlay.kind() == st.overlay, "state {any} is not reachable: overlay {t}", .{ st, s.overlay.kind() });
    try ensure(s.rename.isActive() == st.renaming, "state {any} is not reachable: renaming {}", .{ st, s.rename.isActive() });
}

fn checkCommand(s: *AppState, st: GuardState, cmd: Command, blocking: Blocking) !void {
    const want = allows(blocking, st.overlay != .none, st.text_focused);
    const got = commands.canRun(s, commands.guardOf(cmd));
    try ensure(got == want, "state {any}: canRun({any}) is {}, the guard model says {}", .{ st, cmd, got, want });
    if (want) return;
    const before = fingerprint(s);
    try ensure(!commands.dispatch(s, cmd), "state {any}: blocked {any} dispatched", .{ st, cmd });
    try ensure(std.meta.eql(before, fingerprint(s)), "state {any}: blocked {any} changed the app", .{ st, cmd });
}

fn checkState(gpa: std.mem.Allocator, env: *prop.AppEnv, st: GuardState) !void {
    var state = try AppState.init(gpa, &env.engine, env.root(), env.root());
    defer state.deinit();
    try enterState(&state, st);
    var disk_before = try prop.snapshot(gpa, env.root(), "");
    defer disk_before.deinit(gpa);
    const info = @typeInfo(Command).@"union";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        const tag = @field(CommandTag, field_name);
        if (tag == .action) {
            for (std.enums.values(ActionId)) |id| try checkCommand(&state, st, .{ .action = id }, modelAction(id));
        } else {
            const cmd = @unionInit(Command, field_name, samplePayload(field_type, env.root()));
            try checkCommand(&state, st, cmd, modelCommand(tag));
        }
    }
    var disk_after = try prop.snapshot(gpa, env.root(), "");
    defer disk_after.deinit(gpa);
    try ensure(disk_before.eql(&disk_after), "state {any}: a blocked command changed the disk", .{st});
}

test "property: commands.canRun agrees with the guard model in every overlay and focus state (H11)" {
    const gpa = std.testing.allocator;
    var env: prop.AppEnv = undefined;
    try prop.AppEnv.make(gpa, &env);
    defer env.drop();
    try prop.putFile(env.root(), "/a.txt", "1");
    try prop.putFile(env.root(), "/b.txt", "22");
    try prop.makeDir(env.root(), "/sub");
    for (guard_states) |st| try checkState(gpa, &env, st);
}

const ql_texts = [_][]const u8{ "a", "txt", "sub", "zz" };

pub const QuickLookOp = union(enum) {
    select: struct { row: u8, toggle: bool, range: bool },
    select_all,
    move: i8,
    toggle,
    search: u8,
    pick_hit: u8,
    clear_search,
    navigate: bool,
    back,
    user_create: u8,
    toggle_hidden,
};

const SpyPanel = struct {
    visible: bool = false,

    fn asPanel(p: *SpyPanel) quicklook.Panel {
        return .{ .ctx = p, .is_visible = isVisible, .show = show, .hide = hide, .reload = reload };
    }

    fn isVisible(ctx: ?*anyopaque, _: *const quicklook.QuickLook) bool {
        const p: *SpyPanel = @ptrCast(@alignCast(ctx.?));
        return p.visible;
    }

    fn show(ctx: ?*anyopaque, _: *quicklook.QuickLook) void {
        const p: *SpyPanel = @ptrCast(@alignCast(ctx.?));
        p.visible = true;
    }

    fn hide(ctx: ?*anyopaque, _: *quicklook.QuickLook) void {
        const p: *SpyPanel = @ptrCast(@alignCast(ctx.?));
        p.visible = false;
    }

    fn reload(_: ?*anyopaque, _: *quicklook.QuickLook) void {}
};

fn applyQuickLook(s: *AppState, root: []const u8, created: *u16, op: QuickLookOp) !void {
    var pb: [512]u8 = undefined;
    switch (op) {
        .select => |sel| _ = commands.dispatch(s, .{ .select_row = .{ .row = sel.row % 6, .toggle_cmd = sel.toggle, .range_shift = sel.range } }),
        .select_all => _ = commands.dispatchFromMenu(s, .select_all),
        .move => |d| _ = commands.dispatch(s, .{ .move_cursor = d }),
        .toggle => _ = commands.dispatch(s, .{ .action = .quick_look }),
        .search => |t| {
            s.search.buf.set(ql_texts[t % ql_texts.len]);
            _ = commands.dispatch(s, .inline_search_changed);
        },
        .pick_hit => |h| _ = commands.dispatch(s, .{ .select_search_hit = h % 4 }),
        .clear_search => _ = commands.dispatch(s, .clear_inline_search),
        .navigate => |in_sub| _ = commands.dispatch(s, .{ .navigate_to = if (in_sub) prop.pathOf(&pb, root, "/sub") else root }),
        .back => _ = commands.dispatchFromMenu(s, .go_back),
        .user_create => |n| {
            created.* += 1;
            var rb: [64]u8 = undefined;
            try prop.putFile(root, std.fmt.bufPrint(&rb, "/{d}_new_{d}.txt", .{ n % 4, created.* }) catch unreachable, "n");
            s.engine.recordChange(root);
            s.syncWithEngine();
        },
        .toggle_hidden => _ = commands.dispatchFromMenu(s, .toggle_hidden),
    }
}

fn checkQuickLook(gpa: std.mem.Allocator, s: *AppState, spy: *const SpyPanel, want_visible: bool, step: usize) !void {
    try ensure(spy.visible == want_visible, "step {d}: panel visible {}, expected {}", .{ step, spy.visible, want_visible });
    if (!spy.visible) return;
    const chosen = try s.selectedPathsAlloc(gpa);
    defer index_read.freePaths(gpa, chosen);
    const shown = s.ql.items.items;
    var same = shown.len == chosen.len;
    if (same) {
        for (shown, chosen) |a, b| same = same and std.mem.eql(u8, a, b);
    }
    if (!same and prop.verbose) {
        for (shown) |p| std.debug.print("    shown {s}\n", .{p});
        for (chosen) |p| std.debug.print("    chosen {s}\n", .{p});
    }
    try ensure(same, "step {d}: Quick Look shows {d} items, the selection has {d}", .{ step, shown.len, chosen.len });
}

pub const QuickLookFollows = struct {
    pub const name = "Quick Look targets follow the selection";
    pub const steps: usize = 70;
    pub const seeds = [_]u64{ 71, 72, 73, 74, 75, 76 };
    pub const Op = QuickLookOp;

    pub fn gen(r: std.Random) Op {
        const raw = prop.pick(r, 32);
        return switch (prop.pick(r, 14)) {
            0, 1 => .{ .select = .{ .row = raw, .toggle = r.boolean(), .range = prop.pick(r, 4) == 0 } },
            2 => .select_all,
            3 => .{ .move = if (r.boolean()) 1 else -1 },
            4, 5 => .toggle,
            6 => .{ .search = raw },
            7 => .{ .pick_hit = raw },
            8 => .clear_search,
            9 => .{ .navigate = r.boolean() },
            10 => .back,
            11, 12 => .{ .user_create = raw },
            else => .toggle_hidden,
        };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var env: prop.AppEnv = undefined;
        try prop.AppEnv.make(gpa, &env);
        defer env.drop();
        try prop.putFile(env.root(), "/a.txt", "1");
        try prop.putFile(env.root(), "/b.txt", "22");
        try prop.putFile(env.root(), "/.hid", "h");
        try prop.makeDir(env.root(), "/sub");
        try prop.putFile(env.root(), "/sub/c.txt", "333");
        var state = try AppState.init(gpa, &env.engine, env.root(), env.root());
        defer state.deinit();
        state.setHost(.{ .interactive = true });
        var spy: SpyPanel = .{};
        state.ql.setPanel(spy.asPanel());
        var created: u16 = 0;
        var want_visible = false;
        for (ops, 0..) |op, step| {
            if (op == .toggle) {
                const chosen = try state.selectedPathsAlloc(gpa);
                defer index_read.freePaths(gpa, chosen);
                want_visible = !want_visible and chosen.len > 0;
            }
            try applyQuickLook(&state, env.root(), &created, op);
            try checkQuickLook(gpa, &state, &spy, want_visible, step);
        }
    }
};

test "property: Quick Look targets follow the selection while the panel is visible (H5)" {
    try prop.check(QuickLookFollows, std.testing.allocator);
}

const history_paths = [_][]const u8{ "/a", "/b", "/a/c", "/d/", "/e" };
const history_cap: usize = 64;

pub const HistoryOp = union(enum) {
    push: struct { path: u8, fail: u8 },
    back,
};

const HistoryModel = struct {
    entries: [history_cap + 1]u8 = undefined,
    count: usize = 1,
    pos: usize = 0,

    fn push(m: *HistoryModel, path: u8) void {
        m.count = m.pos + 1;
        if (m.count >= history_cap) {
            std.mem.copyForwards(u8, m.entries[0 .. m.count - 1], m.entries[1..m.count]);
            m.count -= 1;
        }
        m.entries[m.count] = path;
        m.count += 1;
        m.pos = m.count - 1;
    }
};

fn cleanPath(raw: u8) []const u8 {
    return index_read.trimTrailingSlash(history_paths[raw % history_paths.len]);
}

fn checkHistory(tab: *const app_mod.Tab, m: *const HistoryModel, step: usize) !void {
    try ensure(tab.history.items.len == m.count, "step {d}: history has {d} entries, model {d}", .{ step, tab.history.items.len, m.count });
    try ensure(tab.hist_pos == m.pos, "step {d}: hist_pos {d}, model {d}", .{ step, tab.hist_pos, m.pos });
    for (tab.history.items, m.entries[0..m.count], 0..) |got, want, i| {
        try ensure(std.mem.eql(u8, got, cleanPath(want)), "step {d}: history[{d}] is {s}, model {s}", .{ step, i, got, cleanPath(want) });
    }
    try ensure(std.mem.eql(u8, tab.path, cleanPath(m.entries[m.pos])), "step {d}: path is {s}, model {s}", .{ step, tab.path, cleanPath(m.entries[m.pos]) });
}

pub const HistorySurvivesAllocFailure = struct {
    pub const name = "tab history survives allocation failures";
    pub const steps: usize = 200;
    pub const seeds = [_]u64{ 81, 82, 83, 84 };
    pub const Op = HistoryOp;

    pub fn gen(r: std.Random) Op {
        if (prop.pick(r, 10) == 0) return .back;
        const fail = prop.pick(r, 8);
        return .{ .push = .{ .path = prop.pick(r, history_paths.len), .fail = if (fail < 4) fail else 0 } };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var failing = std.testing.FailingAllocator.init(gpa, .{});
        const fa = failing.allocator();
        var tab = try app_mod.Tab.init(fa, history_paths[0]);
        defer tab.deinit(fa);
        var model: HistoryModel = .{};
        model.entries[0] = 0;
        for (ops, 0..) |op, step| {
            switch (op) {
                .push => |p| {
                    if (p.fail > 0) failing.fail_index = failing.alloc_index + p.fail - 1;
                    const pushed = tab.pushHistory(fa, history_paths[p.path]);
                    failing.fail_index = std.math.maxInt(usize);
                    if (pushed) |_| model.push(p.path) else |err| try ensure(err == error.OutOfMemory, "step {d}: push failed with {t}", .{ step, err });
                },
                .back => {
                    if (model.pos == 0) continue;
                    model.pos -= 1;
                    tab.hist_pos -= 1;
                    const next = try fa.dupe(u8, tab.history.items[tab.hist_pos]);
                    fa.free(tab.path);
                    tab.path = next;
                },
            }
            try checkHistory(&tab, &model, step);
        }
    }
};

test "property: tab history survives allocation failures in pushHistory (C6)" {
    try prop.check(HistorySurvivesAllocFailure, std.testing.allocator);
}
