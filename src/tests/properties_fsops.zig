const std = @import("std");
const walk = @import("../index/walk.zig");
const fs_ops = @import("../fs/ops.zig");
const fs_undo = @import("../fs/undo.zig");
const support = @import("support.zig");
const prop = @import("properties_support.zig");

extern "c" fn lstat(path: [*:0]const u8, buf: *std.c.Stat) c_int;

const ensure = prop.ensure;
const Tree = prop.Tree;

const rename_pool = [_][]const u8{ "a.txt", "B.txt", "cc", "D.md", "e" };
const entries_max: usize = 24;
const name_len_max: usize = 32;

pub const RenameOp = union(enum) {
    rename: struct { entry: u8, name: u8, mask: u8 },
    case_flip: struct { entry: u8, mask: u8 },
    link: struct { entry: u8, name: u8, mask: u8 },
    create: struct { name: u8, mask: u8 },
    undo,
    redo,
};

const Entry = struct {
    name: [name_len_max]u8 = undefined,
    len: usize = 0,
    ino: u64 = 0,

    fn get(e: *const Entry) []const u8 {
        return e.name[0..e.len];
    }

    fn set(e: *Entry, name: []const u8) void {
        std.debug.assert(name.len <= name_len_max);
        @memcpy(e.name[0..name.len], name);
        e.len = name.len;
    }
};

const Folder = struct {
    entries: [entries_max]Entry = undefined,
    count: usize = 0,

    fn find(f: *const Folder, name: []const u8, insensitive: bool, skip: ?usize) ?usize {
        for (f.entries[0..f.count], 0..) |*e, i| {
            if (skip != null and skip.? == i) continue;
            if (sameName(e.get(), name, insensitive)) return i;
        }
        return null;
    }

    fn sort(f: *Folder) void {
        std.mem.sort(Entry, f.entries[0..f.count], {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.get(), b.get());
            }
        }.lt);
    }

    fn eql(a: *const Folder, b: *const Folder) bool {
        if (a.count != b.count) return false;
        for (a.entries[0..a.count], b.entries[0..b.count]) |*x, *y| {
            if (!std.mem.eql(u8, x.get(), y.get()) or x.ino != y.ino) return false;
        }
        return true;
    }

    fn inodes(f: *const Folder, out: *[entries_max]u64) []u64 {
        for (f.entries[0..f.count], 0..) |e, i| out[i] = e.ino;
        std.mem.sort(u64, out[0..f.count], {}, std.sort.asc(u64));
        return out[0..f.count];
    }

    fn dump(f: *const Folder, label: []const u8) void {
        if (!prop.verbose) return;
        std.debug.print("    {s}:", .{label});
        for (f.entries[0..f.count]) |*e| std.debug.print(" [{s} #{d}]", .{ e.get(), e.ino });
        std.debug.print("\n", .{});
    }
};

pub const finding_hardlink_case_rename_reports_success = false;

fn outcome(made: anyerror![]u8) []const u8 {
    if (made) |_| return "success" else |err| return @errorName(err);
}

fn sameName(a: []const u8, b: []const u8, insensitive: bool) bool {
    if (insensitive) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

fn flipCase(buf: []u8, name: []const u8, mask: u8) []const u8 {
    std.debug.assert(buf.len >= name.len);
    for (name, 0..) |c, i| {
        const bit: u3 = @intCast(i % 8);
        const flip = (mask >> bit) & 1 == 1 and std.ascii.isAlphabetic(c);
        buf[i] = if (!flip) c else if (std.ascii.isUpper(c)) std.ascii.toLower(c) else std.ascii.toUpper(c);
    }
    return buf[0..name.len];
}

fn inodeOf(root: []const u8, name: []const u8) !u64 {
    var buf: [1024]u8 = undefined;
    const pz = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ root, name }, 0);
    var st: std.c.Stat = undefined;
    if (lstat(pz, &st) != 0) return error.StatFailed;
    return @intCast(st.ino);
}

