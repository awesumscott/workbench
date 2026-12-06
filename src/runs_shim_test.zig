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
        const got = std.meta.activeTag(st.state);
        st.deinit(gpa);
        if (got == want) return;
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) return error.TimedOut;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

/// Kills the shim outright (SIGKILL; `TerminateProcess` on Windows) so its run is left crashed.
fn killShim(pid: platform.Pid) !void {
    const h = try platform.openHandle(pid, .signal);
    defer platform.closeHandle(h);
    if (platform.signal(h, .kill)) |_| return error.KillFailed;
}

/// Every shim a test here started, by pid and the start time `runs.start` read at spawn, so the
/// last test can tell a still-live shim from a reused pid.
var started: [64]struct { pid: platform.Pid, start_time: ?u64 } = undefined;
var started_len: usize = 0;

fn startTest(root: []const u8, argv: []const []const u8) !runs.StartResult {
    return startShim(root, argv, build_options.test_shim_path, &.{"run"});
}

fn startShim(root: []const u8, argv: []const []const u8, shim_exe: []const u8, shim_prefix_args: []const []const u8) !runs.StartResult {
    const r = try runs.start(gpa, io, .{
        .root = root,
        .repo_key = "t",
        .argv = argv,
        .shim_exe = shim_exe,
        .shim_prefix_args = shim_prefix_args,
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
    try std.testing.expectEqual(runs.Kind.exited, st.state.exited.kind);
    try std.testing.expectEqual(@as(?u8, 0), st.state.exited.exit_code);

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
    try std.testing.expectEqual(runs.Kind.exited, st.state.exited.kind);
    try std.testing.expectEqual(@as(?u8, 7), st.state.exited.exit_code);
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
    try std.testing.expectEqual(runs.RunState.crashed, std.meta.activeTag(st.state));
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

test "a spawn failure records its exit kind and a terminal event" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, &.{"/nonexistent/workbench-runs-test-command"});
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .exited, 5000);

    var st = try runs.status(gpa, io, root, "t", result.run_id);
    defer st.deinit(gpa);
    try std.testing.expectEqual(runs.Kind.spawn_failed, st.state.exited.kind);

    var run_dir = try Io.Dir.openDirAbsolute(io, result.dir, .{});
    defer run_dir.close(io);
    const events = try runs.read.readAllEvents(gpa, io, run_dir);
    defer gpa.free(events);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(runs.Kind.started, events[0].kind);
    try std.testing.expectEqual(runs.Kind.spawn_failed, events[1].kind);
    try std.testing.expect(events[1].terminal);
}

test "start: a shim that cannot be spawned leaves no run directory behind" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    try std.testing.expect(std.meta.isError(runs.start(gpa, io, .{
        .root = root,
        .repo_key = "t",
        .argv = ts.true_argv,
        .shim_exe = "/nonexistent/workbench-runs-test-shim",
    })));
    // Nothing for `list` to show as crashed for ever.
    const listed = try runs.list(gpa, io, root, "t");
    defer gpa.free(listed);
    try std.testing.expectEqual(@as(usize, 0), listed.len);

    // An env entry the environment cannot carry is refused before anything is created.
    try std.testing.expectError(error.InvalidEnvName, runs.start(gpa, io, .{
        .root = root,
        .repo_key = "t",
        .argv = ts.true_argv,
        .env = &.{.{ .name = "A=B", .value = "x" }},
        .shim_exe = build_options.test_shim_path,
        .shim_prefix_args = &.{"run"},
    }));
    const listed2 = try runs.list(gpa, io, root, "t");
    defer gpa.free(listed2);
    try std.testing.expectEqual(@as(usize, 0), listed2.len);
}

test "a run id is one path segment: status, log, wait and cancel refuse anything else" {
    for ([_][]const u8{ "", "..", ".", "a/b", "a\\b", "../x", "x..y", "a\x00b" }) |bad| {
        try std.testing.expect(!runs.record.validRunId(bad));
        try std.testing.expectError(error.InvalidRunId, runs.status(gpa, io, "/nonexistent", "t", bad));
        try std.testing.expectError(error.InvalidRunId, runs.log(gpa, io, "/nonexistent", "t", bad, .stdout, 0, 1));
        try std.testing.expectError(error.InvalidRunId, runs.wait(gpa, io, "/nonexistent", "t", bad, 0, 0));
        try std.testing.expectError(error.InvalidRunId, runs.cancel(gpa, io, "/nonexistent", "t", bad, .{}));
    }
    try std.testing.expect(runs.record.validRunId("1700000000123-0a1b2c3d"));
}

