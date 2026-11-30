const std = @import("std");
const walk = @import("../index/walk.zig");
const engine_mod = @import("../index/engine.zig");
const support = @import("support.zig");

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
extern "c" fn mkdir(path: [*:0]const u8, mode: u16) c_int;
extern "c" fn link(from: [*:0]const u8, to: [*:0]const u8) c_int;

const o_write_create_truncate: c_int = 0x0001 | 0x0200 | 0x0400;

pub var verbose: bool = false;

pub const shrink_budget_runs: u32 = 400;

pub fn ensure(ok: bool, comptime fmt_str: []const u8, args: anytype) error{PropertyFailed}!void {
    if (ok) return;
    if (verbose) std.debug.print("    invariant broken: " ++ fmt_str ++ "\n", args);
    return error.PropertyFailed;
}

pub fn pick(r: std.Random, comptime n: u8) u8 {
    comptime std.debug.assert(n > 0);
    const v = r.uintLessThan(u8, n);
    std.debug.assert(v < n);
    return v;
}

fn generate(comptime P: type, seed: u64, out: []P.Op) void {
    std.debug.assert(out.len == P.steps);
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    for (out) |*op| op.* = P.gen(r);
}

fn fails(comptime P: type, gpa: std.mem.Allocator, ops: []const P.Op) !bool {
    P.run(gpa, ops) catch |err| {
        if (err == error.PropertyFailed) return true;
        return err;
    };
    return false;
}

fn shrink(comptime P: type, gpa: std.mem.Allocator, ops: []P.Op) !usize {
    var scratch: [P.steps]P.Op = undefined;
    var len: usize = ops.len;
    var chunk: usize = @max(len / 2, 1);
    var budget: u32 = shrink_budget_runs;
    while (budget > 0) {
        var removed = false;
        var start: usize = 0;
        while (start < len and budget > 0) {
            const end = @min(start + chunk, len);
            const kept = len - (end - start);
            @memcpy(scratch[0..start], ops[0..start]);
            @memcpy(scratch[start..kept], ops[end..len]);
            budget -= 1;
            if (try fails(P, gpa, scratch[0..kept])) {
                @memcpy(ops[0..kept], scratch[0..kept]);
                len = kept;
                removed = true;
            } else {
                start += chunk;
            }
        }
        if (!removed) {
            if (chunk == 1) break;
            chunk /= 2;
        }
    }
    std.debug.assert(len <= ops.len);
    return len;
}

fn report(comptime P: type, seed: u64, ops: []const P.Op) void {
    std.debug.print("\nproperty \"{s}\" failed: seed {d}, shrunk to {d} ops\n", .{ P.name, seed, ops.len });
    for (ops, 0..) |op, i| std.debug.print("  {d}: {any}\n", .{ i, op });
}

pub fn replay(comptime P: type, gpa: std.mem.Allocator, ops: []const P.Op) !void {
    verbose = true;
    defer verbose = false;
    try P.run(gpa, ops);
}

pub fn check(comptime P: type, gpa: std.mem.Allocator) !void {
    comptime std.debug.assert(P.steps > 0);
    comptime std.debug.assert(P.seeds.len > 0);
    var ops: [P.steps]P.Op = undefined;
    for (P.seeds) |seed| {
        generate(P, seed, &ops);
        if (!try fails(P, gpa, &ops)) continue;
        const len = try shrink(P, gpa, &ops);
        report(P, seed, ops[0..len]);
        verbose = true;
        defer verbose = false;
        P.run(gpa, ops[0..len]) catch {};
        return error.PropertyFailed;
    }
}