fn readFolder(gpa: std.mem.Allocator, root: []const u8) !Folder {
    var listing: walk.Listing = .{ .id = 0 };
    defer listing.deinit(gpa);
    if (!walk.listOne(gpa, root, &listing)) return error.ListFailed;
    var f: Folder = .{};
    for (listing.ents.items) |r| {
        std.debug.assert(f.count < entries_max);
        const name = listing.entName(r);
        f.entries[f.count].set(name);
        f.entries[f.count].ino = try inodeOf(root, name);
        f.count += 1;
    }
    f.sort();
    return f;
}

fn volumeIgnoresCase(root: []const u8) !bool {
    try prop.putFile(root, "/Probe", "p");
    const insensitive = support.existsAt("{s}/probe", .{root});
    var buf: [256]u8 = undefined;
    try fs_ops.deleteImmediately(std.testing.allocator, prop.pathOf(&buf, root, "/Probe"));
    return insensitive;
}

const CaseStep = struct {
    ino: u64 = 0,
    from: Entry = .{},
    to: Entry = .{},
    active: bool = false,

    fn remember(c: *CaseStep, ino: u64, from: []const u8, to: []const u8) void {
        c.from.set(from);
        c.to.set(to);
        c.ino = ino;
        c.active = true;
    }
};

const RenameRun = struct {
    root: []const u8,
    insensitive: bool,
    undo: fs_undo.UndoStack = .{},
    tokens: u16 = 0,
    undo_case: CaseStep = .{},
    redo_case: CaseStep = .{},

    fn forget(run: *RenameRun) void {
        run.undo_case.active = false;
        run.redo_case.active = false;
    }
};

fn checkRename(gpa: std.mem.Allocator, run: *RenameRun, before: *const Folder, entry_raw: u8, new_name: []const u8, step: usize) !void {
    if (before.count == 0) return;
    const index = entry_raw % before.count;
    const entry = &before.entries[index];
    var pb: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/{s}", .{ run.root, entry.get() }) catch unreachable;
    const exact_same = std.mem.eql(u8, entry.get(), new_name);
    const other = if (exact_same) null else before.find(new_name, run.insensitive, index);
    const taken = other != null;
    const made = run.undo.renameItem(gpa, path, new_name);
    if (made) |dst| gpa.free(dst) else |_| {}
    const hardlink_twin = taken and before.entries[other.?].ino == entry.ino;
    const tolerated = finding_hardlink_case_rename_reports_success and hardlink_twin and !std.meta.isError(made);
    var want = before.*;
    if (!taken) want.entries[index].set(new_name);
    want.sort();
    var after = try readFolder(gpa, run.root);
    if (!want.eql(&after)) {
        before.dump("before");
        want.dump("expected");
        after.dump("found");
    }
    if (taken) {
        try ensure(tolerated or made == error.NameTaken, "step {d}: rename {s} -> {s} onto another entry returned {s}", .{ step, entry.get(), new_name, outcome(made) });
    } else {
        try ensure(!std.meta.isError(made), "step {d}: rename {s} -> {s} to a free name returned {s}", .{ step, entry.get(), new_name, outcome(made) });
    }
    try ensure(want.eql(&after), "step {d}: rename {s} -> {s} left the wrong folder", .{ step, entry.get(), new_name });
    run.forget();
    if (!taken and !exact_same and sameName(entry.get(), new_name, true)) run.undo_case.remember(entry.ino, new_name, entry.get());
}