test "a torn last event line is not an event: readers return the complete ones and status neither errors nor leaks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "t/r1");
    var dir = try tmp.dir.openDir(io, "t/r1", .{});
    defer dir.close(io);
    try runs.record.writeRunRecord(gpa, io, dir, .{ .repo_key = "t", .argv = &.{"x"}, .created_ms = 1 });
    try dir.writeFile(io, .{ .sub_path = "events.jsonl", .data =
        \\{"seq":1,"ts_ms":5,"kind":"started","terminal":false,"exit_code":null,"signal":null}
        \\{"seq":2,"ts_ms":6,"kind":"exited","terminal":true,"exit_code":0,"signal":null}
        \\{"seq":3,"ts_ms":7,"ki
    });

    const events = try runs.read.readAllEvents(gpa, io, dir);
    defer gpa.free(events);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(@as(u64, 2), events[1].seq);

    var st = try runs.status(gpa, io, root, "t", "r1");
    defer st.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 2), st.last_seq);
    // No lock, no exit.json, no spawned.json: nothing ever started it.
    try std.testing.expectEqual(runs.RunState.crashed, std.meta.activeTag(st.state));

    const wr = try runs.wait(gpa, io, root, "t", "r1", 1, 1);
    defer gpa.free(wr.events);
    try std.testing.expectEqual(@as(usize, 1), wr.events.len);
}

test "a run is .starting, not crashed, between start returning and the shim's lock; cancel then says not_started" {
    // The delay needs `sh`: it holds the shim back by a second, then execs it as the same process.
    if (ts.is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startShim(root, ts.true_argv, "sh", &.{ "-c", "sleep 1; exec \"$0\" run \"$1\"", build_options.test_shim_path });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);

    {
        var st = try runs.status(gpa, io, root, "t", result.run_id);
        defer st.deinit(gpa);
        try std.testing.expectEqual(runs.RunState.starting, std.meta.activeTag(st.state));
    }
    const listed = try runs.list(gpa, io, root, "t");
    defer {
        for (listed) |r| gpa.free(r.run_id);
        gpa.free(listed);
    }
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(runs.RunState.starting, listed[0].state);
    try std.testing.expect((try runs.cancel(gpa, io, root, "t", result.run_id, .{})) == .not_started);
    try std.testing.expect(!try fileExists(result.dir, "cancel.json"));

    // The run proceeds normally once the shim is up.
    try waitForState(root, "t", result.run_id, .exited, 10_000);
}

test "a shim that dies before it locks reads crashed, not starting" {
    if (ts.is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startShim(root, ts.true_argv, "sh", &.{ "-c", "sleep 30", "x" });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    {
        var st = try runs.status(gpa, io, root, "t", result.run_id);
        defer st.deinit(gpa);
        try std.testing.expectEqual(runs.RunState.starting, std.meta.activeTag(st.state));
    }
    try killShim(result.pid);
    try waitForState(root, "t", result.run_id, .crashed, 5000);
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
    defer fs.deinit();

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

test "feed: a run whose shim died with no exit closes with 1011, and a URL naming another repo's run is not served" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.sleepArgv(1));
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .running, 5000);
    try killShim(result.pid);
    try waitForState(root, "t", result.run_id, .crashed, 5000);

    var fs = try runs.FeedServer.start(gpa, io, root, "t");
    defer fs.deinit();

    const got = try wsc.collectClose(gpa, io, fs.port(), result.run_id, 0);
    defer wsc.free(gpa, got.events);
    try std.testing.expectEqual(@as(usize, 1), got.events.len);
    try std.testing.expectEqual(runs.Kind.started, got.events[0].kind);
    try std.testing.expectEqual(@as(?u16, 1011), got.close_code);

    // The run id is joined into a path: `../t/<id>` from another repo key would reach this run, and
    // `<root>/other` must exist for that path to resolve at all, or the test proves nothing.
    try tmp.dir.createDirPath(io, "other");
    var other = try runs.FeedServer.start(gpa, io, root, "other");
    defer other.deinit();
    const via = try std.fmt.allocPrint(gpa, "../t/{s}", .{result.run_id});
    defer gpa.free(via);
    const refused = try wsc.collectClose(gpa, io, other.port(), via, 0);
    defer wsc.free(gpa, refused.events);
    try std.testing.expectEqual(@as(usize, 0), refused.events.len);
    try std.testing.expectEqual(@as(?u16, null), refused.close_code);
}

