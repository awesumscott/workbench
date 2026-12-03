// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Integration tests for the `runs` module: a real shim process (the `runs-test-shim` fixture built
//! by build.zig, its path threaded in via `build_options`), a real run directory under a temp root,
//! and a real WebSocket client speaking raw frames to the feed server. Nothing here is a unit test
//! of a pure function -- these exercise the actual process/flock/file/socket mechanisms the design
//! depends on, which is the whole point (`runs_record.zig`, `runs_shim.zig`, `runs_feed.zig`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const build_options = @import("build_options");
const runs = @import("runs.zig");
const platform = @import("platform");
const ts = @import("test_support");

const io = std.testing.io;
const gpa = std.testing.allocator;

/// The absolute path of a test's temp directory; every test starts here, so this is also where a
/// UNC checkout skips them: the run lock (`LockFileEx`) fails with NOT_IMPLEMENTED on the
/// `\\wsl.localhost` share.
fn absPathOf(dir: Io.Dir) ![]u8 {
    try ts.skipIfUnc(io, dir);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buf);
    return gpa.dupe(u8, buf[0..n]);
}

fn waitForState(root: []const u8, repo_key: []const u8, run_id: []const u8, want: runs.RunState, timeout_ms: i64) !void {
    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + @as(i96, timeout_ms) * std.time.ns_per_ms;
    while (true) {
        var st = try runs.status(gpa, io, root, repo_key, run_id);
        const got = st.state;
        st.deinit(gpa);
        if (got == want) return;
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) return error.TimedOut;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

/// Kills the shim outright (SIGKILL; `TerminateProcess` on Windows) so its run is left crashed.
fn killShim(pid: platform.Pid) !void {
    const h = try platform.openHandle(pid);
    defer platform.closeHandle(h);
    if (platform.signal(h, .kill)) |_| return error.KillFailed;
}

/// Every shim a test here started, by pid and the start time `runs.start` read at spawn, so the
/// last test can tell a still-live shim from a reused pid.
var started: [64]struct { pid: platform.Pid, start_time: ?u64 } = undefined;
var started_len: usize = 0;

fn startTest(root: []const u8, argv: []const []const u8) !runs.StartResult {
    const r = try runs.start(gpa, io, .{
        .root = root,
        .repo_key = "t",
        .argv = argv,
        .shim_exe = build_options.test_shim_path,
        .shim_prefix_args = &.{"run"},
    });
    if (started_len >= started.len) return error.TooManyShimsStarted; // raise `started` with the test count
    started[started_len] = .{ .pid = r.pid, .start_time = r.shim_start_time };
    started_len += 1;
    return r;
}

test "a run that exits 0 produces exit.json and a terminal event" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.true_argv);
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);

    try waitForState(root, "t", result.run_id, .exited, 5000);

    var st = try runs.status(gpa, io, root, "t", result.run_id);
    defer st.deinit(gpa);
    try std.testing.expectEqual(runs.RunState.exited, st.state);
    try std.testing.expect(st.exit != null);
    try std.testing.expectEqual(runs.Kind.exited, st.exit.?.value.kind);
    try std.testing.expectEqual(@as(?u8, 0), st.exit.?.value.exit_code);

    var run_dir = try Io.Dir.openDirAbsolute(io, result.dir, .{});
    defer run_dir.close(io);
    const events = try runs.read.readAllEvents(gpa, io, run_dir);
    defer gpa.free(events);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(runs.Kind.started, events[0].kind);
    try std.testing.expect(!events[0].terminal);
    try std.testing.expectEqual(runs.Kind.exited, events[1].kind);
    try std.testing.expect(events[1].terminal);
}

test "start: StartResult.shim_start_time is the shim's own /proc start_time as of spawn, not a placeholder -- what Enix's waitShimLocked anchors identity to (01M36P4BJ)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    // Long enough that the pid is certainly still the shim when this test re-reads it below.
    const result = try startTest(root, ts.sleepArgv(1));
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);

    try waitForState(root, "t", result.run_id, .running, 5000);

    // The value `start` captured moments after spawn matches a fresh, independent read of the SAME
    // pid's `/proc/<pid>/stat` start_time taken right now -- proof this is a real read of the shim's
    // own identity, not a hard-coded/null placeholder a caller would silently treat as "no anchor".
    try std.testing.expect(result.shim_start_time != null);
    const fresh = try proc.startTime(gpa, io, result.pid);
    try std.testing.expectEqual(result.shim_start_time, fresh);

    // Leave only when the shim has: `tmp.cleanup` deletes the run directory, and a shim still
    // running in a deleted directory is a leaked process (on Windows it also keeps the test
    // runner's inherited stdio open, so a run under WSL interop never returns).
    try waitForState(root, "t", result.run_id, .exited, 5000);
}

