// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The run shim: what a host binary's `run` mode calls. This process IS the run's own parent for
//! its whole life, which is the property that makes the run record trustworthy even if everything
//! else involved -- the server that called `runs_record.start`, that process's own parent -- dies:
//! nobody but this process ever writes `exit.json`, and nobody but this process ever needs to.
//!
//! Liveness is the flock, never a pid: `runMain` acquires an exclusive lock on `<run-dir>/lock`
//! before doing anything else and holds it until the run's command exits and `exit.json` is
//! written. A lock is released by the kernel the instant its holding process dies for ANY reason
//! (`Io.File.lock`'s own doc comment), so "is this run alive" reduces to "can I take this lock right
//! now" with no pid, no `/proc` start-time comparison, and no reuse hazard -- see `runs_read.zig`.
//!
//! There is an inherent window between `runs_record.start` spawning this process and this process
//! reaching its own `lock` call (an exec plus runtime start-up: milliseconds, longer on Windows),
//! during which the run is neither provably running nor provably crashed (the design this module
//! implements -- `enixdev.md`'s run supervisor section -- has the shim self-lock after spawn rather
//! than a pre-locked handle passed down through exec, so the window is native to the design). `start`
//! closes the question from outside: it records this process's pid and start time in `spawned.json`,
//! and `runs_read` reports a run whose lock is not yet held but whose shim is alive as `.starting`.
//! Nothing in this module depends on the distinction.
//!
//! The run's command is spawned with its stdout/stderr redirected directly to `logs/stdout.log` /
//! `logs/stderr.log` by the OS at spawn time (`SpawnOptions.StdIo.file`) -- no manual pipe-and-pump
//! loop, so there is nothing here that can fall behind or drop a line under backpressure.
//!
//! **Cancellation: the canceller sends SIGTERM; the shim owns everything after it.** The command
//! runs in its own process group (`platform.spawnGroupLeader`), so the group is everything the command started (a
//! make and the QEMU under it) and never this shim. Right after spawning, the shim records
//! `process.json` -- its own pid and the command's, each with its `/proc` start time -- so
//! `runs_cancel.cancel` can verify what it is about to signal. The shim then waits on a pidfd
//! instead of a blocking `wait`, checking for `cancel.json` on `proc`'s cancel tick. Once it sees a
//! request it gives the group the request's grace to exit, sends SIGKILL to whatever of the group
//! remains, and records the terminal event as `cancelled`. The escalation lives here rather than in
//! the canceller because this process outlives any caller: a server that dies mid-grace still
//! leaves a cancel that completes. The shim needs no identity check to signal the command, since
//! it is the command's parent and has not reaped it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proc = @import("proc");
const platform = @import("platform");
const record = @import("runs_record.zig");

/// The grace the shim applies when `cancel.json` exists but cannot be parsed: a request is still a
/// request.
pub const default_grace_ms: u32 = 10_000;

/// How long the shim waits for `start` to announce it (`spawned.json` naming this process) before it
/// gives up without launching the command: `start` writes it right after the spawn, a matter of
/// milliseconds, so this bound only ever matters when `start` has failed or died.
pub const announce_timeout_ms: u32 = 10_000;

/// Test-only override of `announce_timeout_ms`; `void` outside tests, so production carries no seam.
pub var test_announce_timeout_ms: if (builtin.is_test) ?u32 else void = if (builtin.is_test) null else {};

/// Whether `spawned.json` names this very process within the bound. A file that is absent, mid-write
/// or names another pid is "not yet".
fn announced(allocator: Allocator, io: Io, dir: Io.Dir) bool {
    var timeout_ms: u32 = announce_timeout_ms;
    if (comptime builtin.is_test) {
        if (test_announce_timeout_ms) |t| timeout_ms = t;
    }
    const me: i32 = @intCast(platform.selfPid());
    const deadline_ns = Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    while (true) {
        if (record.readSpawnedShim(allocator, io, dir) catch null) |sp| {
            if (sp.shim_pid == me) return true;
        }
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) return false;
        Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
}