test "feed: a client that disconnects from a live run ends its connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.sleepArgv(3));
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .running, 5000);

    var fs = try runs.FeedServer.start(gpa, io, root, "t");
    defer fs.deinit();

    {
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", fs.port());
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var send_buf: [512]u8 = undefined;
        var w = stream.writer(io, &send_buf);
        const path = try std.fmt.allocPrint(gpa, "GET /runs/{s}/feed?after=0 HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", .{result.run_id});
        defer gpa.free(path);
        try w.interface.writeAll(path);
        try w.interface.flush();
        var tries: u32 = 0;
        while (fs.openConnections() == 0 and tries < 200) : (tries += 1) try Io.sleep(io, .fromMilliseconds(10), .awake);
        try std.testing.expectEqual(@as(u32, 1), fs.openConnections());
    }
    // The client is gone and the run is still going: the connection must not wait for the run.
    var tries: u32 = 0;
    while (fs.openConnections() != 0 and tries < 100) : (tries += 1) try Io.sleep(io, .fromMilliseconds(20), .awake);
    try std.testing.expectEqual(@as(u32, 0), fs.openConnections());
    try waitForState(root, "t", result.run_id, .exited, 10_000);
}

// A SMOKE test, not a reproduction: the accept/cancel race it guards (a connection accepted between
// the group's cancel and the free) has no hook to hold it open, so this only makes the interleaving
// likely across 20 rounds. A regression shows as a crash or a leak report, not on every run.
test "feed: smoke -- deinit while clients are connecting frees everything and awaits every task" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.true_argv);
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .exited, 5000);

    const Client = struct {
        fn run(port: u16, run_id: []const u8, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                const evs = wsc.collect(gpa, io, port, run_id, 0) catch continue;
                wsc.free(gpa, evs);
            }
        }
    };
    var round: u32 = 0;
    while (round < 20) : (round += 1) {
        var fs = try runs.FeedServer.start(gpa, io, root, "t");
        var stop: std.atomic.Value(bool) = .init(false);
        const t = try std.Thread.spawn(.{}, Client.run, .{ fs.port(), result.run_id, &stop });
        try Io.sleep(io, .fromMilliseconds(5), .awake);
        fs.deinit();
        stop.store(true, .release);
        t.join();
    }
}

test "feed: a run with exit.json and no terminal event closes with 1011 rather than polling for one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "t/r1");
    var dir = try tmp.dir.openDir(io, "t/r1", .{});
    defer dir.close(io);
    try runs.record.writeRunRecord(gpa, io, dir, .{ .repo_key = "t", .argv = &.{"x"}, .created_ms = 1 });
    try dir.writeFile(io, .{ .sub_path = "events.jsonl", .data =
        \\{"seq":1,"ts_ms":5,"kind":"started","terminal":false,"exit_code":null,"signal":null}
        \\
    });
    // The shim's terminal append failed and was cut back: it says so and the run is over.
    try runs.record.writeJsonFileAtomic(gpa, io, dir, "exit.json", runs.ExitInfo{ .kind = .exited, .exit_code = 0, .finished_ms = 6, .events_incomplete = true });

    var fs = try runs.FeedServer.start(gpa, io, root, "t");
    defer fs.deinit();
    const got = try wsc.collectClose(gpa, io, fs.port(), "r1", 0);
    defer wsc.free(gpa, got.events);
    try std.testing.expectEqual(@as(usize, 1), got.events.len);
    try std.testing.expectEqual(@as(?u16, 1011), got.close_code);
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
    try std.testing.expectEqual(runs.RunState.cancelled, std.meta.activeTag(st.state));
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