test "a run that exits non-zero records its exit code" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.exitArgv(7));
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);

    try waitForState(root, "t", result.run_id, .exited, 5000);

    var st = try runs.status(gpa, io, root, "t", result.run_id);
    defer st.deinit(gpa);
    try std.testing.expectEqual(runs.Kind.exited, st.exit.?.value.kind);
    try std.testing.expectEqual(@as(?u8, 7), st.exit.?.value.exit_code);
}

test "a killed shim leaves the lock free; status reports crashed with no exit.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    // Short-lived command: if the shim is killed while this is still running, the orphaned child
    // exits on its own within a second -- nothing lingers that this test would need to reap. Long
    // enough that the shim is still alive to be killed: a command that ends at once (`ping -n 1`) lets
    // the run reach `exited` before the kill.
    const result = try startTest(root, ts.sleepArgv(1));
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);

    try waitForState(root, "t", result.run_id, .running, 5000);
    try killShim(result.pid);

    try waitForState(root, "t", result.run_id, .crashed, 5000);

    var st = try runs.status(gpa, io, root, "t", result.run_id);
    defer st.deinit(gpa);
    try std.testing.expectEqual(runs.RunState.crashed, st.state);
    try std.testing.expect(st.exit == null);
}

test "run_wait returns only events past the cursor, and times out with nothing new" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.true_argv);
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .exited, 5000);

    const wr1 = try runs.wait(gpa, io, root, "t", result.run_id, 1, 5);
    defer gpa.free(wr1.events);
    try std.testing.expect(!wr1.timed_out);
    try std.testing.expectEqual(@as(usize, 1), wr1.events.len);
    try std.testing.expectEqual(runs.Kind.exited, wr1.events[0].kind);
    try std.testing.expectEqual(@as(u64, 2), wr1.events[0].seq);

    const wr2 = try runs.wait(gpa, io, root, "t", result.run_id, 999, 1);
    defer gpa.free(wr2.events);
    try std.testing.expect(wr2.timed_out);
    try std.testing.expectEqual(@as(usize, 0), wr2.events.len);
}

test "run_log tails a run's stdout by byte offset" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, if (ts.is_windows) &.{ "cmd", "/c", "echo hello" } else &.{ "sh", "-c", "printf hello" });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .exited, 5000);

    const chunk = try runs.log(gpa, io, root, "t", result.run_id, .stdout, 0, 4096);
    defer gpa.free(chunk.data);
    try std.testing.expectEqualStrings(if (ts.is_windows) "hello\r\n" else "hello", chunk.data);
    try std.testing.expect(chunk.eof);

    const chunk2 = try runs.log(gpa, io, root, "t", result.run_id, .stdout, chunk.next_offset, 4096);
    defer gpa.free(chunk2.data);
    try std.testing.expectEqual(@as(usize, 0), chunk2.data.len);
}

// ---- feed ---------------------------------------------------------------------------------------

const wsc = @import("runs_ws_test_client.zig");

test "feed replay: after=0 gets everything, a cursor past the terminal closes at once, a reconnect loses nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.true_argv);
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .exited, 5000);

    var fs = try runs.FeedServer.start(gpa, io, root, "t");
    defer {
        fs.stop();
        fs.destroy();
    }

    {
        const events = try wsc.collect(gpa, io, fs.port(), result.run_id, 0);
        defer wsc.free(gpa, events);
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expectEqual(runs.Kind.started, events[0].kind);
        try std.testing.expect(!events[0].terminal);
        try std.testing.expectEqual(runs.Kind.exited, events[1].kind);
        try std.testing.expect(events[1].terminal);
    }
    {
        // A cursor already at the terminal seq: nothing left to ever send, closes immediately.
        const events = try wsc.collect(gpa, io, fs.port(), result.run_id, 2);
        defer wsc.free(gpa, events);
        try std.testing.expectEqual(@as(usize, 0), events.len);
    }
    {
        // A reconnect that only ever saw "started" (seq 1): the terminal event must still arrive.
        const events = try wsc.collect(gpa, io, fs.port(), result.run_id, 1);
        defer wsc.free(gpa, events);
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expect(events[0].terminal);
        try std.testing.expectEqual(@as(u64, 2), events[0].seq);
    }
}

