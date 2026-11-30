const std = @import("std");
const app_mod = @import("../app/app.zig");
const app_sel = @import("../app/sel.zig");
const commands = @import("../app/commands.zig");
const fs_entry = @import("../fs/entry.zig");
const volumes = @import("../fs/volumes.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const AppState = app_mod.AppState;

const name_count: u8 = 12;
const names = [name_count][]const u8{ "a.txt", "b10.md", "b9.md", "c", ".hidden", "Zed.txt", "dir", "m.zig", "r0", "r1.txt", "R2", "s 3" };
const dir_slot: u8 = 6;
const sort_cols = [_]fs_entry.SortCol{ .name, .modified, .size, .kind, .tags };

const Slot = struct {
    present: bool = false,
    is_dir: bool = false,
    generation: u16 = 0,
    tags: u8 = 0,
};

const DiskModel = struct {
    slots: [name_count]Slot = @splat(.{}),
    next_generation: u16 = 1,
    show_hidden: bool = false,
    filter: ?u3 = null,

    fn visibleMask(m: *const DiskModel) u16 {
        var mask: u16 = 0;
        for (m.slots, 0..) |sl, i| {
            if (!sl.present) continue;
            if (!m.show_hidden and names[i][0] == '.') continue;
            if (m.filter) |bit| {
                if ((sl.tags & (@as(u8, 1) << bit)) == 0) continue;
            }
            mask |= @as(u16, 1) << @intCast(i);
        }
        return mask;
    }
};

pub fn contentOf(buf: []u8, generation: u16) []const u8 {
    std.debug.assert(generation > 0);
    const pad: usize = generation % 9;
    const head = std.fmt.bufPrint(buf, "t{d}", .{generation}) catch unreachable;
    @memset(buf[head.len..][0..pad], 'x');
    return buf[0 .. head.len + pad];
}

const ListingOp = union(enum) {
    create: u8,
    remove: u8,
    tag: struct { slot: u8, bit: u3 },
    reload,
    toggle_hidden,
    sort: u8,
    filter: u8,
    select: struct { row: u8, mode: u8 },
    move: i8,
    begin_rename,
    commit_rename: u8,
    cancel_rename,
};

const Before = struct {
    rows: u16,
    selected: u16,
    cursor_row: usize,
    cursor_name: ?u8,
    rename_from: ?u8,
};

pub const ListingSelection = struct {
    pub const name = "listing, cursor, selection, and rename";
    pub const steps: usize = 100;
    pub const seeds = [_]u64{ 11, 22, 33, 44, 55, 66, 77, 88 };
    pub const Op = ListingOp;

    pub fn gen(r: std.Random) Op {
        const roll = prop.pick(r, 100);
        const slot = prop.pick(r, name_count);
        if (roll < 14) return .{ .create = slot };
        if (roll < 22) return .{ .remove = slot };
        if (roll < 28) return .{ .tag = .{ .slot = slot, .bit = @intCast(1 + prop.pick(r, 3)) } };
        if (roll < 40) return .reload;
        if (roll < 43) return .toggle_hidden;
        if (roll < 50) return .{ .sort = prop.pick(r, sort_cols.len) };
        if (roll < 55) return .{ .filter = prop.pick(r, 4) };
        if (roll < 71) return .{ .select = .{ .row = prop.pick(r, 16), .mode = prop.pick(r, 3) } };
        if (roll < 76) return .{ .move = @as(i8, @intCast(prop.pick(r, 5))) - 2 };
        if (roll < 86) return .begin_rename;
        if (roll < 96) return .{ .commit_rename = slot };
        return .cancel_rename;
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var env: prop.AppEnv = undefined;
        try prop.AppEnv.make(gpa, &env);
        defer env.drop();
        var model: DiskModel = .{};
        for ([_]u8{ 0, 1, 2, 3 }) |i| try createSlot(&model, env.root(), i);
        var state = try AppState.init(gpa, &env.engine, env.root(), env.root());
        defer state.deinit();
        for (ops, 0..) |op, step| {
            const before = capture(&state);
            try apply(&state, &model, env.root(), op);
            try checkAlways(gpa, &state, &model, env.root(), step);
            try checkStep(&state, &model, op, before, step);
        }
    }
};

fn nameIndex(nm: []const u8) ?u8 {
    for (names, 0..) |n, i| {
        if (std.mem.eql(u8, n, nm)) return @intCast(i);
    }
    return null;
}

fn bitOf(s: *const AppState, eid: u32) u16 {
    const idx = nameIndex(s.listing.nameOf(s.listing.entries.items[eid])) orelse return 0;
    return @as(u16, 1) << @intCast(idx);
}

fn rowsMask(s: *const AppState) u16 {
    var mask: u16 = 0;
    for (s.visibleRows()) |eid| mask |= bitOf(s, eid);
    return mask;
}

fn selectedMask(s: *AppState) u16 {
    var mask: u16 = 0;
    var it = s.tab().selected.keyIterator();
    while (it.next()) |eid| {
        if (eid.* < s.listing.entries.items.len) mask |= bitOf(s, eid.*);
    }
    return mask;
}

fn cursorName(s: *const AppState) ?u8 {
    const row = s.entryAtRow(s.tabConst().cursor) orelse return null;
    return nameIndex(s.listing.nameOf(row.entry));
}

fn capture(s: *AppState) Before {
    return .{
        .rows = rowsMask(s),
        .selected = selectedMask(s),
        .cursor_row = s.tab().cursor,
        .cursor_name = cursorName(s),
        .rename_from = if (s.rename.isActive()) nameIndex(s.rename.from.items) else null,
    };
}

fn createSlot(m: *DiskModel, root: []const u8, i: u8) !void {
    if (m.slots[i].present) return;
    var buf: [512]u8 = undefined;
    const p = prop.pathOf(&buf, root, "");
    if (i == dir_slot) {
        try support.sh("mkdir '{s}/{s}'", .{ p, names[i] });
        m.slots[i] = .{ .present = true, .is_dir = true };
        return;
    }
    var cbuf: [32]u8 = undefined;
    const generation = m.next_generation;
    m.next_generation += 1;
    try support.sh("printf '%s' '{s}' > '{s}/{s}'", .{ contentOf(&cbuf, generation), p, names[i] });
    m.slots[i] = .{ .present = true, .generation = generation };
}

fn apply(s: *AppState, m: *DiskModel, root: []const u8, op: ListingOp) !void {
    var buf: [512]u8 = undefined;
    switch (op) {
        .create => |i| try createSlot(m, root, i),
        .remove => |i| {
            if (!m.slots[i].present) return;
            try support.sh("rm -rf '{s}/{s}'", .{ root, names[i] });
            m.slots[i] = .{};
        },
        .tag => |t| {
            if (!m.slots[t.slot].present) return;
            const next = m.slots[t.slot].tags ^ (@as(u8, 1) << t.bit);
            const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, names[t.slot] }) catch unreachable;
            if (!volumes.writeTagMask(p, next)) return error.TagWriteFailed;
            m.slots[t.slot].tags = next;
        },
        .reload => app_sel.reload(s) catch {},
        .toggle_hidden => {
            _ = commands.dispatch(s, .{ .action = .toggle_hidden });
            m.show_hidden = !m.show_hidden;
        },
        .sort => |c| s.toggleSort(sort_cols[c]),
        .filter => |f| {
            const bit: ?u3 = if (f == 0) null else @intCast(f);
            s.setTagFilter(bit);
            m.filter = if (m.filter == bit) null else bit;
        },
        .select => |sel| {
            const rows = s.visibleRows();
            if (rows.len == 0) return;
            s.selectRow(sel.row % rows.len, sel.mode == 1, sel.mode == 2);
        },
        .move => |d| _ = commands.dispatch(s, .{ .move_cursor = d }),
        .begin_rename => _ = commands.dispatch(s, .{ .action = .begin_rename }),
        .commit_rename => |t| applyCommit(s, m, t),
        .cancel_rename => _ = commands.dispatch(s, .cancel_rename),
    }
}

