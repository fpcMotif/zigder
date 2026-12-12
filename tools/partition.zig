const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        std.debug.print("usage: partition ALL_TESTS_LIST GROUP_LIST...\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const all = try cwd.readFileAlloc(io, args[1], arena, .limited(16 << 20));
    var groups: std.ArrayList([]const u8) = .empty;
    for (args[2..]) |path| {
        try groups.append(arena, try cwd.readFileAlloc(io, path, arena, .limited(16 << 20)));
    }
    if (misplacedCount(all, groups.items, .report) > 0) std.process.exit(1);
}

const Report = enum { report, quiet };

fn misplacedCount(all: []const u8, groups: []const []const u8, report: Report) usize {
    var misplaced: usize = 0;
    var total: usize = 0;
    var names = std.mem.tokenizeScalar(u8, all, '\n');
    while (names.next()) |name| {
        total += 1;
        var owners: usize = 0;
        for (groups) |group| owners += occurrences(group, name);
        if (owners == 1) continue;
        if (owners > 1 and isUnnamedBlock(name)) continue;
        misplaced += 1;
        if (report == .report) {
            std.debug.print("test runs in {d} ReleaseFast groups, want exactly 1: {s}\n", .{ owners, name });
        }
    }
    for (groups) |group| {
        var grouped = std.mem.tokenizeScalar(u8, group, '\n');
        while (grouped.next()) |name| {
            if (occurrences(all, name) > 0) continue;
            misplaced += 1;
            if (report == .report) std.debug.print("ReleaseFast group runs a test the full list lacks: {s}\n", .{name});
        }
    }
    if (total == 0) {
        misplaced += 1;
        if (report == .report) std.debug.print("the full test list is empty\n", .{});
    }
    return misplaced;
}

fn isUnnamedBlock(name: []const u8) bool {
    const leaf = name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| dot + 1 else 0..];
    if (!std.mem.startsWith(u8, leaf, "test_")) return false;
    const digits = leaf["test_".len..];
    if (digits.len == 0) return false;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return false;
    return true;
}

fn occurrences(list: []const u8, name: []const u8) usize {
    var count: usize = 0;
    var names = std.mem.tokenizeScalar(u8, list, '\n');
    while (names.next()) |candidate| count += @intFromBool(std.mem.eql(u8, candidate, name));
    return count;
}

test "groups that cover every test exactly once pass" {
    try std.testing.expectEqual(@as(usize, 0), misplacedCount("a\nb\nc\n", &.{ "a\nc\n", "b\n" }, .quiet));
}

test "a test missing from every group is misplaced" {
    try std.testing.expectEqual(@as(usize, 1), misplacedCount("a\nb\nc\n", &.{ "a\n", "b\n" }, .quiet));
}

test "a test in two groups is misplaced" {
    try std.testing.expectEqual(@as(usize, 1), misplacedCount("a\nb\n", &.{ "a\nb\n", "b\n" }, .quiet));
}

test "an unnamed import block may run in every group but a named test may not" {
    try std.testing.expectEqual(@as(usize, 0), misplacedCount("tests.test_0\na\n", &.{ "tests.test_0\na\n", "tests.test_0\n" }, .quiet));
    try std.testing.expectEqual(@as(usize, 1), misplacedCount("tests.test_0\n", &.{""}, .quiet));
    try std.testing.expectEqual(@as(usize, 1), misplacedCount("tests.test_x\n", &.{ "tests.test_x\n", "tests.test_x\n" }, .quiet));
}

test "a group test outside the full list is misplaced" {
    try std.testing.expectEqual(@as(usize, 1), misplacedCount("a\n", &.{"a\nz\n"}, .quiet));
}

test "an empty full list is misplaced" {
    try std.testing.expectEqual(@as(usize, 1), misplacedCount("", &.{""}, .quiet));
}