fn checkReplay(gpa: std.mem.Allocator, run: *RenameRun, before: *const Folder, is_undo: bool, step: usize) !void {
    const expect = if (is_undo) run.undo_case else run.redo_case;
    var res = (if (is_undo) run.undo.undo(gpa) else run.undo.redo(gpa)) catch |err| {
        try ensure(!expect.active, "step {d}: replay of a case-only rename failed: {any}", .{ step, err });
        return;
    };
    defer res.deinit(gpa);
    var after = try readFolder(gpa, run.root);
    var ib: [entries_max]u64 = undefined;
    var ia: [entries_max]u64 = undefined;
    if (!std.mem.eql(u64, before.inodes(&ib), after.inodes(&ia))) {
        before.dump("before");
        after.dump("found");
    }
    try ensure(std.mem.eql(u64, before.inodes(&ib), after.inodes(&ia)), "step {d}: {s} replaced or lost an entry", .{ step, if (is_undo) "undo" else "redo" });
    run.forget();
    if (!expect.active) return;
    var found = false;
    for (after.entries[0..after.count]) |*e| {
        if (e.ino == expect.ino and std.mem.eql(u8, e.get(), expect.to.get())) found = true;
    }
    if (!found) after.dump("found");
    try ensure(found, "step {d}: {s} of a case-only rename did not restore {s}", .{ step, if (is_undo) "undo" else "redo", expect.to.get() });
    const next = if (is_undo) &run.redo_case else &run.undo_case;
    next.remember(expect.ino, expect.to.get(), expect.from.get());
}

fn applyRename(gpa: std.mem.Allocator, run: *RenameRun, op: RenameOp, step: usize) !void {
    var before = try readFolder(gpa, run.root);
    var nb: [name_len_max]u8 = undefined;
    switch (op) {
        .rename => |r| try checkRename(gpa, run, &before, r.entry, flipCase(&nb, rename_pool[r.name % rename_pool.len], r.mask), step),
        .case_flip => |c| {
            if (before.count == 0) return;
            const name = before.entries[c.entry % before.count].get();
            try checkRename(gpa, run, &before, c.entry, flipCase(&nb, name, c.mask | 1), step);
        },
        .link => |l| {
            if (before.count == 0) return;
            const name = flipCase(&nb, rename_pool[l.name % rename_pool.len], l.mask);
            if (before.find(name, run.insensitive, null) != null) return;
            var fb: [64]u8 = undefined;
            var tb: [64]u8 = undefined;
            const from = std.fmt.bufPrint(&fb, "/{s}", .{before.entries[l.entry % before.count].get()}) catch unreachable;
            _ = prop.linkFile(run.root, from, std.fmt.bufPrint(&tb, "/{s}", .{name}) catch unreachable);
            run.forget();
        },
        .create => |c| {
            const name = flipCase(&nb, rename_pool[c.name % rename_pool.len], c.mask);
            if (before.find(name, run.insensitive, null) != null) return;
            run.tokens += 1;
            var rb: [64]u8 = undefined;
            var cb: [16]u8 = undefined;
            try prop.putFile(run.root, std.fmt.bufPrint(&rb, "/{s}", .{name}) catch unreachable, std.fmt.bufPrint(&cb, "t{d}", .{run.tokens}) catch unreachable);
            run.forget();
        },
        .undo => try checkReplay(gpa, run, &before, true, step),
        .redo => try checkReplay(gpa, run, &before, false, step),
    }
}

pub const RenameKeepsEntries = struct {
    pub const name = "rename allows case-only changes and never replaces another entry";
    pub const steps: usize = 60;
    pub const seeds = [_]u64{ 9, 19, 29, 39, 49, 59 };
    pub const Op = RenameOp;

    pub fn gen(r: std.Random) Op {
        const a = prop.pick(r, 64);
        const b = prop.pick(r, 64);
        const mask = prop.pick(r, 255);
        return switch (prop.pick(r, 10)) {
            0, 1, 2 => .{ .rename = .{ .entry = a, .name = b, .mask = mask } },
            3, 4 => .{ .case_flip = .{ .entry = a, .mask = mask } },
            5 => .{ .link = .{ .entry = a, .name = b, .mask = mask } },
            6 => .{ .create = .{ .name = b, .mask = mask } },
            7, 8 => .undo,
            else => .redo,
        };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        const tmp = try support.TempDir.create("/tmp/zigder-pren");
        defer tmp.cleanup();
        try prop.putFile(tmp.path(), "/a.txt", "t0");
        try prop.makeDir(tmp.path(), "/cc");
        var state: RenameRun = .{ .root = tmp.path(), .insensitive = try volumeIgnoresCase(tmp.path()) };
        defer state.undo.deinit(gpa);
        for (ops, 0..) |op, step| try applyRename(gpa, &state, op, step);
    }
};