pub fn exhaust(comptime P: type, gpa: std.mem.Allocator, alphabet: []const P.Op, comptime depth: usize) !usize {
    comptime std.debug.assert(depth > 0);
    std.debug.assert(alphabet.len > 0);
    var digits: [depth]usize = @splat(0);
    var ops: [depth]P.Op = undefined;
    var runs: usize = 0;
    while (true) : (runs += 1) {
        for (&ops, digits) |*op, d| op.* = alphabet[d];
        if (try fails(P, gpa, &ops)) {
            std.debug.print("\nexhaustive \"{s}\" failed at depth {d}\n", .{ P.name, depth });
            for (ops, 0..) |op, i| std.debug.print("  {d}: {any}\n", .{ i, op });
            return error.PropertyFailed;
        }
        var i: usize = 0;
        while (i < depth) : (i += 1) {
            digits[i] += 1;
            if (digits[i] < alphabet.len) break;
            digits[i] = 0;
        }
        if (i == depth) break;
    }
    std.debug.assert(runs + 1 == std.math.pow(usize, alphabet.len, depth));
    return runs + 1;
}

pub const AppEnv = struct {
    tmp: support.TempDir,
    idx_dir: support.TempDir,
    engine: engine_mod.Engine,

    pub fn make(gpa: std.mem.Allocator, out: *AppEnv) !void {
        out.tmp = try support.TempDir.create("/tmp/zigder-pdir");
        errdefer out.tmp.cleanup();
        out.idx_dir = try support.TempDir.create("/tmp/zigder-pidx");
        errdefer out.idx_dir.cleanup();
        var buf: [256]u8 = undefined;
        const idx_path = pathOf(&buf, out.idx_dir.path(), "/p.zidx");
        try support.buildFlatIndex(gpa, out.idx_dir.path(), idx_path, 1);
        out.engine = try engine_mod.Engine.initHeadlessWithIndex(gpa, idx_path);
    }

    pub fn root(e: *const AppEnv) [:0]const u8 {
        return e.tmp.path();
    }

    pub fn drop(e: *AppEnv) void {
        e.engine.deinit();
        e.idx_dir.cleanup();
        e.tmp.cleanup();
    }
};

pub fn pathOf(buf: []u8, root: []const u8, rel: []const u8) []const u8 {
    std.debug.assert(root.len > 0);
    const out = std.fmt.bufPrint(buf, "{s}{s}", .{ root, rel }) catch unreachable;
    std.debug.assert(out.len == root.len + rel.len);
    return out;
}

pub fn writeFile(root: []const u8, rel: []const u8, content: []const u8) !void {
    std.debug.assert(rel.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, content, '\'') == null);
    try support.sh("printf '%s' '{s}' > '{s}{s}'", .{ content, root, rel });
}

pub const Tree = struct {
    lines: std.ArrayList([]u8) = .empty,

    pub fn deinit(t: *Tree, gpa: std.mem.Allocator) void {
        for (t.lines.items) |l| gpa.free(l);
        t.lines.deinit(gpa);
    }

    pub fn add(t: *Tree, gpa: std.mem.Allocator, comptime fmt_str: []const u8, args: anytype) !void {
        const line = try std.fmt.allocPrint(gpa, fmt_str, args);
        errdefer gpa.free(line);
        try t.lines.append(gpa, line);
    }

    pub fn sort(t: *Tree) void {
        std.mem.sort([]u8, t.lines.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
    }

    pub fn eql(a: *const Tree, b: *const Tree) bool {
        if (a.lines.items.len != b.lines.items.len) return false;
        for (a.lines.items, b.lines.items) |x, y| {
            if (!std.mem.eql(u8, x, y)) return false;
        }
        return true;
    }

    pub fn has(t: *const Tree, line: []const u8) bool {
        for (t.lines.items) |l| {
            if (std.mem.eql(u8, l, line)) return true;
        }
        return false;
    }

    pub fn containsContent(t: *const Tree, content: []const u8) bool {
        for (t.lines.items) |l| {
            const bar = std.mem.lastIndexOfScalar(u8, l, '|') orelse continue;
            if (std.mem.eql(u8, l[bar + 1 ..], content)) return true;
        }
        return false;
    }

    pub fn dump(t: *const Tree, label: []const u8) void {
        if (!verbose) return;
        std.debug.print("    {s}:", .{label});
        for (t.lines.items) |l| std.debug.print(" [{s}]", .{l});
        std.debug.print("\n", .{});
    }
};

pub fn makeDir(root: []const u8, rel: []const u8) !void {
    var buf: [1024]u8 = undefined;
    const pz = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ root, rel }, 0);
    if (mkdir(pz, 0o755) != 0) return error.MkdirFailed;
    std.debug.assert(pz.len == root.len + rel.len);
}