/// Runs the shim to completion for the run recorded at `run_dir` (an absolute path). Returns once
/// `exit.json` and the terminal event are written and the lock is released; this is the whole
/// lifetime of the run.
pub fn runMain(allocator: Allocator, io: Io, run_dir: []const u8) !void {
    var dir = try Io.Dir.openDirAbsolute(io, run_dir, .{});
    defer dir.close(io);

    var lock_file = try dir.createFile(io, "lock", .{ .read = true, .truncate = false });
    defer lock_file.close(io);
    try lock_file.lock(io, .exclusive);
    defer lock_file.unlock(io);

    const parsed = try record.readRunRecord(allocator, io, dir);
    defer parsed.deinit();
    const rec = parsed.value;

    // events.jsonl is created fresh here (this process is the run's sole writer, from the first
    // event on) and every append computes its offset from the file's own current size -- safe with
    // exactly one writer, which is what holding the lock for the run's whole life guarantees.
    {
        var f = try dir.createFile(io, "events.jsonl", .{});
        f.close(io);
    }
    var log: EventLog = .{};
    try appendEvent(allocator, io, dir, &log, .{ .kind = .started });

    // The command is launched only once `start` has announced this shim. If `start` failed to (it then
    // kills this process), nothing was ever launched for it to orphan; a shim that outlives that and
    // never sees the announcement ends the run as `not_announced` without launching anything.
    if (!announced(allocator, io, dir)) {
        try finish(allocator, io, dir, &log, .{ .kind = .not_announced, .finished_ms = record.nowMs(io) });
        return error.NotAnnounced;
    }

    var stdout_f = try dir.createFile(io, "logs/stdout.log", .{});
    defer stdout_f.close(io);
    var stderr_f = try dir.createFile(io, "logs/stderr.log", .{});
    defer stderr_f.close(io);

    var spawned = platform.spawnGroupLeader(io, .{
        .argv = rec.argv,
        .cwd = if (rec.cwd) |c| .{ .path = c } else .inherit,
        .stdin = .ignore,
        .stdout = .{ .file = stdout_f },
        .stderr = .{ .file = stderr_f },
    }) catch |err| {
        try finish(allocator, io, dir, &log, .{ .kind = .spawn_failed, .finished_ms = record.nowMs(io) });
        return err;
    };
    const leader = spawned.leader;

    // Failing to record the identity must not abandon the command: the run still completes and
    // records its exit, and the error is returned after that. A run without `process.json` cannot
    // be cancelled (`runs_cancel` reports `not_started`), which is the whole cost.
    const identity_result = writeProcessIdentity(allocator, io, dir, leader);

    const waited = try waitWithCancel(allocator, io, dir, &spawned.child, leader);
    const finished_ms = record.nowMs(io);

    var exit_info: record.ExitInfo = switch (waited.term) {
        .exited => |code| .{ .kind = .exited, .exit_code = code, .finished_ms = finished_ms },
        .signal => |sig| .{ .kind = .signalled, .signal = @backingInt(sig), .finished_ms = finished_ms },
        .stopped => |sig| .{ .kind = .signalled, .signal = @backingInt(sig), .finished_ms = finished_ms },
        .unknown => |code| .{ .kind = .unknown, .exit_code = @truncate(code), .finished_ms = finished_ms },
    };
    if (waited.cancelled) exit_info.kind = .cancelled;
    exit_info.cancel_request_unreadable = waited.cancel_request_unreadable;
    try finish(allocator, io, dir, &log, exit_info);
    return identity_result;
}

/// Ends the run's record: the terminal event first, then `exit.json`. In that order everything the
/// shim will ever write is on disk once `exit.json` is, which is what lets the feed treat
/// `exit.json` without a terminal event as a log that will never have one. A terminal append that
/// fails (its torn bytes already cut back) leaves the log without one, which `exit.json` says
/// (`events_incomplete`); the run's outcome is recorded either way.
fn finish(allocator: Allocator, io: Io, dir: Io.Dir, log: *EventLog, exit: record.ExitInfo) !void {
    appendEvent(allocator, io, dir, log, .{
        .kind = exit.kind,
        .terminal = true,
        .exit_code = exit.exit_code,
        .signal = exit.signal,
    }) catch {
        log.broken = true;
    };
    var final = exit;
    final.events_incomplete = log.broken;
    try record.writeJsonFileAtomic(allocator, io, dir, "exit.json", final);
}