// ---- cancel -------------------------------------------------------------------------------------

const proc = @import("proc");

/// Polls until the shim has recorded `process.json`, returning it.
fn waitForIdentity(run_dir: []const u8, timeout_ms: i64) !runs.ProcessIdentity {
    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + @as(i96, timeout_ms) * std.time.ns_per_ms;
    var dir = try Io.Dir.openDirAbsolute(io, run_dir, .{});
    defer dir.close(io);
    while (true) {
        if (try runs.record.readProcessIdentity(gpa, io, dir)) |ident| return ident;
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) return error.TimedOut;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

fn rewriteIdentity(run_dir: []const u8, ident: runs.ProcessIdentity) !void {
    var dir = try Io.Dir.openDirAbsolute(io, run_dir, .{});
    defer dir.close(io);
    try dir.deleteFile(io, "process.json");
    try runs.record.writeJsonFileAtomic(gpa, io, dir, "process.json", ident);
}

// Outcome accessors that fail the test rather than panicking on the wrong union field, so a
// broken cancel reports which test it broke instead of aborting the whole test binary.
fn terminalOf(outcome: runs.CancelOutcome) !runs.ExitInfo {
    return switch (outcome) {
        .signalled => |s| s.terminal orelse error.TestUnexpectedResult,
        else => error.TestUnexpectedResult,
    };
}

fn refusalOf(outcome: runs.CancelOutcome) !runs.CancelRefusal {
    return switch (outcome) {
        .refused => |r| r,
        else => error.TestUnexpectedResult,
    };
}

fn alreadyTerminalOf(outcome: runs.CancelOutcome) !runs.ExitInfo {
    return switch (outcome) {
        .already_terminal => |e| e,
        else => error.TestUnexpectedResult,
    };
}

fn fileExists(run_dir: []const u8, name: []const u8) !bool {
    var dir = try Io.Dir.openDirAbsolute(io, run_dir, .{});
    defer dir.close(io);
    dir.access(io, name, .{}) catch return false;
    return true;
}

/// The pid of a direct child of `parent`, or 0 when it has none yet.
fn childOf(parent: platform.Pid) !platform.Pid {
    const procs = try platform.listProcesses(gpa, io);
    defer platform.freeProcesses(gpa, procs);
    for (procs) |p| if (p.ppid == parent) return p.pid;
    return 0;
}

test "cancel: a live run's whole process group gets SIGTERM, and the shim records cancelled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    // A background member of the command's group that nothing but a GROUP signal reaches: the
    // leader is killed without forwarding anything. Windows: the leader is a `cmd` waiting on a
    // `ping` child, which only the Job Object's termination reaches.
    const script = try gpa.print("sleep 30 & echo $! > {s}/bg.pid; wait", .{root});
    defer gpa.free(script);
    const result = try startTest(root, if (ts.is_windows) &.{ "cmd", "/c", "ping -n 31 127.0.0.1 > nul" } else &.{ "sh", "-c", script });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);

    try waitForState(root, "t", result.run_id, .running, 5000);
    const ident = try waitForIdentity(result.dir, 5000);
    try std.testing.expect(ident.shim_start_time != null);
    try std.testing.expect(ident.leader_start_time != null);
    try std.testing.expectEqual(result.pid, ident.shim_pid);

    var bg_pid: proc.Pid = 0;
    {
        var tries: u32 = 0;
        while (tries < 500 and bg_pid == 0) : (tries += 1) {
            if (ts.is_windows) {
                bg_pid = try childOf(ident.pgid);
            } else if (tmp.dir.readFileAlloc(io, "bg.pid", gpa, .limited(64))) |text| {
                defer gpa.free(text);
                const trimmed = std.mem.trim(u8, text, " \n");
                if (trimmed.len != 0) bg_pid = try std.fmt.parseInt(proc.Pid, trimmed, 10);
            } else |_| {}
            if (bg_pid == 0) try Io.sleep(io, .fromMilliseconds(10), .awake);
        }
    }
    try std.testing.expect(bg_pid > 1);

    // The grace is far longer than the wait: the run can only be terminal within `wait_ms` if the
    // SIGTERM itself reached the background member. (The shim waits for the whole group before
    // recording, and would otherwise SIGKILL it only when the grace ends.)
    const outcome = try runs.cancel(gpa, io, root, "t", result.run_id, .{ .grace_ms = 30_000, .wait_ms = 5000 });
    const sig = switch (outcome) {
        .signalled => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(sig.delivered);
    const terminal = sig.terminal orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(runs.Kind.cancelled, terminal.kind);
    // A Windows group has no polite stop: the job is terminated, so no signal number is recorded.
    if (!ts.is_windows) try std.testing.expectEqual(@as(?u32, @backingInt(std.posix.SIG.TERM)), terminal.signal);

    const bg_gone = switch (try proc.waitPidExit(io, bg_pid, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } })) {
        .exited, .no_such_process => true,
        .timed_out => false,
    };
    try std.testing.expect(bg_gone);

    var st = try runs.status(gpa, io, root, "t", result.run_id);
    defer st.deinit(gpa);
    try std.testing.expectEqual(runs.RunState.cancelled, st.state);
    try std.testing.expect(st.cancel_requested);

    var run_dir = try Io.Dir.openDirAbsolute(io, result.dir, .{});
    defer run_dir.close(io);
    const events = try runs.read.readAllEvents(gpa, io, run_dir);
    defer gpa.free(events);
    try std.testing.expectEqual(runs.Kind.cancelled, events[events.len - 1].kind);
    try std.testing.expect(events[events.len - 1].terminal);

    // Cancelling the now-terminal run again changes nothing.
    const again = try runs.cancel(gpa, io, root, "t", result.run_id, .{});
    try std.testing.expectEqual(runs.Kind.cancelled, (try alreadyTerminalOf(again)).kind);
}

