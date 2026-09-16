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
//! There is a small, inherent window between `runs_record.start` spawning this process and this
//! process reaching its own `lock` call, during which the run is neither provably running nor
//! provably crashed (the design this module implements -- `enixdev.md`'s run supervisor section --
//! has the shim self-lock after spawn rather than a pre-locked handle passed down through exec, so
//! the window is native to the design, not introduced here). It is microseconds wide and closes
//! itself; nothing in this module depends on distinguishing "not yet locked" from "crashed before
//! locking" within it.
//!
//! The run's command is spawned with its stdout/stderr redirected directly to `logs/stdout.log` /
//! `logs/stderr.log` by the OS at spawn time (`SpawnOptions.StdIo.file`) -- no manual pipe-and-pump
//! loop, so there is nothing here that can fall behind or drop a line under backpressure.
//!
//! **Cancellation: the canceller sends SIGTERM; the shim owns everything after it.** The command
//! runs in its own process group (`.pgid = 0`), so the group is everything the command started (a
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
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const proc = @import("proc");
const record = @import("runs_record.zig");

/// `PIDFD_SIGNAL_PROCESS_GROUP` (Linux 6.9, `include/uapi/linux/pidfd.h`): deliver to the process
/// group of the process the pidfd pins, not only to that process. Zig 0.16's `std.os.linux` does
/// not name it.
pub const PIDFD_SIGNAL_PROCESS_GROUP: u32 = 1 << 2;

/// The grace the shim applies when `cancel.json` exists but cannot be parsed: a request is still a
/// request.
pub const default_grace_ms: u32 = 10_000;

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
    var next_seq: u64 = 1;
    try appendEvent(allocator, io, dir, &next_seq, .{ .kind = .started });

    var stdout_f = try dir.createFile(io, "logs/stdout.log", .{});
    defer stdout_f.close(io);
    var stderr_f = try dir.createFile(io, "logs/stderr.log", .{});
    defer stderr_f.close(io);

    var child = std.process.spawn(io, .{
        .argv = rec.argv,
        .cwd = if (rec.cwd) |c| .{ .path = c } else .inherit,
        .stdin = .ignore,
        .stdout = .{ .file = stdout_f },
        .stderr = .{ .file = stderr_f },
        .pgid = 0,
    }) catch |err| {
        const finished_ms = nowMs(io);
        try record.writeJsonFileAtomic(allocator, io, dir, "exit.json", record.ExitInfo{
            .kind = .spawn_failed,
            .finished_ms = finished_ms,
        });
        try appendEvent(allocator, io, dir, &next_seq, .{ .kind = .spawn_failed, .terminal = true });
        return err;
    };

    // Failing to record the identity must not abandon the command: the run still completes and
    // records its exit, and the error is returned after that. A run without `process.json` cannot
    // be cancelled (`runs_cancel` reports `not_started`), which is the whole cost.
    const identity_result = writeProcessIdentity(allocator, io, dir, child.id.?);

    const waited = try waitWithCancel(allocator, io, dir, &child);
    const finished_ms = nowMs(io);

    var exit_info: record.ExitInfo = switch (waited.term) {
        .exited => |code| .{ .kind = .exited, .exit_code = code, .finished_ms = finished_ms },
        .signal => |sig| .{ .kind = .signalled, .signal = @intFromEnum(sig), .finished_ms = finished_ms },
        .stopped => |sig| .{ .kind = .signalled, .signal = @intFromEnum(sig), .finished_ms = finished_ms },
        .unknown => |code| .{ .kind = .unknown, .exit_code = @truncate(code), .finished_ms = finished_ms },
    };
    if (waited.cancelled) exit_info.kind = .cancelled;
    try record.writeJsonFileAtomic(allocator, io, dir, "exit.json", exit_info);

    try appendEvent(allocator, io, dir, &next_seq, .{
        .kind = exit_info.kind,
        .terminal = true,
        .exit_code = exit_info.exit_code,
        .signal = exit_info.signal,
    });
    return identity_result;
}

