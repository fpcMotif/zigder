const std = @import("std");
const assert = std.debug.assert;
const index_read = @import("read.zig");
const index_build = @import("build.zig");
const tcc = @import("tcc.zig");
const walk = @import("walk.zig");
const fsevents = @import("fsevents.zig");
const query_mod = @import("../search/query.zig");
const measure = @import("../measure.zig");

extern "c" fn posix_spawn(
    pid: *c_int,
    path: [*:0]const u8,
    file_actions: ?*const anyopaque,
    attr: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;
extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn usleep(usec: c_uint) c_int;
extern "c" var environ: [*:null]?[*:0]u8;

pub const build_flag = "--index-build";

const wnohang: c_int = 1;
const sigterm: c_int = 15;
const sigkill: c_int = 9;
const argv_count_max: u32 = 7;
const poll_interval_us: u32 = 50_000;
const poll_count_max: u32 = 72_000;
const term_poll_count_max: u32 = 40;

pub fn run(
    gpa: std.mem.Allocator,
    helper_exe: ?[]const u8,
    root: []const u8,
    home: []const u8,
    zidx_path: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) !void {
    assert(root.len > 0);
    assert(zidx_path.len > 0);
    const exe = helper_exe orelse return runInProcess(gpa, root, home, zidx_path, cancel);
    assert(exe.len > 0);

    const exe_z = try gpa.dupeSentinel(u8, exe, 0);
    defer gpa.free(exe_z);
    const root_z = try gpa.dupeSentinel(u8, root, 0);
    defer gpa.free(root_z);
    const zidx_z = try gpa.dupeSentinel(u8, zidx_path, 0);
    defer gpa.free(zidx_z);
    const home_z = try gpa.dupeSentinel(u8, home, 0);
    defer gpa.free(home_z);

    spawnAndWait(&.{ exe_z, build_flag, root_z, zidx_z, home_z }, cancel) catch |err| switch (err) {
        error.SpawnFailed => return runInProcess(gpa, root, home, zidx_path, cancel),
        else => return err,
    };
}

pub fn runInProcess(
    gpa: std.mem.Allocator,
    root: []const u8,
    home: []const u8,
    zidx_path: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) !void {
    assert(root.len > 0);
    assert(zidx_path.len > 0);
    const skip_paths = tcc.gatedPaths(gpa, home) catch &.{};
    defer index_read.freePaths(gpa, skip_paths);
    const ev_now = fsevents.currentId();
    const sync_now = query_mod.nowSecs();

    var scan_res = try walk.scanCancel(gpa, root, skip_paths, 4, cancel);
    defer scan_res.deinit();

    if (isCanceled(cancel)) return error.Canceled;
    try index_build.buildFromListings(scan_res.listings.items, ev_now, sync_now, home, zidx_path);
    measure.releaseHeap();
}

pub fn spawnAndWait(argv: []const [*:0]const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    assert(argv.len > 0);
    if (argv.len > argv_count_max) return error.TooManyArgs;
    var argv_z: [argv_count_max:null]?[*:0]const u8 = @splat(null);
    for (argv, 0..) |arg, arg_index| argv_z[arg_index] = arg;
    assert(argv_z[argv.len] == null);

    var pid: c_int = 0;
    if (posix_spawn(&pid, argv[0], null, null, &argv_z, @ptrCast(environ)) != 0) return error.SpawnFailed;
    assert(pid > 0);
    const status = try waitChild(pid, cancel);
    if (!exitedCleanly(status)) return error.ChildFailed;
}

pub fn childMain(gpa: std.mem.Allocator, args: []const [:0]const u8) u8 {
    if (args.len != 3) return 2;
    assert(args.len == 3);
    if (args[0].len == 0) return 2;
    if (args[1].len == 0) return 2;
    assert(args[0].len > 0);
    walk.noMaterialize();
    runInProcess(gpa, args[0], args[2], args[1], null) catch return 1;
    return 0;
}

fn waitChild(pid: c_int, cancel: ?*const std.atomic.Value(bool)) !c_int {
    assert(pid > 0);
    var status: c_int = 0;
    var poll_index: u32 = 0;
    while (poll_index < poll_count_max) : (poll_index += 1) {
        const reaped = waitpid(pid, &status, wnohang);
        if (reaped == pid) return status;
        if (reaped < 0) return error.ChildFailed;
        assert(reaped == 0);
        if (isCanceled(cancel)) {
            stopChild(pid);
            return error.Canceled;
        }
        _ = usleep(poll_interval_us);
    }
    assert(poll_index == poll_count_max);
    stopChild(pid);
    return error.ChildTimedOut;
}

fn stopChild(pid: c_int) void {
    assert(pid > 0);
    _ = kill(pid, sigterm);
    var status: c_int = 0;
    var poll_index: u32 = 0;
    while (poll_index < term_poll_count_max) : (poll_index += 1) {
        const reaped = waitpid(pid, &status, wnohang);
        if (reaped != 0) return;
        _ = usleep(poll_interval_us);
    }
    assert(poll_index == term_poll_count_max);
    _ = kill(pid, sigkill);
    _ = waitpid(pid, &status, 0);
}

fn exitedCleanly(status: c_int) bool {
    const signal_bits = status & 0x7f;
    const exit_code = (status >> 8) & 0xff;
    assert(signal_bits >= 0);
    assert(exit_code >= 0);
    if (signal_bits != 0) return false;
    return exit_code == 0;
}

fn isCanceled(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}
