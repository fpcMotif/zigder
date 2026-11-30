const std = @import("std");

const assert = std.debug.assert;

const thread_count_max: u8 = 8;
const requester_count_max: u8 = 3;
const state_count_max: u32 = 200_000;
const none: u8 = 0xff;
const holder_free: u8 = 0;
const holder_starter: u8 = 4;

const ThreadPc = enum(u8) { unspawned, build, attach, decide, decide_split, exited, joined };
const RequesterPc = enum(u8) { idle, joining, checked_busy, checked_idle };
const StopperPc = enum(u8) { absent, store, swap, take, joining, done };
const StarterPc = enum(u8) { absent, configure, spawn, joining, done };

pub const Mutation = enum { none, split_decide, ignore_wanted, unlocked_request, start_joins_running };

pub const Scenario = struct {
    requesters: u8,
    requests_each: u8,
    stopper: bool,
    starter: bool,
    building_at_start: bool,
    mutation: Mutation = .none,
};

pub const Violation = enum {
    two_workers,
    spawn_after_stop,
    deadlock,
    lost_rescan,
    leaked_thread,
    indexing_mismatch,
    wanted_while_idle,
    thread_limit,
};

const State = struct {
    threads: [thread_count_max]ThreadPc,
    thread_count: u8,
    requester_pc: [requester_count_max]RequesterPc,
    requests_left: [requester_count_max]u8,
    requester_join: [requester_count_max]u8,
    stopper_pc: StopperPc,
    stopper_join: u8,
    starter_pc: StarterPc,
    starter_join: u8,
    holder: u8,
    indexing: bool,
    rescan_wanted: bool,
    stopping: bool,
    cfg_set: bool,
    worker: u8,
    owed: u8,
    split_again: bool,
};

pub const Report = struct {
    states: u32,
    terminals: u32,
    violation: ?Violation,
    trace_len: u32,
};

const actor_count: u8 = thread_count_max + requester_count_max + 2;

fn initial(sc: *const Scenario) State {
    assert(sc.requesters <= requester_count_max);
    var s: State = .{
        .threads = @splat(.unspawned),
        .thread_count = 0,
        .requester_pc = @splat(.idle),
        .requests_left = @splat(0),
        .requester_join = @splat(none),
        .stopper_pc = if (sc.stopper) .store else .absent,
        .stopper_join = none,
        .starter_pc = if (sc.starter) .configure else .absent,
        .starter_join = none,
        .holder = holder_free,
        .indexing = false,
        .rescan_wanted = false,
        .stopping = false,
        .cfg_set = !sc.starter,
        .worker = none,
        .owed = 0,
        .split_again = false,
    };
    for (0..sc.requesters) |r| s.requests_left[r] = sc.requests_each;
    if (sc.building_at_start) {
        s.threads[0] = .build;
        s.thread_count = 1;
        s.worker = 0;
        s.indexing = true;
    }
    assert(s.holder == holder_free);
    return s;
}

fn spawnWorker(s: *State) ?Violation {
    if (s.stopper_pc == .done) return .spawn_after_stop;
    if (s.thread_count >= thread_count_max) return .thread_limit;
    const t = s.thread_count;
    s.threads[t] = .build;
    s.thread_count += 1;
    s.worker = t;
    s.indexing = true;
    assert(s.worker < s.thread_count);
    return null;
}

fn takeHandleOrSpawn(s: *State, holder: u8, join_slot: *u8) ?Violation {
    if (s.worker != none) {
        join_slot.* = s.worker;
        s.worker = none;
        s.holder = holder;
        return null;
    }
    const v = spawnWorker(s);
    s.holder = holder_free;
    return v;
}

const Step = struct { next: State, violation: ?Violation };

