const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };

var log_err_count: usize = 0;
var args_buffer: [8192]u8 = undefined;

const Shard = struct {
    index: usize,
    count: usize,

    fn parse(spec: []const u8) ?Shard {
        const slash = std.mem.indexOfScalar(u8, spec, '/') orelse return null;
        const index = std.fmt.parseUnsigned(usize, spec[0..slash], 10) catch return null;
        const count = std.fmt.parseUnsigned(usize, spec[slash + 1 ..], 10) catch return null;
        if (count == 0 or index >= count) return null;
        return .{ .index = index, .count = count };
    }

    fn owns(shard: Shard, test_index: usize) bool {
        return test_index % shard.count == shard.index;
    }
};

pub fn main(init: std.process.Init.Minimal) void {
    var fba: std.heap.FixedBufferAllocator = .init(&args_buffer);
    const args = init.args.toSlice(fba.allocator()) catch @panic("unable to parse command line args");
    var shard: Shard = .{ .index = 0, .count = 1 };
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--list")) {
            for (builtin.test_functions) |test_fn| std.debug.print("{s}\n", .{test_fn.name});
            return;
        } else if (std.mem.startsWith(u8, arg, "--shard=")) {
            shard = Shard.parse(arg["--shard=".len..]) orelse
                std.debug.panic("--shard wants INDEX/COUNT with INDEX below COUNT, got {s}", .{arg});
        } else {
            std.debug.panic("unrecognized command line argument: {s}", .{arg});
        }
    }

    var ran: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var leaks: usize = 0;
    for (builtin.test_functions, 0..) |test_fn, i| {
        if (!shard.owns(i)) continue;
        ran += 1;
        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        defer {
            testing.io_instance.deinit();
            if (testing.allocator_instance.deinit() != 0) {
                leaks += 1;
                std.debug.print("{s}...LEAK\n", .{test_fn.name});
            }
        }
        testing.log_level = .warn;
        testing.environ = init.environ;

        test_fn.func() catch |err| switch (err) {
            error.SkipZigTest => skipped += 1,
            else => {
                failed += 1;
                std.debug.print("{s}...FAIL ({t})\n", .{ test_fn.name, err });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        };
    }

    if (failed == 0 and leaks == 0 and log_err_count == 0) return;
    std.debug.print(
        "shard {d}/{d}: {d} of {d} tests ran; {d} skipped; {d} failed; {d} leaked; {d} errors logged\n",
        .{ shard.index, shard.count, ran, builtin.test_functions.len, skipped, failed, leaks, log_err_count },
    );
    std.process.exit(1);
}

test "every test index belongs to exactly one shard" {
    for (1..17) |count| {
        for (0..300) |test_index| {
            var owners: usize = 0;
            for (0..count) |index| {
                const shard: Shard = .{ .index = index, .count = count };
                owners += @intFromBool(shard.owns(test_index));
            }
            try testing.expectEqual(@as(usize, 1), owners);
        }
    }
}

test "a shard spec outside INDEX/COUNT is rejected" {
    try testing.expectEqual(Shard{ .index = 3, .count = 8 }, Shard.parse("3/8").?);
    try testing.expectEqual(@as(?Shard, null), Shard.parse("8/8"));
    try testing.expectEqual(@as(?Shard, null), Shard.parse("0/0"));
    try testing.expectEqual(@as(?Shard, null), Shard.parse("3"));
    try testing.expectEqual(@as(?Shard, null), Shard.parse("a/8"));
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(message_level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(message_level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n", args);
    }
}