test "property: rename allows case-only changes and never replaces another entry (H9)" {
    try prop.check(RenameKeepsEntries, std.testing.allocator);
}

test "counterexample: renaming a hardlink to a case variant of its twin's name reports success" {
    if (finding_hardlink_case_rename_reports_success) return error.SkipZigTest;
    try prop.replay(RenameKeepsEntries, std.testing.allocator, &.{
        .{ .link = .{ .entry = 42, .name = 49, .mask = 4 } },
        .{ .rename = .{ .entry = 35, .name = 40, .mask = 146 } },
    });
}

const MountStyle = enum(u2) { none, dev_and_flag, dev_only, flag_only };
const mount_dirs = [_][]const u8{ "/t", "/t/a", "/t/a/b", "/t/c", "/t/c/d" };
const tree_files = [_][]const u8{ "/t/f0", "/t/a/f1", "/t/a/b/f2", "/t/c/f3", "/t/c/d/f4", "/o/f5" };
const target_count: u8 = mount_dirs.len + tree_files.len - 1;

var fake_root_buf: [256]u8 = undefined;
var fake_root_len: usize = 0;
var fake_styles: [mount_dirs.len]MountStyle = @splat(.none);

fn fakeRel(path: []const u8) ?[]const u8 {
    const root = fake_root_buf[0..fake_root_len];
    if (!std.mem.startsWith(u8, path, root)) return null;
    return path[root.len..];
}

fn underRel(rel: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, rel, dir)) return false;
    return rel.len == dir.len or rel[dir.len] == '/' or rel[dir.len] == '|';
}

fn fakeStatDev(pz: [*:0]const u8) ?fs_ops.DevT {
    var st: std.c.Stat = undefined;
    if (lstat(pz, &st) != 0) return null;
    const rel = fakeRel(std.mem.span(pz)) orelse return st.dev;
    var dev: fs_ops.DevT = 1;
    for (mount_dirs, fake_styles, 0..) |dir, style, i| {
        if (style != .dev_and_flag and style != .dev_only) continue;
        if (underRel(rel, dir)) dev = @intCast(100 + i);
    }
    return dev;
}

fn fakeListDir(gpa: std.mem.Allocator, path: []const u8, listing: *walk.Listing) bool {
    if (!walk.listOne(gpa, path, listing)) return false;
    const rel = fakeRel(path) orelse return true;
    var cb: [256]u8 = undefined;
    for (listing.ents.items) |*r| {
        const child = std.fmt.bufPrint(&cb, "{s}/{s}", .{ rel, listing.entName(r.*) }) catch continue;
        for (mount_dirs, fake_styles) |dir, style| {
            if (style != .dev_and_flag and style != .flag_only) continue;
            if (std.mem.eql(u8, child, dir)) r.kind |= walk.FLAG_MOUNT;
        }
    }
    return true;
}

pub const DeleteOp = struct { target: u8, styles: u16 };

fn targetRel(raw: u8) []const u8 {
    const t = raw % target_count;
    if (t < mount_dirs.len) return mount_dirs[t];
    return tree_files[t - mount_dirs.len];
}

fn styleOf(styles: u16, dir: usize) MountStyle {
    const bits: u2 = @intCast((styles >> @intCast(3 * dir)) & 3);
    if ((styles >> @intCast(3 * dir + 2)) & 1 == 0) return .none;
    return @fromBackingInt(@intCast(bits));
}