fn applyCommit(s: *AppState, m: *DiskModel, target: u8) void {
    const from: ?u8 = if (s.rename.isActive()) nameIndex(s.rename.from.items) else null;
    s.rename.buf.set(names[target]);
    _ = commands.dispatch(s, .commit_rename);
    const f = from orelse return;
    if (f == target) return;
    if (!m.slots[f].present or m.slots[target].present) return;
    m.slots[target] = m.slots[f];
    m.slots[f] = .{};
}

fn checkAlways(gpa: std.mem.Allocator, s: *AppState, m: *const DiskModel, root: []const u8, step: usize) !void {
    const rows = s.visibleRows();
    var it = s.tab().selected.keyIterator();
    while (it.next()) |eid| {
        try ensure(eid.* < s.listing.entries.items.len, "step {d}: selected id {d} >= {d} entries", .{ step, eid.*, s.listing.entries.items.len });
    }
    const cursor = s.tab().cursor;
    if (rows.len == 0) {
        try ensure(cursor == 0, "step {d}: cursor {d} with no rows", .{ step, cursor });
    } else {
        try ensure(cursor < rows.len, "step {d}: cursor {d} >= {d} rows", .{ step, cursor, rows.len });
    }
    if (s.rename.row) |r| {
        try ensure(r < rows.len, "step {d}: rename row {d} >= {d} rows", .{ step, r, rows.len });
        const shown = s.listing.nameOf(s.listing.entries.items[rows[r]]);
        try ensure(std.mem.eql(u8, shown, s.rename.from.items), "step {d}: rename row shows {s}, editing {s}", .{ step, shown, s.rename.from.items });
    }
    try ensure(s.active_tag_filter == m.filter, "step {d}: tag filter mismatch", .{step});
    try checkDisk(gpa, m, root, step);
}

