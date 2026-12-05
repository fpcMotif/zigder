const std = @import("std");

const ui_dir = "src/ui";
const ui_flush_file = "src/ui/view.zig";
const ui_tests_file = "src/tests/ui.zig";
const ui_tests_state_reads = [_][]const u8{ "currentPath", "deinit", "tab" };
const doc_files = [_][]const u8{ "AGENTS.md", "README.md", "plans/README.md" };
const comment_roots = [_][]const u8{ "src", "tools" };
const comment_lines_max = 3;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const cwd = std.Io.Dir.cwd();
    var bad: usize = 0;

    var dir = try cwd.openDir(io, ui_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const path = try std.fs.path.join(gpa, &.{ ui_dir, entry.name });
        defer gpa.free(path);
        if (std.mem.eql(u8, path, ui_flush_file)) continue;
        const data = try cwd.readFileAlloc(io, path, gpa, .limited(16 << 20));
        defer gpa.free(data);
        if (mutableStateLine(data)) |line| {
            std.debug.print(
                "{s}:{d}: views take `*const AppState` and push `commands.Command` values; only {s} mutates state\n",
                .{ path, line, ui_flush_file },
            );
            bad += 1;
        }
    }

    {
        const data = try cwd.readFileAlloc(io, ui_tests_file, gpa, .limited(16 << 20));
        defer gpa.free(data);
        if (directStateCallLine(data)) |line| {
            std.debug.print(
                "{s}:{d}: drive UI tests with ui.Tester input events, not AppState methods, fields, or commands.dispatch\n",
                .{ ui_tests_file, line },
            );
            bad += 1;
        }
    }

    for (doc_files) |doc| {
        const data = cwd.readFileAlloc(io, doc, gpa, .limited(16 << 20)) catch continue;
        defer gpa.free(data);
        bad += try checkDocRefs(io, gpa, doc, data);
    }

    var comment_lines: usize = 0;
    for (comment_roots) |root| {
        var root_dir = try cwd.openDir(io, root, .{ .iterate = true });
        defer root_dir.close(io);
        var walker = try root_dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            const path = try std.fs.path.join(gpa, &.{ root, entry.path });
            defer gpa.free(path);
            const data = try cwd.readFileAlloc(io, path, gpa, .limited(16 << 20));
            defer gpa.free(data);
            comment_lines += commentLineCount(data);
        }
    }
    if (comment_lines > comment_lines_max) {
        std.debug.print(
            "{d} comment lines under src/ and tools/, limit {d}: carry intent in names, types, and tests\n",
            .{ comment_lines, comment_lines_max },
        );
        bad += 1;
    }

    if (bad > 0) std.process.exit(1);
    std.debug.print("rules: ui views read-only, ui tests input-driven, doc references resolve, no new comments\n", .{});
}

fn commentLineCount(data: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "//")) count += 1;
    }
    return count;
}

fn mutableStateLine(data: []const u8) ?usize {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, "AppState")) |at| : (pos = at + 1) {
        var i = at;
        if (i >= 8 and std.mem.eql(u8, data[i - 8 .. i], "app_mod.")) i -= 8;
        if (i == 0 or data[i - 1] != '*') continue;
        return lineOf(data, at);
    }
    return null;
}

fn directStateCallLine(data: []const u8) ?usize {
    if (std.mem.indexOf(u8, data, "commands.dispatch(")) |at| return lineOf(data, at);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, "state.")) |at| : (pos = at + 1) {
        if (at > 0 and isIdent(data[at - 1])) continue;
        var end = at + "state.".len;
        while (end < data.len and isIdent(data[end])) end += 1;
        const name = data[at + "state.".len .. end];
        if (name.len == 0) continue;
        var rest = end;
        while (rest < data.len and data[rest] == ' ') rest += 1;
        if (rest >= data.len) break;
        const is_call = data[rest] == '(';
        const is_assign = data[rest] == '=' and (rest + 1 >= data.len or data[rest + 1] != '=');
        if (!is_call and !is_assign) continue;
        if (is_call and isAllowedRead(name)) continue;
        return lineOf(data, at);
    }
    return null;
}