fn stepThread(s: *const State, t: u8, sc: *const Scenario) ?Step {
    var n = s.*;
    switch (s.threads[t]) {
        .build => {
            if (!s.stopping) {
                n.owed = 0;
                n.threads[t] = .attach;
            } else n.threads[t] = .decide;
        },
        .attach => {
            if (s.holder != holder_free) return null;
            n.threads[t] = .decide;
        },
        .decide => {
            if (s.holder != holder_free) return null;
            const wanted = if (sc.mutation == .ignore_wanted) false else s.rescan_wanted;
            const again = wanted and !s.stopping;
            n.rescan_wanted = false;
            if (sc.mutation == .split_decide) {
                n.split_again = again;
                n.threads[t] = .decide_split;
                return .{ .next = n, .violation = null };
            }
            if (!again) n.indexing = false;
            n.threads[t] = if (again) .build else .exited;
        },
        .decide_split => {
            if (s.holder != holder_free) return null;
            if (!s.split_again) n.indexing = false;
            n.threads[t] = if (s.split_again) .build else .exited;
            n.split_again = false;
        },
        else => return null,
    }
    return .{ .next = n, .violation = null };
}

fn stepRequester(s: *const State, r: u8, sc: *const Scenario) ?Step {
    var n = s.*;
    const holder: u8 = r + 1;
    switch (s.requester_pc[r]) {
        .idle => {
            if (s.requests_left[r] == 0) return null;
            if (s.holder != holder_free) return null;
            if (sc.mutation == .unlocked_request) {
                n.requester_pc[r] = if (s.indexing) .checked_busy else .checked_idle;
                return .{ .next = n, .violation = null };
            }
            n.requests_left[r] -= 1;
            if (s.stopping or !s.cfg_set) return .{ .next = n, .violation = null };
            n.owed |= @as(u8, 1) << @intCast(r);
            if (s.indexing) {
                n.rescan_wanted = true;
                return .{ .next = n, .violation = null };
            }
            const v = takeHandleOrSpawn(&n, holder, &n.requester_join[r]);
            if (n.holder == holder) n.requester_pc[r] = .joining;
            return .{ .next = n, .violation = v };
        },
        .checked_busy, .checked_idle => return stepRequesterSplit(s, r),
        .joining => {
            const j = s.requester_join[r];
            if (s.threads[j] != .exited) return null;
            n.threads[j] = .joined;
            n.requester_join[r] = none;
            n.requester_pc[r] = .idle;
            const v = spawnWorker(&n);
            n.holder = holder_free;
            return .{ .next = n, .violation = v };
        },
    }
}

fn stepRequesterSplit(s: *const State, r: u8) ?Step {
    if (s.holder != holder_free) return null;
    var n = s.*;
    const holder: u8 = r + 1;
    n.requests_left[r] -= 1;
    n.requester_pc[r] = .idle;
    if (s.stopping or !s.cfg_set) return .{ .next = n, .violation = null };
    n.owed |= @as(u8, 1) << @intCast(r);
    if (s.requester_pc[r] == .checked_busy) {
        n.rescan_wanted = true;
        return .{ .next = n, .violation = null };
    }
    const v = takeHandleOrSpawn(&n, holder, &n.requester_join[r]);
    if (n.holder == holder) n.requester_pc[r] = .joining;
    return .{ .next = n, .violation = v };
}

fn stepStopper(s: *const State) ?Step {
    if (s.starter_pc != .absent and s.starter_pc != .done) return null;
    var n = s.*;
    switch (s.stopper_pc) {
        .store => {
            n.stopping = true;
            n.stopper_pc = .swap;
        },
        .swap => {
            if (s.holder != holder_free) return null;
            n.stopper_pc = .take;
        },
        .take => {
            if (s.holder != holder_free) return null;
            n.stopper_join = s.worker;
            n.worker = none;
            n.stopper_pc = if (s.worker == none) .done else .joining;
        },
        .joining => {
            if (s.threads[s.stopper_join] != .exited) return null;
            n.threads[s.stopper_join] = .joined;
            n.stopper_join = none;
            n.stopper_pc = .done;
        },
        else => return null,
    }
    return .{ .next = n, .violation = null };
}