fn writeProcessIdentity(allocator: Allocator, io: Io, dir: Io.Dir, leader: platform.GroupLeader) !void {
    const self_pid = proc.selfPid();
    try record.writeJsonFileAtomic(allocator, io, dir, "process.json", record.ProcessIdentity{
        .shim_pid = self_pid,
        .shim_start_time = try proc.startTime(allocator, io, self_pid),
        .pgid = leader.pid(),
        // The command is this process's unreaped child, so its `/proc` entry names it and nothing
        // else, even if it has already exited.
        .leader_start_time = try proc.startTime(allocator, io, leader.pid()),
    });
}

const Waited = struct {
    term: std.process.Child.Term,
    cancelled: bool,
    /// `cancel.json` existed but could not be read or parsed, so the default grace was used instead
    /// of the caller's; recorded in `exit.json`.
    cancel_request_unreadable: bool = false,
};

fn cancelRequested(io: Io, dir: Io.Dir) bool {
    dir.access(io, "cancel.json", .{}) catch return false;
    return true;
}

const CancelProbe = struct {
    io: Io,
    dir: Io.Dir,
    pub fn isRequested(self: *const CancelProbe) bool {
        return cancelRequested(self.io, self.dir);
    }
};

/// Waits for the command while watching for `cancel.json`. Without a request this is a plain wait.
/// With one, the group gets `grace_ms`, counted from when this process first saw the request, to
/// exit on the canceller's SIGTERM; then whatever remains of the group gets SIGKILL. The wait runs
/// past the leader's exit until the rest of the group is gone or the grace ends, because a make
/// that exits on SIGTERM does not wait for the QEMU it started. That holds for a leader that dies
/// of the canceller's SIGTERM before this process sees the request as much as for one that is
/// still running when it does.
fn waitWithCancel(allocator: Allocator, io: Io, dir: Io.Dir, child: *std.process.Child, leader: platform.GroupLeader) !Waited {
    const probe: CancelProbe = .{ .io = io, .dir = dir };
    const first = try proc.waitDeadlineCancelable(child, io, .none, .of(&probe));
    // A request that lands between the command's exit and this read still counts: the canceller
    // verified a live run and signalled it, and a caller asked for `cancelled`. The leader dying of
    // that very SIGTERM is the usual way to get here, and its group is not necessarily gone.
    switch (first) {
        .term => |t| if (!cancelRequested(io, dir)) return .{ .term = t, .cancelled = false },
        .timed_out => unreachable, // `.none` never times out
        .cancelled => {},
    }

    var request_unreadable = false;
    const grace_ms: u32 = if (record.readCancelRequest(allocator, io, dir)) |req| (if (req) |r| r.grace_ms else default_grace_ms) else |_| blk: {
        request_unreadable = true;
        break :blk default_grace_ms;
    };
    const deadline_ns = Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, grace_ms) * std.time.ns_per_ms;

    const term = switch (first) {
        .term => |t| t, // already reaped; the grace below is what is left for the rest of the group
        .timed_out => unreachable,
        .cancelled => blk: {
            const grace: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(grace_ms), .clock = .awake } };
            break :blk switch (try proc.waitDeadline(child, io, grace)) {
                .term => |t| t,
                .timed_out => b: {
                    platform.killGroupOfChild(leader);
                    break :b try child.wait(io);
                },
            };
        },
    };
    // The leader is reaped now. A process group id stays allocated while any member of the group
    // remains, so `kill(-pgid)` below still names this group and no other.
    while (platform.groupAlive(leader)) {
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            platform.killGroup(leader);
            break;
        }
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    return .{ .term = term, .cancelled = true, .cancel_request_unreadable = request_unreadable };
}

const AppendArgs = struct {
    kind: record.Kind,
    terminal: bool = false,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
};

/// The shim's event writer state. `broken` is set when an append failed part way AND the file could
/// not be cut back to its last whole line: the tail is then unknowable, so no further event is
/// written (`exit.json` says so, `ExitInfo.events_incomplete`). `inject` exists in test builds only:
/// production carries neither the fields nor the branches that read them.
const EventLog = struct {
    next_seq: u64 = 1,
    broken: bool = false,
    inject: Inject = .{},

    const Inject = if (builtin.is_test) struct {
        /// Write only this many bytes of the next append, then fail it.
        fail_after: ?usize = null,
        /// Make the next cut-back fail.
        truncate_fail: bool = false,
    } else struct {};
};