fn isAllowedRead(name: []const u8) bool {
    for (ui_tests_state_reads) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

fn checkDocRefs(io: std.Io, gpa: std.mem.Allocator, doc: []const u8, data: []const u8) !usize {
    var bad: usize = 0;
    var it = std.mem.splitScalar(u8, data, '`');
    var inside = false;
    while (it.next()) |span| : (inside = !inside) {
        if (!inside) continue;
        const ref = parseRef(span) orelse continue;
        const line_count = try lineCountOf(io, gpa, ref.path);
        if (line_count == null) {
            std.debug.print("{s}: `{s}` names a file that does not exist\n", .{ doc, span });
            bad += 1;
        } else if (ref.line > line_count.?) {
            std.debug.print("{s}: `{s}` points past the end of the file\n", .{ doc, span });
            bad += 1;
        }
    }
    return bad;
}

const Ref = struct { path: []const u8, line: usize };

fn parseRef(span: []const u8) ?Ref {
    if (std.mem.indexOfAny(u8, span, " (){}*\n") != null) return null;
    const ext = std.mem.indexOf(u8, span, ".zig") orelse return null;
    const path = span[0 .. ext + ".zig".len];
    if (std.mem.indexOfScalar(u8, path, '/') == null) return null;
    var line: usize = 0;
    const rest = span[path.len..];
    if (rest.len > 1 and rest[0] == ':') {
        const digits_end = std.mem.indexOfNone(u8, rest[1..], "0123456789") orelse rest.len - 1;
        line = std.fmt.parseInt(usize, rest[1 .. 1 + digits_end], 10) catch 0;
    } else if (rest.len != 0) return null;
    return .{ .path = path, .line = line };
}

fn lineCountOf(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !?usize {
    const cwd = std.Io.Dir.cwd();
    const prefixes = [_][]const u8{ "", "src/" };
    for (prefixes) |prefix| {
        const full = try std.mem.concat(gpa, u8, &.{ prefix, path });
        defer gpa.free(full);
        const data = cwd.readFileAlloc(io, full, gpa, .limited(16 << 20)) catch continue;
        defer gpa.free(data);
        return std.mem.count(u8, data, "\n") + 1;
    }
    return null;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn lineOf(data: []const u8, at: usize) usize {
    return std.mem.count(u8, data[0..at], "\n") + 1;
}

test "a view that takes a mutable AppState fails" {
    try std.testing.expectEqual(@as(?usize, 2), mutableStateLine("const x = 1;\nfn v(s: *AppState) void {}"));
    try std.testing.expectEqual(@as(?usize, 1), mutableStateLine("fn v(s: *app_mod.AppState) void {}"));
    try std.testing.expectEqual(@as(?usize, null), mutableStateLine("fn v(s: *const AppState) void {}"));
    try std.testing.expectEqual(@as(?usize, null), mutableStateLine("const AppState = app_mod.AppState;"));
}

test "a UI test that calls AppState or dispatch directly fails" {
    try std.testing.expectEqual(@as(?usize, 1), directStateCallLine("state.closeTab(0);"));
    try std.testing.expectEqual(@as(?usize, 2), directStateCallLine("t.frame();\nstate.active_tab = 1;"));
    try std.testing.expectEqual(@as(?usize, 1), directStateCallLine("_ = commands.dispatch(&state, x);"));
    try std.testing.expectEqual(@as(?usize, null), directStateCallLine("try expect(state.currentPath().len > 0);"));
    try std.testing.expectEqual(@as(?usize, null), directStateCallLine("try expect(state.active_tab == 1);"));
    try std.testing.expectEqual(@as(?usize, null), directStateCallLine("defer state.deinit();"));
    try std.testing.expectEqual(@as(?usize, null), directStateCallLine("var app_state = x; app_state.go();"));
}

test "comment lines count only lines that start with //" {
    try std.testing.expectEqual(@as(usize, 2), commentLineCount("/// doc\nconst x = 1; // tail\n    // inner\n"));
    try std.testing.expectEqual(@as(usize, 0), commentLineCount("const url = \"http://x\";\n"));
}

test "doc references parse paths and line numbers" {
    try std.testing.expectEqualDeep(Ref{ .path = "index/engine.zig", .line = 180 }, parseRef("index/engine.zig:180").?);
    try std.testing.expectEqualDeep(Ref{ .path = "src/tests/ui.zig", .line = 0 }, parseRef("src/tests/ui.zig").?);
    try std.testing.expectEqual(@as(?Ref, null), parseRef("mise exec -- zig build check"));
    try std.testing.expectEqual(@as(?Ref, null), parseRef("build.zig"));
}