fn stepStarter(s: *const State, sc: *const Scenario) ?Step {
    var n = s.*;
    switch (s.starter_pc) {
        .configure => {
            if (s.holder != holder_free) return null;
            if (s.indexing) {
                n.starter_pc = .done;
            } else {
                n.cfg_set = true;
                n.starter_pc = .spawn;
            }
        },
        .spawn => {
            if (s.holder != holder_free) return null;
            if (s.indexing and sc.mutation != .start_joins_running) {
                n.starter_pc = .done;
                return .{ .next = n, .violation = null };
            }
            const v = takeHandleOrSpawn(&n, holder_starter, &n.starter_join);
            n.starter_pc = if (n.holder == holder_starter) .joining else .done;
            return .{ .next = n, .violation = v };
        },
        .joining => {
            const j = s.starter_join;
            if (s.threads[j] != .exited) return null;
            n.threads[j] = .joined;
            n.starter_join = none;
            const v = spawnWorker(&n);
            n.holder = holder_free;
            n.starter_pc = .done;
            return .{ .next = n, .violation = v };
        },
        else => return null,
    }
    return .{ .next = n, .violation = null };
}

fn stepActor(s: *const State, actor: u8, sc: *const Scenario) ?Step {
    assert(actor < actor_count);
    if (actor < thread_count_max) return stepThread(s, actor, sc);
    const r = actor - thread_count_max;
    if (r < requester_count_max) {
        if (r >= sc.requesters) return null;
        return stepRequester(s, r, sc);
    }
    if (r == requester_count_max) return stepStopper(s);
    return stepStarter(s, sc);
}

fn running(s: *const State) u8 {
    var count: u8 = 0;
    for (s.threads[0..s.thread_count]) |pc| {
        switch (pc) {
            .build, .attach, .decide, .decide_split => count += 1,
            else => {},
        }
    }
    assert(count <= s.thread_count);
    return count;
}

fn checkState(s: *const State, sc: *const Scenario) ?Violation {
    const live = running(s);
    if (live > 1) return .two_workers;
    if (sc.mutation == .none) {
        if (s.indexing != (live == 1)) return .indexing_mismatch;
        if (s.rescan_wanted and !s.indexing) return .wanted_while_idle;
    }
    return null;
}

fn checkTerminal(s: *const State, sc: *const Scenario) ?Violation {
    for (s.requests_left[0..sc.requesters]) |left| {
        if (left > 0) return .deadlock;
    }
    for (s.requester_pc[0..sc.requesters]) |pc| {
        if (pc != .idle) return .deadlock;
    }
    if (sc.stopper and s.stopper_pc != .done) return .deadlock;
    if (sc.starter and s.starter_pc != .done) return .deadlock;
    if (running(s) > 0) return .deadlock;
    if (!s.stopping and s.owed != 0) return .lost_rescan;
    if (sc.stopper) {
        for (s.threads[0..s.thread_count]) |pc| {
            if (pc != .joined) return .leaked_thread;
        }
    }
    return null;
}

const Explorer = struct {
    states: std.ArrayList(State) = .empty,
    parents: std.ArrayList(u32) = .empty,
    index_of: std.AutoHashMapUnmanaged(State, u32) = .empty,

    fn deinit(e: *Explorer, gpa: std.mem.Allocator) void {
        e.states.deinit(gpa);
        e.parents.deinit(gpa);
        e.index_of.deinit(gpa);
    }

    fn visit(e: *Explorer, gpa: std.mem.Allocator, s: State, parent: u32) !void {
        const gop = try e.index_of.getOrPut(gpa, s);
        if (gop.found_existing) return;
        if (e.states.items.len >= state_count_max) return error.StateBoundExceeded;
        gop.value_ptr.* = @intCast(e.states.items.len);
        try e.states.append(gpa, s);
        try e.parents.append(gpa, parent);
        assert(e.states.items.len == e.parents.items.len);
    }

    fn traceLen(e: *const Explorer, at: u32) u32 {
        var len: u32 = 0;
        var i = at;
        while (i != 0) : (len += 1) {
            assert(len < state_count_max);
            i = e.parents.items[i];
        }
        return len;
    }
};

pub fn explore(gpa: std.mem.Allocator, sc: *const Scenario) !Report {
    var e: Explorer = .{};
    defer e.deinit(gpa);
    try e.visit(gpa, initial(sc), 0);
    var cursor: u32 = 0;
    var terminals: u32 = 0;
    while (cursor < e.states.items.len) : (cursor += 1) {
        assert(cursor < state_count_max);
        const s = e.states.items[cursor];
        if (checkState(&s, sc)) |v| return fail(&e, cursor, terminals, v);
        var enabled = false;
        for (0..actor_count) |a| {
            const st = stepActor(&s, @intCast(a), sc) orelse continue;
            enabled = true;
            if (st.violation) |v| return fail(&e, cursor, terminals, v);
            try e.visit(gpa, st.next, cursor);
        }
        if (enabled) continue;
        terminals += 1;
        if (checkTerminal(&s, sc)) |v| return fail(&e, cursor, terminals, v);
    }
    assert(terminals > 0);
    return .{ .states = @intCast(e.states.items.len), .terminals = terminals, .violation = null, .trace_len = 0 };
}