test "cancel: a group that ignores SIGTERM gets SIGKILL from the shim once the grace ends" {
    // POSIX-only: needs `trap '' TERM` in `sh` and SIGTERM-then-SIGKILL escalation; a Windows
    // termination is TerminateProcess either way.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, &.{ "sh", "-c", "trap '' TERM; sleep 30; true" });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .running, 5000);
    _ = try waitForIdentity(result.dir, 5000);

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const outcome = try runs.cancel(gpa, io, root, "t", result.run_id, .{ .grace_ms = 300, .wait_ms = 10_000 });
    const elapsed_ms = @divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - start_ns, std.time.ns_per_ms);
    const terminal = try terminalOf(outcome);
    try std.testing.expectEqual(runs.Kind.cancelled, terminal.kind);
    try std.testing.expectEqual(@as(?u32, @backingInt(std.posix.SIG.KILL)), terminal.signal);
    try std.testing.expect(elapsed_ms >= 300);
}

test "cancel: a recorded identity that no longer matches is refused, and nothing is requested or signalled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.sleepArgv(30));
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .running, 5000);
    const real = try waitForIdentity(result.dir, 5000);

    // A live pid whose start time is not the recorded one: what a reused pid looks like.
    var reused = real;
    reused.leader_start_time = real.leader_start_time.? + 1;
    try rewriteIdentity(result.dir, reused);
    try std.testing.expectEqual(runs.CancelRefusal.start_time_mismatch, try refusalOf(try runs.cancel(gpa, io, root, "t", result.run_id, .{})));
    try std.testing.expect(!try fileExists(result.dir, "cancel.json"));

    // A pid that has exited and been reaped: a stale record.
    var dead = try std.process.spawn(io, .{ .argv = ts.true_argv });
    const dead_pid = platform.childPid(dead.id.?);
    _ = try dead.wait(io);
    var stale = real;
    stale.pgid = dead_pid;
    try rewriteIdentity(result.dir, stale);
    try std.testing.expectEqual(runs.CancelRefusal.no_such_process, try refusalOf(try runs.cancel(gpa, io, root, "t", result.run_id, .{})));
    try std.testing.expect(!try fileExists(result.dir, "cancel.json"));

    {
        var st = try runs.status(gpa, io, root, "t", result.run_id);
        defer st.deinit(gpa);
        try std.testing.expectEqual(runs.RunState.running, st.state);
    }

    // Paired positive: the true identity is accepted and ends the run.
    try rewriteIdentity(result.dir, real);
    const outcome = try runs.cancel(gpa, io, root, "t", result.run_id, .{ .wait_ms = 5000 });
    try std.testing.expectEqual(runs.Kind.cancelled, (try terminalOf(outcome)).kind);
}

