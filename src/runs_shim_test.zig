// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Integration tests for the `runs` module: a real shim process (the `runs-test-shim` fixture built
//! by build.zig, its path threaded in via `build_options`), a real run directory under a temp root,
//! and a real WebSocket client speaking raw frames to the feed server. Nothing here is a unit test
//! of a pure function -- these exercise the actual process/flock/file/socket mechanisms the design
//! depends on, which is the whole point (`runs_record.zig`, `runs_shim.zig`, `runs_feed.zig`).

const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const runs = @import("runs.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

fn absPathOf(dir: Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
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

fn startTest(root: []const u8, argv: []const []const u8) !runs.StartResult {
    return runs.start(gpa, io, .{
        .root = root,
        .repo_key = "t",
        .argv = argv,
        .shim_exe = build_options.test_shim_path,
        .shim_prefix_args = &.{"run"},
    });
}

test "a run that exits 0 produces exit.json and a terminal event" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, &.{"true"});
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

test "a run that exits non-zero records its exit code" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try absPathOf(tmp.dir);
    defer gpa.free(root);

    const result = try startTest(root, &.{ "sh", "-c", "exit 7" });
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
    // exits on its own within milliseconds -- nothing lingers that this test would need to reap.
    const result = try startTest(root, &.{ "sleep", "0.05" });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);

    try waitForState(root, "t", result.run_id, .running, 5000);
    try std.posix.kill(result.pid, std.posix.SIG.KILL);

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

    const result = try startTest(root, &.{"true"});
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

    const result = try startTest(root, &.{ "sh", "-c", "printf hello" });
    defer gpa.free(result.run_id);
    defer gpa.free(result.dir);
    try waitForState(root, "t", result.run_id, .exited, 5000);

    const chunk = try runs.log(gpa, io, root, "t", result.run_id, .stdout, 0, 4096);
    defer gpa.free(chunk.data);
    try std.testing.expectEqualStrings("hello", chunk.data);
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

    const result = try startTest(root, &.{"true"});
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