pub fn putFile(root: []const u8, rel: []const u8, content: []const u8) !void {
    var buf: [1024]u8 = undefined;
    const pz = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ root, rel }, 0);
    const fd = open(pz, o_write_create_truncate, @as(c_int, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = close(fd);
    const n = write(fd, content.ptr, content.len);
    if (n != @as(isize, @intCast(content.len))) return error.WriteFailed;
}

pub fn linkFile(root: []const u8, from_rel: []const u8, to_rel: []const u8) bool {
    var fb: [1024]u8 = undefined;
    var tb: [1024]u8 = undefined;
    const from_z = std.fmt.bufPrintSentinel(&fb, "{s}{s}", .{ root, from_rel }, 0) catch return false;
    const to_z = std.fmt.bufPrintSentinel(&tb, "{s}{s}", .{ root, to_rel }, 0) catch return false;
    return link(from_z, to_z) == 0;
}

pub fn readSmall(path: []const u8, out: []u8) []const u8 {
    var zbuf: [1024]u8 = undefined;
    const pz = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return "";
    const fd = open(pz, 0);
    if (fd < 0) return "";
    defer _ = close(fd);
    const n = read(fd, out.ptr, out.len);
    if (n <= 0) return "";
    return out[0..@intCast(n)];
}

const max_tree_dirs: usize = 256;

pub fn snapshot(gpa: std.mem.Allocator, root: []const u8, skip_name: []const u8) !Tree {
    var tree: Tree = .{};
    errdefer tree.deinit(gpa);
    var stack: std.ArrayList([]u8) = .empty;
    defer {
        for (stack.items) |p| gpa.free(p);
        stack.deinit(gpa);
    }
    try stack.append(gpa, try gpa.dupe(u8, ""));
    var visited: usize = 0;
    while (stack.pop()) |rel| : (visited += 1) {
        defer gpa.free(rel);
        std.debug.assert(visited < max_tree_dirs);
        try snapshotDir(gpa, root, rel, skip_name, &tree, &stack);
    }
    tree.sort();
    return tree;
}

fn snapshotDir(
    gpa: std.mem.Allocator,
    root: []const u8,
    rel: []const u8,
    skip_name: []const u8,
    tree: *Tree,
    stack: *std.ArrayList([]u8),
) !void {
    var dir_buf: [1024]u8 = undefined;
    var listing: walk.Listing = .{ .id = 0 };
    defer listing.deinit(gpa);
    if (!walk.listOne(gpa, pathOf(&dir_buf, root, rel), &listing)) return error.ListFailed;
    for (listing.ents.items) |r| {
        const nm = listing.entName(r);
        if (std.mem.eql(u8, nm, skip_name)) continue;
        const child_rel = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, nm });
        errdefer gpa.free(child_rel);
        if ((r.kind & 3) == walk.KIND_DIR) {
            try tree.lines.append(gpa, try std.fmt.allocPrint(gpa, "{s}/|d", .{child_rel}));
            try stack.append(gpa, child_rel);
            continue;
        }
        var content_buf: [256]u8 = undefined;
        var file_buf: [1024]u8 = undefined;
        const content = readSmall(pathOf(&file_buf, root, child_rel), &content_buf);
        try tree.lines.append(gpa, try std.fmt.allocPrint(gpa, "{s}|{s}", .{ child_rel, content }));
        gpa.free(child_rel);
    }
}