fn fail(e: *const Explorer, at: u32, terminals: u32, v: Violation) Report {
    return .{ .states = @intCast(e.states.items.len), .terminals = terminals, .violation = v, .trace_len = e.traceLen(at) };
}

fn expectClean(sc: Scenario) !Report {
    const report = try explore(std.testing.allocator, &sc);
    if (report.violation) |v| {
        std.debug.print("\nengine model violation {s} after {d} steps\n", .{ @tagName(v), report.trace_len });
        return error.ModelViolation;
    }
    try std.testing.expect(report.states > 1);
    try std.testing.expect(report.terminals > 0);
    return report;
}

const clean_scenarios = [_]Scenario{
    .{ .requesters = 2, .requests_each = 2, .stopper = false, .starter = false, .building_at_start = false },
    .{ .requesters = 2, .requests_each = 2, .stopper = false, .starter = false, .building_at_start = true },
    .{ .requesters = 3, .requests_each = 1, .stopper = false, .starter = false, .building_at_start = true },
    .{ .requesters = 2, .requests_each = 2, .stopper = true, .starter = false, .building_at_start = true },
    .{ .requesters = 2, .requests_each = 1, .stopper = true, .starter = false, .building_at_start = false },
    .{ .requesters = 3, .requests_each = 2, .stopper = false, .starter = false, .building_at_start = true },
    .{ .requesters = 3, .requests_each = 2, .stopper = true, .starter = false, .building_at_start = true },
    .{ .requesters = 0, .requests_each = 0, .stopper = true, .starter = true, .building_at_start = false },
};

test "invariant: the engine worker model keeps one worker, loses no rescan, and stops cleanly" {
    var total: u32 = 0;
    for (clean_scenarios) |sc| {
        const report = try expectClean(sc);
        total += report.states;
    }
    try std.testing.expect(total > 15_000);
}

fn expectViolation(sc: Scenario, want: Violation) !void {
    const report = try explore(std.testing.allocator, &sc);
    const got = report.violation orelse return error.CheckerMissedMutation;
    try std.testing.expectEqual(want, got);
    try std.testing.expect(report.trace_len > 0);
}

test "invariant: the engine model checker catches a decide section split in two" {
    try expectViolation(.{ .requesters = 1, .requests_each = 1, .stopper = false, .starter = false, .building_at_start = true, .mutation = .split_decide }, .lost_rescan);
}

test "invariant: the engine model checker catches a worker that ignores rescan_wanted" {
    try expectViolation(.{ .requesters = 1, .requests_each = 1, .stopper = false, .starter = false, .building_at_start = true, .mutation = .ignore_wanted }, .lost_rescan);
}

test "invariant: the engine model checker catches requestRescan reading indexing outside the lock" {
    try expectViolation(.{ .requesters = 1, .requests_each = 1, .stopper = false, .starter = false, .building_at_start = true, .mutation = .unlocked_request }, .lost_rescan);
}

pub const finding_start_races_rescan_deadlocks = false;

test "counterexample: startAsync racing requestRescan joins a running worker under the mutex" {
    if (finding_start_races_rescan_deadlocks) return error.SkipZigTest;
    _ = try expectClean(.{ .requesters = 1, .requests_each = 1, .stopper = false, .starter = true, .building_at_start = false });
    _ = try expectClean(.{ .requesters = 2, .requests_each = 2, .stopper = true, .starter = true, .building_at_start = false });
}

test "invariant: the engine model checker catches startAsync joining a running worker" {
    try expectViolation(.{ .requesters = 1, .requests_each = 1, .stopper = false, .starter = true, .building_at_start = false, .mutation = .start_joins_running }, .deadlock);
}