fn writeProcessIdentity(allocator: Allocator, io: Io, dir: Io.Dir, leader: std.process.Child.Id) !void {
    const self_pid = proc.selfPid();
    try record.writeJsonFileAtomic(allocator, io, dir, "process.json", record.ProcessIdentity{
        .shim_pid = self_pid,
        .shim_start_time = try proc.startTime(allocator, io, self_pid),
        .pgid = leader,
        // The command is this process's unreaped child, so its `/proc` entry names it and nothing
        // else, even if it has already exited.
        .leader_start_time = try proc.startTime(allocator, io, leader),
    });
}

const Waited = struct { term: std.process.Child.Term, cancelled: bool };

fn cancelRequested(io: Io, dir: Io.Dir) bool {
    dir.access(io, "cancel.json", .{}) catch return false;
    return true;
}

const CancelProbe = struct {
    io: Io,
    dir: Io.Dir,
    fn isRequested(ctx: ?*anyopaque) bool {
        const self: *CancelProbe = @ptrCast(@alignCast(ctx.?));
        return cancelRequested(self.io, self.dir);
    }
};

/// Waits for the command while watching for `cancel.json`. Without a request this is a plain wait.
/// With one, the group gets `grace_ms`, counted from when this process first saw the request, to
/// exit on the canceller's SIGTERM; then whatever remains of the group gets SIGKILL. The wait runs
/// past the leader's exit until the rest of the group is gone or the grace ends, because a make
/// that exits on SIGTERM does not wait for the QEMU it started.
fn waitWithCancel(allocator: Allocator, io: Io, dir: Io.Dir, child: *std.process.Child) !Waited {
    var probe: CancelProbe = .{ .io = io, .dir = dir };
    switch (try proc.waitDeadlineCancelable(child, io, .none, .{ .ctx = &probe, .isRequested = CancelProbe.isRequested })) {
        // A request that lands between the command's exit and this read still counts: the
        // canceller verified a live run and signalled it, and a caller asked for `cancelled`.
        .term => |t| return .{ .term = t, .cancelled = cancelRequested(io, dir) },
        .timed_out => unreachable, // `.none` never times out
        .cancelled => {},
    }

    const pgid = child.id.?;
    const grace_ms: u32 = if (record.readCancelRequest(allocator, io, dir) catch null) |req| req.grace_ms else default_grace_ms;
    const deadline_ns = Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, grace_ms) * std.time.ns_per_ms;

    const grace: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(grace_ms), .clock = .awake } };
    const term = switch (try proc.waitDeadline(child, io, grace)) {
        .term => |t| t,
        .timed_out => blk: {
            killGroupOfChild(pgid);
            break :blk try child.wait(io);
        },
    };
    // The leader is reaped now. A process group id stays allocated while any member of the group
    // remains, so `kill(-pgid)` below still names this group and no other.
    while (groupAlive(pgid)) {
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            _ = linux.kill(-pgid, .KILL);
            break;
        }
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    return .{ .term = term, .cancelled = true };
}

/// SIGKILL to the process group of this process's own unreaped child.
fn killGroupOfChild(pid: std.process.Child.Id) void {
    const fd = proc.openPidfd(pid) catch {
        _ = linux.kill(-pid, .KILL);
        return;
    };
    defer _ = linux.close(fd);
    switch (std.posix.errno(linux.pidfd_send_signal(fd, .KILL, null, PIDFD_SIGNAL_PROCESS_GROUP))) {
        .SUCCESS => {},
        // A kernel without the group flag: the leader is unreaped, so its pid still names the group.
        else => _ = linux.kill(-pid, .KILL),
    }
}

/// Whether any process is left in group `pgid` (signal 0 checks without delivering).
fn groupAlive(pgid: std.process.Child.Id) bool {
    return std.posix.errno(linux.kill(-pgid, @enumFromInt(0))) != .SRCH;
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}

const AppendArgs = struct {
    kind: record.Kind,
    terminal: bool = false,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
};

fn appendEvent(allocator: Allocator, io: Io, dir: Io.Dir, next_seq: *u64, args: AppendArgs) !void {
    const seq = next_seq.*;
    next_seq.* += 1;
    const ev: record.Event = .{
        .seq = seq,
        .ts_ms = nowMs(io),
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
    const with_nl = try std.fmt.allocPrint(allocator, "{s}\n", .{line});
    defer allocator.free(with_nl);

    var f = try dir.openFile(io, "events.jsonl", .{ .mode = .write_only });
    defer f.close(io);
    const st = try f.stat(io);
    try f.writePositionalAll(io, with_nl, st.size);
}