test "announce: a shim whose stdin ends without the go-byte launches nothing and ends the run as not_announced" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);
    const marker = try Io.Dir.path.join(gpa, &.{ root, "marker" });
    defer gpa.free(marker);
    const touch = try gpa.print(if (ts.is_windows) "echo x > {s}" else "touch {s}", .{marker});
    defer gpa.free(touch);

    try tmp.dir.createDirPath(io, "t/r1");
    var dir = try tmp.dir.openDir(io, "t/r1", .{});
    defer dir.close(io);
    const argv: []const []const u8 = if (ts.is_windows) &.{ "cmd", "/c", touch } else &.{ "sh", "-c", touch };
    try runs.record.writeRunRecord(gpa, io, dir, .{ .repo_key = "t", .argv = argv, .created_ms = 1 });

    // The shim's stdin: a file that ends at once, as a pipe does when `start` closed it without the go-byte.
    try tmp.dir.writeFile(io, .{ .sub_path = "eof", .data = "" });
    var eof = try tmp.dir.openFile(io, "eof", .{});
    defer eof.close(io);
    const dir_path = try absPathOf(dir);
    defer gpa.free(dir_path);
    try std.testing.expectError(error.NotAnnounced, runs.shim.runMainWith(gpa, io, dir_path, eof));
    const exit_info = (try runs.record.readExitInfo(gpa, io, dir)).?;
    try std.testing.expectEqual(runs.Kind.not_announced, exit_info.kind);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "marker", .{}));
}

test "announce: a start whose spawned.json cannot be written never lets the command run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);
    const marker = try Io.Dir.path.join(gpa, &.{ root, "marker" });
    defer gpa.free(marker);
    const touch = try gpa.print(if (ts.is_windows) "echo x > {s}" else "touch {s}", .{marker});
    defer gpa.free(touch);

    runs.record.test_fail_spawned_write = true;
    defer runs.record.test_fail_spawned_write = false;
    try std.testing.expectError(error.InjectedFault, runs.start(gpa, io, .{
        .root = root,
        .repo_key = "t",
        .argv = if (ts.is_windows) &.{ "cmd", "/c", touch } else &.{ "sh", "-c", touch },
        .shim_exe = build_options.test_shim_path,
        .shim_prefix_args = &.{"run"},
    }));
    // Long enough for an unordered shim to have launched the command.
    try Io.sleep(io, .fromMilliseconds(500), .awake);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "marker", .{}));
}

test "cancel: a cancel.json that cannot be parsed uses the default grace and says so in exit.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, if (ts.is_windows) &.{ "cmd", "/c", "ping -n 31 127.0.0.1 > nul" } else &.{ "sh", "-c", "sleep 30" });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .running, 5000);
    _ = try waitForIdentity(result.dir, 5000);

    var run_dir = try Io.Dir.openDirAbsolute(io, result.dir, .{});
    defer run_dir.close(io);
    try run_dir.writeFile(io, .{ .sub_path = "cancel.json", .data = "this is not json" });

    var tries: u32 = 0;
    // The command outlives the cancel, so the shim applies the default grace (10 s) and then ends it.
    while (tries < 600) : (tries += 1) {
        if (try runs.record.readExitInfo(gpa, io, run_dir)) |exit_info| {
            try std.testing.expectEqual(runs.Kind.cancelled, exit_info.kind);
            try std.testing.expect(exit_info.cancel_request_unreadable);
            return;
        }
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.TestUnexpectedResult;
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
        try std.testing.expectEqual(runs.RunState.running, std.meta.activeTag(st.state));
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
        try std.testing.expectEqual(runs.RunState.exited, std.meta.activeTag(st.state));
    }

    const killed = try startTest(root, ts.sleepArgv(1));
    defer gpa.free(killed.run_id);
    defer gpa.free(killed.dir);
    try waitForState(root, "t", killed.run_id, .running, 5000);
    try killShim(killed.pid);
    try waitForState(root, "t", killed.run_id, .crashed, 5000);
    try std.testing.expect((try runs.cancel(gpa, io, root, "t", killed.run_id, .{})) == .crashed);
}

