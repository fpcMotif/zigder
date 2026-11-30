const std = @import("std");
const fs_undo = @import("../fs/undo.zig");
const fs_ops = @import("../fs/ops.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

const ensure = prop.ensure;
const Tree = prop.Tree;

const base_names = [_][]const u8{ "f", "g.txt", "h" };
const rename_names = [_][]const u8{ "r1", "r2.txt", "f", "a.txt" };
pub const finding_undo_deletes_edited_copy = false;

const base_count: u8 = base_names.len;
const rename_count: u8 = rename_names.len;
const tree_lines_max: usize = 120;
const tokens_max: usize = 256;

pub const UndoOp = union(enum) {
    create_folder: struct { dir: u8, name: u8 },
    create_file: struct { dir: u8, name: u8 },
    rename: struct { target: u8, name: u8 },
    duplicate: struct { first: u8, second: u8, two: bool },
    paste: struct { target: u8, dir: u8 },
    undo,
    redo,
    user_write: struct { dir: u8, name: u8 },
    user_fill: u8,
};

fn genApp(r: std.Random) UndoOp {
    const a = prop.pick(r, 64);
    const b = prop.pick(r, 64);
    return switch (prop.pick(r, 5)) {
        0 => .{ .create_folder = .{ .dir = a, .name = b % base_count } },
        1 => .{ .create_file = .{ .dir = a, .name = b % base_count } },
        2 => .{ .rename = .{ .target = a, .name = b % rename_count } },
        3 => .{ .duplicate = .{ .first = a, .second = b, .two = r.boolean() } },
        else => .{ .paste = .{ .target = a, .dir = b } },
    };
}

const Sandbox = struct {
    tmp: support.TempDir,
    undo: fs_undo.UndoStack = .{},
    tokens: [tokens_max]u16 = undefined,
    token_count: usize = 0,
    next_token: u16 = 100,

    fn make(out: *Sandbox) !void {
        out.* = .{ .tmp = try support.TempDir.create("/tmp/zigder-pundo") };
        errdefer out.tmp.cleanup();
        try support.sh("cd '{s}' && mkdir -p d/e && printf u1 > a.txt && printf u2 > d/b.txt && printf u3 > d/e/c.txt", .{out.tmp.path()});
        for ([_]u16{ 1, 2, 3 }) |t| out.remember(t);
    }

    fn drop(sb: *Sandbox, gpa: std.mem.Allocator) void {
        sb.undo.deinit(gpa);
        sb.tmp.cleanup();
    }

    fn remember(sb: *Sandbox, token: u16) void {
        std.debug.assert(sb.token_count < tokens_max);
        sb.tokens[sb.token_count] = token;
        sb.token_count += 1;
    }

    fn root(sb: *const Sandbox) []const u8 {
        return sb.tmp.path();
    }
};

fn relOf(line: []const u8) []const u8 {
    const bar = std.mem.lastIndexOfScalar(u8, line, '|') orelse line.len;
    return std.mem.trimEnd(u8, line[0..bar], "/");
}

fn isDirLine(line: []const u8) bool {
    return std.mem.endsWith(u8, line, "/|d");
}

fn pickEntry(tree: *const Tree, raw: u8) ?[]const u8 {
    if (tree.lines.items.len == 0) return null;
    return relOf(tree.lines.items[raw % tree.lines.items.len]);
}

fn pickDir(tree: *const Tree, raw: u8) []const u8 {
    var dirs: usize = 1;
    for (tree.lines.items) |l| dirs += @intFromBool(isDirLine(l));
    var want = raw % dirs;
    if (want == 0) return "";
    for (tree.lines.items) |l| {
        if (!isDirLine(l)) continue;
        want -= 1;
        if (want == 0) return relOf(l);
    }
    unreachable;
}

fn applyApp(gpa: std.mem.Allocator, sb: *Sandbox, tree: *const Tree, op: UndoOp) !bool {
    var a: [1024]u8 = undefined;
    var b: [1024]u8 = undefined;
    const root = sb.root();
    switch (op) {
        .create_folder => |c| return freeOk(gpa, sb.undo.createFolder(gpa, prop.pathOf(&a, root, pickDir(tree, c.dir)), base_names[c.name])),
        .create_file => |c| return freeOk(gpa, sb.undo.createFile(gpa, prop.pathOf(&a, root, pickDir(tree, c.dir)), base_names[c.name])),
        .rename => |c| {
            const target = pickEntry(tree, c.target) orelse return false;
            return freeOk(gpa, sb.undo.renameItem(gpa, prop.pathOf(&a, root, target), rename_names[c.name]));
        },
        .duplicate => |c| {
            if (tree.lines.items.len > tree_lines_max) return false;
            const first = pickEntry(tree, c.first) orelse return false;
            const second = pickEntry(tree, c.second) orelse return false;
            const paths = [_][]const u8{ prop.pathOf(&a, root, first), prop.pathOf(&b, root, second) };
            const count: usize = if (c.two and !std.mem.eql(u8, first, second)) 2 else 1;
            var res = sb.undo.duplicateBatch(gpa, paths[0..count]) catch return false;
            defer res.deinit(gpa);
            return res.succeeded > 0;
        },
        .paste => |c| {
            if (tree.lines.items.len > tree_lines_max) return false;
            const target = pickEntry(tree, c.target) orelse return false;
            const dir = pickDir(tree, c.dir);
            if (std.mem.startsWith(u8, dir, target)) return false;
            const paths = [_][]const u8{prop.pathOf(&a, root, target)};
            var res = sb.undo.pasteBatch(gpa, &paths, prop.pathOf(&b, root, dir)) catch return false;
            defer res.deinit(gpa);
            return res.succeeded > 0;
        },
        .undo, .redo, .user_write, .user_fill => unreachable,
    }
}

fn freeOk(gpa: std.mem.Allocator, made: anyerror![]u8) bool {
    const p = made catch return false;
    gpa.free(p);
    return true;
}

fn applyUser(sb: *Sandbox, tree: *const Tree, op: UndoOp) !void {
    var a: [1024]u8 = undefined;
    switch (op) {
        .user_write => |w| {
            const dir = pickDir(tree, w.dir);
            const rel = std.fmt.bufPrint(&a, "{s}/{s}", .{ dir, base_names[w.name] }) catch unreachable;
            if (support.existsAt("{s}{s}", .{ sb.root(), rel })) return;
            try writeToken(sb, rel);
        },
        .user_fill => |raw| {
            for (0..tree.lines.items.len) |k| {
                const line = tree.lines.items[(raw + k) % tree.lines.items.len];
                if (!std.mem.endsWith(u8, line, "|") or isDirLine(line)) continue;
                try writeToken(sb, relOf(line));
                return;
            }
        },
        else => unreachable,
    }
}

fn insideUndoableCopy(sb: *const Sandbox, rel: []const u8) bool {
    var buf: [1024]u8 = undefined;
    const target = prop.pathOf(&buf, sb.root(), rel);
    for (sb.undo.undo_list.items) |batch| {
        for (batch) |step| {
            const copy = switch (step) {
                .copy => |p| p.to,
                else => continue,
            };
            if (!std.mem.startsWith(u8, target, copy)) continue;
            if (target.len == copy.len or target[copy.len] == '/') return true;
        }
    }
    return false;
}

fn writeToken(sb: *Sandbox, rel: []const u8) !void {
    if (finding_undo_deletes_edited_copy and insideUndoableCopy(sb, rel)) return;
    var t: [16]u8 = undefined;
    const token = sb.next_token;
    sb.next_token += 1;
    try prop.writeFile(sb.root(), rel, std.fmt.bufPrint(&t, "u{d}", .{token}) catch unreachable);
    sb.remember(token);
}

fn checkTokens(sb: *const Sandbox, tree: *const Tree, step: usize) !void {
    var t: [16]u8 = undefined;
    for (sb.tokens[0..sb.token_count]) |token| {
        const content = std.fmt.bufPrint(&t, "u{d}", .{token}) catch unreachable;
        if (!tree.containsContent(content)) tree.dump("tree");
        try ensure(tree.containsContent(content), "step {d}: user content {s} is gone", .{ step, content });
    }
}

pub const UndoKeepsUserData = struct {
    pub const name = "undo and redo never destroy user content";
    pub const steps: usize = 60;
    pub const seeds = [_]u64{ 7, 17, 27, 37, 47, 57, 67, 77, 87, 97 };
    pub const Op = UndoOp;

    pub fn gen(r: std.Random) Op {
        const roll = prop.pick(r, 10);
        if (roll < 4) return genApp(r);
        if (roll < 6) return .undo;
        if (roll < 8) return .redo;
        if (roll < 9) return .{ .user_write = .{ .dir = prop.pick(r, 64), .name = prop.pick(r, base_count) } };
        return .{ .user_fill = prop.pick(r, 64) };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var sb: Sandbox = undefined;
        try Sandbox.make(&sb);
        defer sb.drop(gpa);
        var tree = try prop.snapshot(gpa, sb.root(), "");
        defer tree.deinit(gpa);
        for (ops, 0..) |op, step| {
            switch (op) {
                .undo => replayOnce(gpa, &sb.undo, true),
                .redo => replayOnce(gpa, &sb.undo, false),
                .user_write, .user_fill => try applyUser(&sb, &tree, op),
                else => _ = try applyApp(gpa, &sb, &tree, op),
            }
            const after = try prop.snapshot(gpa, sb.root(), "");
            tree.deinit(gpa);
            tree = after;
            try checkTokens(&sb, &tree, step);
        }
    }
};

fn replayOnce(gpa: std.mem.Allocator, undo: *fs_undo.UndoStack, is_undo: bool) void {
    var res = (if (is_undo) undo.undo(gpa) else undo.redo(gpa)) catch return;
    res.deinit(gpa);
}

pub const UndoRoundTrip = struct {
    pub const name = "undo all then redo all restores each tree";
    pub const steps: usize = 24;
    pub const seeds = [_]u64{ 3, 14, 15, 92, 65, 35, 89, 79 };
    pub const Op = UndoOp;

    pub fn gen(r: std.Random) Op {
        return genApp(r);
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var sb: Sandbox = undefined;
        try Sandbox.make(&sb);
        defer sb.drop(gpa);
        var initial = try prop.snapshot(gpa, sb.root(), "");
        defer initial.deinit(gpa);
        var actions: usize = 0;
        for (ops) |op| {
            var tree = try prop.snapshot(gpa, sb.root(), "");
            defer tree.deinit(gpa);
            if (try applyApp(gpa, &sb, &tree, op)) actions += 1;
        }
        try ensure(sb.undo.undo_list.items.len == actions, "{d} actions made {d} undo batches", .{ actions, sb.undo.undo_list.items.len });
        var done = try prop.snapshot(gpa, sb.root(), "");
        defer done.deinit(gpa);
        try replayAll(gpa, &sb, true, actions, &initial);
        try replayAll(gpa, &sb, false, actions, &done);
    }
};

fn replayAll(gpa: std.mem.Allocator, sb: *Sandbox, is_undo: bool, count: usize, want: *const Tree) !void {
    for (0..count) |i| {
        var res = try (if (is_undo) sb.undo.undo(gpa) else sb.undo.redo(gpa));
        defer res.deinit(gpa);
        try ensure(res.status == .ok, "{s} {d} of {d}: status {t}, error {?}", .{ if (is_undo) "undo" else "redo", i + 1, count, res.status, res.first_err });
    }
    var found = try prop.snapshot(gpa, sb.root(), "");
    defer found.deinit(gpa);
    if (!found.eql(want)) {
        want.dump("expected");
        found.dump("found");
    }
    try ensure(found.eql(want), "tree after {s} all differs", .{if (is_undo) "undo" else "redo"});
}

const copy_sources = [_][]const u8{ "/d", "/a.txt" };

pub const CopyOp = union(enum) {
    duplicate: u8,
    write: u8,
    add: u8,
    remove: u8,
    make_dir: u8,
    undo,
    redo,
};

fn subtreeEqual(gpa: std.mem.Allocator, source: []const u8, target: []const u8) !bool {
    if (!support.existsAt("{s}", .{source}) or !support.existsAt("{s}", .{target})) return false;
    var sb: [256]u8 = undefined;
    var tb: [256]u8 = undefined;
    const source_dir = support.existsAt("{s}/.", .{source});
    if (source_dir != support.existsAt("{s}/.", .{target})) return false;
    if (!source_dir) return std.mem.eql(u8, prop.readSmall(source, &sb), prop.readSmall(target, &tb));
    var left = try prop.snapshot(gpa, source, "");
    defer left.deinit(gpa);
    var right = try prop.snapshot(gpa, target, "");
    defer right.deinit(gpa);
    return left.eql(&right);
}

fn applyCopyEdit(sb: *Sandbox, tree: *const Tree, op: CopyOp) !void {
    if (tree.lines.items.len == 0) return;
    var rb: [1024]u8 = undefined;
    var cb: [16]u8 = undefined;
    sb.next_token += 1;
    const token = std.fmt.bufPrint(&cb, "u{d}", .{sb.next_token}) catch unreachable;
    switch (op) {
        .write, .remove => |raw| {
            for (0..tree.lines.items.len) |k| {
                const line = tree.lines.items[(raw + k) % tree.lines.items.len];
                if (isDirLine(line)) continue;
                if (op == .write) return prop.putFile(sb.root(), relOf(line), token);
                var pb: [1024]u8 = undefined;
                return fs_ops.deleteImmediately(std.testing.allocator, prop.pathOf(&pb, sb.root(), relOf(line)));
            }
        },
        .add, .make_dir => |raw| {
            const dir = pickDir(tree, raw);
            const rel = std.fmt.bufPrint(&rb, "{s}/n{d}", .{ dir, sb.next_token }) catch unreachable;
            if (op == .add) return prop.putFile(sb.root(), rel, token);
            return prop.makeDir(sb.root(), rel);
        },
        else => unreachable,
    }
}

fn checkCopyUndo(gpa: std.mem.Allocator, sb: *Sandbox, step: usize) !void {
    const steps_top: []const fs_undo.UndoStep = if (sb.undo.undo_list.items.len > 0) sb.undo.undo_list.items[sb.undo.undo_list.items.len - 1] else &.{};
    var equal: [4]bool = @splat(false);
    var present: [4]bool = @splat(false);
    var targets: [4][1024]u8 = undefined;
    var lens: [4]usize = @splat(0);
    std.debug.assert(steps_top.len <= equal.len);
    for (steps_top, 0..) |st, i| {
        const pair = switch (st) {
            .copy => |p| p,
            else => continue,
        };
        present[i] = support.existsAt("{s}", .{pair.to});
        equal[i] = try subtreeEqual(gpa, pair.from, pair.to);
        @memcpy(targets[i][0..pair.to.len], pair.to);
        lens[i] = pair.to.len;
    }
    replayOnce(gpa, &sb.undo, true);
    for (0..steps_top.len) |i| {
        if (!present[i]) continue;
        const target = targets[i][0..lens[i]];
        const removed = !support.existsAt("{s}", .{target});
        try ensure(!removed or equal[i], "step {d}: undo deleted the copy {s} that differs from its source", .{ step, target });
        try ensure(removed or !equal[i], "step {d}: undo kept the copy {s} that still equals its source", .{ step, target });
    }
}

pub const UndoCopyKeepsEdits = struct {
    pub const name = "undo of a copy deletes it only while it equals its source";
    pub const steps: usize = 50;
    pub const seeds = [_]u64{ 5, 25, 125, 625, 3125, 15625 };
    pub const Op = CopyOp;

    pub fn gen(r: std.Random) Op {
        const raw = prop.pick(r, 64);
        return switch (prop.pick(r, 12)) {
            0, 1, 2 => .{ .duplicate = raw },
            3, 4 => .{ .write = raw },
            5 => .{ .add = raw },
            6 => .{ .remove = raw },
            7 => .{ .make_dir = raw },
            8, 9, 10 => .undo,
            else => .redo,
        };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        var sb: Sandbox = undefined;
        try Sandbox.make(&sb);
        defer sb.drop(gpa);
        for (ops, 0..) |op, step| {
            var tree = try prop.snapshot(gpa, sb.root(), "");
            defer tree.deinit(gpa);
            switch (op) {
                .duplicate => |raw| {
                    if (tree.lines.items.len > tree_lines_max) continue;
                    var pb: [1024]u8 = undefined;
                    const paths = [_][]const u8{prop.pathOf(&pb, sb.root(), copy_sources[raw % copy_sources.len])};
                    var res = sb.undo.duplicateBatch(gpa, &paths) catch continue;
                    res.deinit(gpa);
                },
                .undo => try checkCopyUndo(gpa, &sb, step),
                .redo => replayOnce(gpa, &sb.undo, false),
                else => try applyCopyEdit(&sb, &tree, op),
            }
        }
    }
};

test "property: undo of a copy deletes it only while it equals its source" {
    try prop.check(UndoCopyKeepsEdits, std.testing.allocator);
}

test "counterexample: undo of Duplicate deletes a copy the user wrote to after the duplicate" {
    if (finding_undo_deletes_edited_copy) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var sb: Sandbox = undefined;
    try Sandbox.make(&sb);
    defer sb.drop(gpa);
    var buf: [1024]u8 = undefined;
    const paths = [_][]const u8{prop.pathOf(&buf, sb.root(), "/d")};
    var res = try sb.undo.duplicateBatch(gpa, &paths);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), res.succeeded);
    try prop.writeFile(sb.root(), "/d copy/mine.txt", "u9");
    var u = try sb.undo.undo(gpa);
    defer u.deinit(gpa);
    try std.testing.expectEqual(@as(?u64, 2), support.sizeAt("{s}/d copy/mine.txt", .{sb.root()}));
}

test "property: undo and redo never destroy user content (B1, B2, B3)" {
    try prop.check(UndoKeepsUserData, std.testing.allocator);
}

test "property: undo all then redo all restores each tree (H7)" {
    try prop.check(UndoRoundTrip, std.testing.allocator);
}