/// Appends one event at the file's current end. An append that fails part way is cut back to the
/// offset it started at before the error is returned, so the next append overwrites the torn bytes
/// and `events.jsonl` only ever holds whole lines plus, momentarily, an unterminated tail (which
/// readers ignore: `runs_read.readAllEvents`). Nothing a reader sees is ever skipped: a garbled
/// line in the middle of the file would still be an error.
fn appendEvent(allocator: Allocator, io: Io, dir: Io.Dir, log: *EventLog, args: AppendArgs) !void {
    if (log.broken) return;
    const ev: record.Event = .{
        .seq = log.next_seq,
        .ts_ms = record.nowMs(io),
        .kind = args.kind,
        .terminal = args.terminal,
        .exit_code = args.exit_code,
        .signal = args.signal,
    };
    // An `Event` holds no text, so a plain `Stringify` writes it exactly whatever happens; the
    // comptime check is what keeps that true if a field is ever added (`record.assertTextFree`,
    // and `record.encodeRunRecord` for the rule a record WITH text follows).
    comptime record.assertTextFree(record.Event);
    const line = try std.json.Stringify.valueAlloc(allocator, ev, .{});
    defer allocator.free(line);
    const with_nl = try allocator.print("{s}\n", .{line});
    defer allocator.free(with_nl);

    // Read access too: `stat` below needs FILE_READ_ATTRIBUTES, which a Windows write-only open does
    // not grant (the shim died with AccessDenied before it ran the command).
    var f = try dir.openFile(io, "events.jsonl", .{ .mode = .read_write });
    defer f.close(io);
    const st = try f.stat(io);

    const injected_write: ?usize = if (comptime builtin.is_test) log.inject.fail_after else null;
    const write_err: ?anyerror = if (injected_write) |k| blk: {
        if (comptime builtin.is_test) log.inject.fail_after = null;
        f.writePositionalAll(io, with_nl[0..@min(k, with_nl.len - 1)], st.size) catch {};
        break :blk error.InjectedPartialWrite;
    } else if (f.writePositionalAll(io, with_nl, st.size)) |_| null else |e| e;

    if (write_err) |err| {
        const injected_cut: bool = if (comptime builtin.is_test) log.inject.truncate_fail else false;
        const cut: anyerror!void = if (injected_cut) blk: {
            if (comptime builtin.is_test) log.inject.truncate_fail = false;
            break :blk error.InjectedTruncateFailure;
        } else f.setLength(io, st.size);
        cut catch {
            log.broken = true;
            return; // the run goes on without a trustworthy log; exit.json records that
        };
        return err;
    }
    log.next_seq += 1;
}

test "appendEvent: a partial write is cut back, the next append lands whole, and readers see every complete event" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(io, "events.jsonl", .{});
        f.close(io);
    }
    var log: EventLog = .{};
    try appendEvent(gpa, io, tmp.dir, &log, .{ .kind = .started });

    log.inject.fail_after = 20;
    try std.testing.expectError(error.InjectedPartialWrite, appendEvent(gpa, io, tmp.dir, &log, .{ .kind = .exited, .terminal = true }));
    try std.testing.expect(!log.broken);
    try std.testing.expectEqual(@as(u64, 2), log.next_seq); // the failed append consumed no seq

    try appendEvent(gpa, io, tmp.dir, &log, .{ .kind = .exited, .terminal = true });
    const events = try @import("runs_read.zig").readAllEvents(gpa, io, tmp.dir);
    defer gpa.free(events);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(@as(u64, 1), events[0].seq);
    try std.testing.expectEqual(@as(u64, 2), events[1].seq);
    try std.testing.expect(events[1].terminal);
}

test "appendEvent: when the cut-back itself fails, the log stops growing and says so" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(io, "events.jsonl", .{});
        f.close(io);
    }
    var log: EventLog = .{};
    try appendEvent(gpa, io, tmp.dir, &log, .{ .kind = .started });
    log.inject.fail_after = 20;
    log.inject.truncate_fail = true;
    try appendEvent(gpa, io, tmp.dir, &log, .{ .kind = .exited, .terminal = true });
    try std.testing.expect(log.broken);
    // Later appends are no-ops, so the torn bytes stay the unterminated tail and nothing is garbled.
    try appendEvent(gpa, io, tmp.dir, &log, .{ .kind = .exited, .terminal = true });
    const events = try @import("runs_read.zig").readAllEvents(gpa, io, tmp.dir);
    defer gpa.free(events);
    try std.testing.expectEqual(@as(usize, 1), events.len);
}