fn checkDisk(gpa: std.mem.Allocator, m: *const DiskModel, root: []const u8, step: usize) !void {
    var found = try prop.snapshot(gpa, root, "");
    defer found.deinit(gpa);
    var want: prop.Tree = .{};
    defer want.deinit(gpa);
    var cbuf: [32]u8 = undefined;
    for (m.slots, 0..) |sl, i| {
        if (!sl.present) continue;
        if (sl.is_dir) {
            try want.add(gpa, "/{s}/|d", .{names[i]});
        } else {
            try want.add(gpa, "/{s}|{s}", .{ names[i], contentOf(&cbuf, sl.generation) });
        }
    }
    want.sort();
    if (!want.eql(&found)) {
        want.dump("expected disk");
        found.dump("found disk");
    }
    try ensure(want.eql(&found), "step {d}: disk differs from the model", .{step});
}

fn checkStep(s: *AppState, m: *const DiskModel, op: ListingOp, b: Before, step: usize) !void {
    switch (op) {
        .reload, .toggle_hidden => try checkReload(s, m, b, step),
        .sort => try checkSort(s, b, step),
        .filter => try checkFilter(s, step),
        .select => |sel| try checkSelect(s, b, sel.row, sel.mode, step),
        .move => |d| try checkMove(s, b, d, step),
        .begin_rename => {
            if (b.rows == 0) return;
            try ensure(s.rename.isActive(), "step {d}: rename did not start", .{step});
            try ensure(nameIndex(s.rename.from.items) == b.cursor_name, "step {d}: rename started on another name", .{step});
        },
        .commit_rename, .cancel_rename => try ensure(!s.rename.isActive(), "step {d}: rename still active", .{step}),
        .create, .remove, .tag => {},
    }
}

fn checkReload(s: *AppState, m: *const DiskModel, b: Before, step: usize) !void {
    const rows = rowsMask(s);
    try ensure(rows == m.visibleMask(), "step {d}: visible names {b} expected {b}", .{ step, rows, m.visibleMask() });
    try ensure(selectedMask(s) == b.selected & rows, "step {d}: selection {b} expected {b}", .{ step, selectedMask(s), b.selected & rows });
    const n = s.visibleRows().len;
    if (b.cursor_name) |cn| {
        if ((rows >> @intCast(cn)) & 1 == 1) {
            try ensure(cursorName(s) == cn, "step {d}: cursor left {s}", .{ step, names[cn] });
        } else if (n > 0) {
            try ensure(s.tab().cursor == @min(b.cursor_row, n - 1), "step {d}: cursor not clamped", .{step});
        }
    }
    if (b.rename_from) |f| {
        const listed = (rows >> @intCast(f)) & 1 == 1;
        try ensure(s.rename.isActive() == listed, "step {d}: rename of {s} active={} listed={}", .{ step, names[f], s.rename.isActive(), listed });
    }
}

fn checkSort(s: *AppState, b: Before, step: usize) !void {
    try ensure(rowsMask(s) == b.rows, "step {d}: sort changed the rows", .{step});
    try ensure(selectedMask(s) == b.selected, "step {d}: sort changed the selection", .{step});
    try ensure(cursorName(s) == b.cursor_name, "step {d}: sort moved the cursor to another file", .{step});
    if (b.rename_from) |f| {
        try ensure(s.rename.isActive(), "step {d}: sort cancelled the rename of {s}", .{ step, names[f] });
    }
}

fn checkFilter(s: *AppState, step: usize) !void {
    const rows = s.visibleRows();
    try ensure(s.tab().cursor == 0, "step {d}: filter left cursor at {d}", .{ step, s.tab().cursor });
    const want: u16 = if (rows.len > 0) bitOf(s, rows[0]) else 0;
    try ensure(selectedMask(s) == want, "step {d}: filter selection {b} expected {b}", .{ step, selectedMask(s), want });
    try ensure(!s.rename.isActive(), "step {d}: filter kept the rename", .{step});
}

fn checkSelect(s: *AppState, b: Before, raw_row: u8, mode: u8, step: usize) !void {
    const rows = s.visibleRows();
    if (rows.len == 0) return;
    const row = raw_row % rows.len;
    var want: u16 = bitOf(s, rows[row]);
    if (mode == 1) want = b.selected ^ want;
    if (mode == 2) {
        want = 0;
        for (@min(b.cursor_row, row)..@max(b.cursor_row, row) + 1) |r| want |= bitOf(s, rows[r]);
    }
    try ensure(s.tab().cursor == row, "step {d}: cursor {d} expected {d}", .{ step, s.tab().cursor, row });
    try ensure(selectedMask(s) == want, "step {d}: selection {b} expected {b}", .{ step, selectedMask(s), want });
}

fn checkMove(s: *AppState, b: Before, delta: i8, step: usize) !void {
    const rows = s.visibleRows();
    if (rows.len == 0) return;
    const want_i = std.math.clamp(@as(isize, @intCast(b.cursor_row)) + delta, 0, @as(isize, @intCast(rows.len - 1)));
    const want: usize = @intCast(want_i);
    try ensure(s.tab().cursor == want, "step {d}: move cursor {d} expected {d}", .{ step, s.tab().cursor, want });
    try ensure(selectedMask(s) == bitOf(s, rows[want]), "step {d}: move selection", .{step});
}

test "property: listing, cursor, selection, and rename follow their files (A1, A2, A3)" {
    try prop.check(ListingSelection, std.testing.allocator);
}