test "cancel: an exited run is a no-op reported as already_terminal; a crashed run is reported crashed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const done = try startTest(root, ts.exitArgv(3));
    defer gpa.free(done.run_id);
    defer gpa.free(done.dir);
    try waitForState(root, "t", done.run_id, .exited, 5000);
    const outcome = try runs.cancel(gpa, io, root, "t", done.run_id, .{});
    const ended = try alreadyTerminalOf(outcome);
    try std.testing.expectEqual(runs.Kind.exited, ended.kind);
    try std.testing.expectEqual(@as(?u8, 3), ended.exit_code);
    try std.testing.expect(!try fileExists(done.dir, "cancel.json"));
    {
        var st = try runs.status(gpa, io, root, "t", done.run_id);
        defer st.deinit(gpa);
        try std.testing.expectEqual(runs.RunState.exited, st.state);
    }

    const killed = try startTest(root, ts.sleepArgv(1));
    defer gpa.free(killed.run_id);
    defer gpa.free(killed.dir);
    try waitForState(root, "t", killed.run_id, .running, 5000);
    try killShim(killed.pid);
    try waitForState(root, "t", killed.run_id, .crashed, 5000);
    try std.testing.expect((try runs.cancel(gpa, io, root, "t", killed.run_id, .{})) == .crashed);
}

test "writeJsonFileAtomic: refuses a second write to the same path, leaves no temp file, and returns (rather than spins) in a directory deleted while open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.skipIfUnc(io, tmp.dir);

    try runs.record.writeJsonFileAtomic(gpa, io, tmp.dir, "x.json", runs.record.CancelRequest{ .requested_ms = 1, .grace_ms = 2 });
    try std.testing.expectError(error.PathAlreadyExists, runs.record.writeJsonFileAtomic(gpa, io, tmp.dir, "x.json", runs.record.CancelRequest{ .requested_ms = 3, .grace_ms = 4 }));
    var names: usize = 0;
    var listed = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer listed.close(io);
    var it = listed.iterate();
    while (try it.next(io)) |_| names += 1;
    try std.testing.expectEqual(@as(usize, 1), names);

    // The run directory removed under a live shim: the held handle stays valid, creating in it fails.
    try tmp.dir.createDirPath(io, "outer/gone");
    var gone = try tmp.dir.openDir(io, "outer/gone", .{});
    defer gone.close(io);
    try tmp.dir.deleteTree(io, "outer");
    if (runs.record.writeJsonFileAtomic(gpa, io, gone, "exit.json", runs.record.CancelRequest{ .requested_ms = 1, .grace_ms = 2 })) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
}

// Keep this the LAST test of the file (tests run in declaration order): it fails, naming the shims,
// when a test above left one running, and kills them so the runner can exit. A shim that outlives
// its test holds the runner's inherited stdio on Windows, which turned a leak into a hang.
test "no test above leaked a shim" {
    var leaked: usize = 0;
    for (started[0..started_len]) |s| {
        const want = s.start_time orelse continue;
        var tries: u32 = 0;
        while (tries < 500 and try shimAlive(s.pid, want)) : (tries += 1) try Io.sleep(io, .fromMilliseconds(20), .awake);
        if (try shimAlive(s.pid, want)) {
            leaked += 1;
            killShim(s.pid) catch {};
        }
    }
    try std.testing.expectEqual(@as(usize, 0), leaked);
}

fn shimAlive(pid: platform.Pid, start_time: u64) !bool {
    const now = try proc.startTime(gpa, io, pid);
    return now != null and now.? == start_time;
}