test "cancel: a leader that dies of SIGTERM does not spare a group member that ignores it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const script = try gpa.print("(trap '' TERM; sleep 30) & echo $! > {s}/bg.pid; wait", .{root});
    defer gpa.free(script);
    const result = try startTest(root, &.{ "sh", "-c", script });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .running, 5000);
    _ = try waitForIdentity(result.dir, 5000);

    var bg_pid: proc.Pid = 0;
    var tries: u32 = 0;
    while (tries < 500 and bg_pid == 0) : (tries += 1) {
        if (tmp.dir.readFileAlloc(io, "bg.pid", gpa, .limited(64))) |text| {
            defer gpa.free(text);
            const trimmed = std.mem.trim(u8, text, " \n");
            if (trimmed.len != 0) bg_pid = try std.fmt.parseInt(proc.Pid, trimmed, 10);
        } else |_| {}
        if (bg_pid == 0) try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(bg_pid > 1);
    // The member has to have installed its ignore before the TERM, or this proves nothing.
    try Io.sleep(io, .fromMilliseconds(100), .awake);

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const outcome = try runs.cancel(gpa, io, root, "t", result.run_id, .{ .grace_ms = 300, .wait_ms = 10_000 });
    const elapsed_ms = @divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - start_ns, std.time.ns_per_ms);
    try std.testing.expectEqual(runs.Kind.cancelled, (try terminalOf(outcome)).kind);
    // The shim held the terminal record back for the grace, then SIGKILLed the member.
    try std.testing.expect(elapsed_ms >= 300);
    const bg_gone = switch (try proc.waitPidExit(io, bg_pid, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } })) {
        .exited, .no_such_process => true,
        .timed_out => false,
    };
    if (!bg_gone) {
        // Do not leave it running for 30 s.
        const h = try platform.openHandle(bg_pid, .signal);
        defer platform.closeHandle(h);
        _ = platform.signal(h, .kill);
    }
    try std.testing.expect(bg_gone);
}

test "cancel: already_requested, own_process_group and identity_unrecorded are refused with nothing signalled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, ts.sleepArgv(30));
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .running, 5000);
    const real = try waitForIdentity(result.dir, 5000);

    var no_leader = real;
    no_leader.leader_start_time = null;
    try rewriteIdentity(result.dir, no_leader);
    try std.testing.expectEqual(runs.CancelRefusal.identity_unrecorded, try refusalOf(try runs.cancel(gpa, io, root, "t", result.run_id, .{})));
    var no_shim = real;
    no_shim.shim_start_time = null;
    try rewriteIdentity(result.dir, no_shim);
    try std.testing.expectEqual(runs.CancelRefusal.identity_unrecorded, try refusalOf(try runs.cancel(gpa, io, root, "t", result.run_id, .{})));

    if (builtin.os.tag == .linux) {
        // The caller's own group: signalling it would signal the caller. Its id is field 5 of
        // /proc/self/stat (after the parenthesised name, which may itself hold spaces).
        // (procfs reports size 0, so `readFileAlloc` would return nothing.)
        var stat_file = try Io.Dir.openFileAbsolute(io, "/proc/self/stat", .{});
        defer stat_file.close(io);
        var stat_buf: [1024]u8 = undefined;
        const stat = stat_buf[0..try stat_file.readPositionalAll(io, &stat_buf, 0)];
        var fields = std.mem.tokenizeScalar(u8, stat[std.mem.findScalarLast(u8, stat, ')').? + 1 ..], ' ');
        _ = fields.next(); // state
        _ = fields.next(); // ppid
        var own = real;
        own.pgid = try std.fmt.parseInt(i32, fields.next().?, 10);
        try std.testing.expect(platform.ownGroupIs(own.pgid));
        try rewriteIdentity(result.dir, own);
        try std.testing.expectEqual(runs.CancelRefusal.own_process_group, try refusalOf(try runs.cancel(gpa, io, root, "t", result.run_id, .{})));
    }
    try std.testing.expect(!try fileExists(result.dir, "cancel.json"));
    try rewriteIdentity(result.dir, real);

    // A request already on disk wins over everything after the status read.
    {
        var run_dir = try Io.Dir.openDirAbsolute(io, result.dir, .{});
        defer run_dir.close(io);
        try runs.record.writeJsonFileAtomic(gpa, io, run_dir, "cancel.json", runs.CancelRequest{ .requested_ms = 1, .grace_ms = 200 });
    }
    try std.testing.expect((try runs.cancel(gpa, io, root, "t", result.run_id, .{})) == .already_requested);
    // The shim saw the file and ends the run on its own account.
    try waitForState(root, "t", result.run_id, .cancelled, 10_000);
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