fn buildTrial(trial_root: []const u8) !void {
    try prop.makeDir(trial_root, "");
    for (mount_dirs) |d| try prop.makeDir(trial_root, d);
    try prop.makeDir(trial_root, "/o");
    for (tree_files, 0..) |f, i| {
        var cb: [8]u8 = undefined;
        try prop.putFile(trial_root, f, std.fmt.bufPrint(&cb, "c{d}", .{i}) catch unreachable);
    }
}

fn protectedLine(line: []const u8, target: []const u8, target_mount: bool) bool {
    if (!underRel(line, target)) return true;
    if (target_mount) return true;
    for (mount_dirs, fake_styles) |dir, style| {
        if (style == .none or dir.len <= target.len) continue;
        if (underRel(dir, target) and underRel(line, dir)) return true;
    }
    return false;
}

fn expectBoundary(target: []const u8, target_mount: bool) bool {
    if (target_mount) return true;
    for (mount_dirs, fake_styles) |dir, style| {
        if (style != .none and dir.len > target.len and underRel(dir, target)) return true;
    }
    return false;
}

fn checkDelete(gpa: std.mem.Allocator, trial_root: []const u8, op: DeleteOp, step: usize) !void {
    const target = targetRel(op.target);
    var target_mount = false;
    for (mount_dirs, 0..) |dir, i| {
        fake_styles[i] = styleOf(op.styles, i);
        if (std.mem.eql(u8, dir, target)) target_mount = fake_styles[i] == .dev_and_flag or fake_styles[i] == .dev_only;
    }
    var before = try prop.snapshot(gpa, trial_root, "");
    defer before.deinit(gpa);
    var pb: [512]u8 = undefined;
    const made = fs_ops.deleteImmediatelyWith(gpa, prop.pathOf(&pb, trial_root, target), .{ .list_dir = fakeListDir, .stat_dev = fakeStatDev });
    var after = try prop.snapshot(gpa, trial_root, "");
    defer after.deinit(gpa);
    const boundary = expectBoundary(target, target_mount);
    if (boundary) {
        try ensure(made == error.MountPoint, "step {d}: delete of {s} across a mount returned {any}", .{ step, target, made });
    } else {
        try ensure(!std.meta.isError(made), "step {d}: delete of {s} without a mount returned {any}", .{ step, target, made });
    }
    for (before.lines.items) |line| {
        const keep = protectedLine(line, target, target_mount);
        if (keep != after.has(line)) after.dump("after delete");
        if (keep) try ensure(after.has(line), "step {d}: delete of {s} removed {s} across a mount boundary", .{ step, target, line });
        if (!boundary and !keep) try ensure(!after.has(line), "step {d}: delete of {s} left {s}", .{ step, target, line });
    }
    try ensure(after.lines.items.len <= before.lines.items.len, "step {d}: delete created entries", .{step});
}

pub const DeleteStopsAtMounts = struct {
    pub const name = "recursive delete never crosses a mount boundary";
    pub const steps: usize = 40;
    pub const seeds = [_]u64{ 4, 8, 15, 16, 23, 42 };
    pub const Op = DeleteOp;

    pub fn gen(r: std.Random) Op {
        return .{ .target = prop.pick(r, target_count), .styles = r.int(u16) };
    }

    pub fn run(gpa: std.mem.Allocator, ops: []const Op) !void {
        const tmp = try support.TempDir.create("/tmp/zigder-pdel");
        defer tmp.cleanup();
        defer fake_root_len = 0;
        for (ops, 0..) |op, step| {
            var rb: [256]u8 = undefined;
            const trial_root = std.fmt.bufPrint(&rb, "{s}/n{d}", .{ tmp.path(), step }) catch unreachable;
            try buildTrial(trial_root);
            @memcpy(fake_root_buf[0..trial_root.len], trial_root);
            fake_root_len = trial_root.len;
            try checkDelete(gpa, trial_root, op, step);
        }
    }
};

test "property: recursive delete never crosses a mount boundary (H10)" {
    try prop.check(DeleteStopsAtMounts, std.testing.allocator);
}
