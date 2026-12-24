const std = @import("std");
const builtin = @import("builtin");
const walk = @import("../index/walk.zig");
const index_build = @import("../index/build.zig");
const engine_mod = @import("../index/engine.zig");

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn system(cmd: [*:0]const u8) c_int;
extern "c" fn lstat(path: [*:0]const u8, buf: *std.c.Stat) c_int;

pub fn sh(comptime fmt_str: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    const cmd = try std.fmt.bufPrintSentinel(&buf, fmt_str, args, 0);
    try std.testing.expectEqual(@as(c_int, 0), system(cmd));
}

const TreeVisit = *const fn ([*:0]const u8, *const anyopaque, c_int, *anyopaque) callconv(.c) c_int;
extern "c" fn nftw(path: [*:0]const u8, visit: TreeVisit, max_fds: c_int, flags: c_int) c_int;
extern "c" fn remove(path: [*:0]const u8) c_int;

const FTW_PHYS: c_int = 1;
const FTW_DEPTH: c_int = if (builtin.os.tag.isDarwin()) 4 else 8;

fn removeVisited(path: [*:0]const u8, _: *const anyopaque, _: c_int, _: *anyopaque) callconv(.c) c_int {
    return remove(path);
}

pub fn removeTree(comptime fmt_str: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    const pz = try std.fmt.bufPrintSentinel(&buf, fmt_str, args, 0);
    var st: std.c.Stat = undefined;
    if (lstat(pz, &st) != 0) return;
    const removed = if (std.c.S.ISDIR(st.mode)) nftw(pz, removeVisited, 16, FTW_PHYS | FTW_DEPTH) else remove(pz);
    try std.testing.expectEqual(@as(c_int, 0), removed);
}

pub fn makeDirs(comptime fmt_str: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    const pz = try std.fmt.bufPrintSentinel(&buf, fmt_str, args, 0);
    for (1..pz.len + 1) |end| {
        if (end != pz.len and buf[end] != '/') continue;
        const kept = buf[end];
        buf[end] = 0;
        _ = std.c.mkdir(@ptrCast(&buf), 0o755);
        buf[end] = kept;
    }
    var st: std.c.Stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), lstat(pz, &st));
    try std.testing.expect(std.c.S.ISDIR(st.mode));
}

const FileBytes = union(enum) { text: []const u8, zeros: usize };

pub fn writeAt(bytes: FileBytes, comptime fmt_str: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    const pz = try std.fmt.bufPrintSentinel(&buf, fmt_str, args, 0);
    const fd = std.c.open(pz, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    const zero_block: [4096]u8 = @splat(0);
    var left: usize = switch (bytes) {
        .text => |text| text.len,
        .zeros => |len| len,
    };
    while (left > 0) {
        const chunk: []const u8 = switch (bytes) {
            .text => |text| text[text.len - left ..],
            .zeros => zero_block[0..@min(left, zero_block.len)],
        };
        const wrote = std.c.write(fd, chunk.ptr, chunk.len);
        try std.testing.expect(wrote > 0);
        left -= @intCast(wrote);
    }
}

pub fn existsAt(comptime fmt_str: []const u8, args: anytype) bool {
    var buf: [512]u8 = undefined;
    const pz = std.fmt.bufPrintSentinel(&buf, fmt_str, args, 0) catch return false;
    var st: std.c.Stat = undefined;
    return lstat(pz, &st) == 0;
}

pub fn sizeAt(comptime fmt_str: []const u8, args: anytype) ?u64 {
    var buf: [512]u8 = undefined;
    const pz = std.fmt.bufPrintSentinel(&buf, fmt_str, args, 0) catch return null;
    var st: std.c.Stat = undefined;
    if (lstat(pz, &st) != 0) return null;
    return @intCast(@max(st.size, 0));
}

pub const TempDir = struct {
    buf: [64:0]u8 = @splat(0),
    len: usize = 0,

    pub fn create(prefix: []const u8) !TempDir {
        var out: TempDir = .{};
        const full = try std.fmt.bufPrint(out.buf[0..out.buf.len], "{s}-XXXXXX", .{prefix});
        _ = mkdtemp(&out.buf) orelse return error.TmpDir;
        out.len = full.len;
        return out;
    }

    pub fn path(self: *const TempDir) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    pub fn cleanup(self: *const TempDir) void {
        if (self.len > 0) removeTree("{s}", .{self.path()}) catch {};
    }
};

pub fn buildFlatIndex(gpa: std.mem.Allocator, root: []const u8, idx_path: []const u8, event_id: u64) !void {
    var scanned = try walk.scan(gpa, root, &.{}, 2);
    defer scanned.deinit();
    try index_build.buildFromListings(scanned.listings.items, event_id, 1700000000, root, idx_path);
}

pub fn buildRootedIndex(gpa: std.mem.Allocator, root: []const u8, idx_path: []const u8, event_id: u64) !void {
    var scanned = try walk.scan(gpa, root, &.{}, 2);
    defer scanned.deinit();
    var l0: walk.Listing = .{ .id = 0 };
    defer l0.deinit(gpa);
    try l0.names.appendSlice(gpa, "tmp");
    try l0.ents.append(gpa, .{ .name_off = 0, .name_len = 3, .kind = walk.KIND_DIR, .size = 0, .alloc = 0, .mtime = 0, .child = 1 });
    const root_nm = std.fs.path.basename(root);
    var l1: walk.Listing = .{ .id = 1 };
    defer l1.deinit(gpa);
    try l1.names.appendSlice(gpa, root_nm);
    try l1.ents.append(gpa, .{ .name_off = 0, .name_len = @intCast(root_nm.len), .kind = walk.KIND_DIR, .size = 0, .alloc = 0, .mtime = 0, .child = 2 });
    for (scanned.listings.items) |*l| {
        l.id += 2;
        for (l.ents.items) |*r| {
            if (r.child != walk.NONE) r.child += 2;
        }
    }
    var full: std.ArrayList(walk.Listing) = .empty;
    defer full.deinit(gpa);
    try full.append(gpa, l0);
    try full.append(gpa, l1);
    try full.appendSlice(gpa, scanned.listings.items);
    try index_build.buildFromListings(full.items, event_id, 1700000000, root, idx_path);
}

pub fn initFixtureEngine(gpa: std.mem.Allocator, root: []const u8, idx_name: []const u8) !engine_mod.Engine {
    var buf: [128]u8 = undefined;
    const idx_path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, idx_name });
    try buildFlatIndex(gpa, root, idx_path, 1);
    return engine_mod.Engine.initHeadlessWithIndex(gpa, idx_path);
}
