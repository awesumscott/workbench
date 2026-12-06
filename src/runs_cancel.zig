// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `cancel` -- stopping a live run from any process, without a control channel to its shim.
//!
//! The run's command leads its own process group (`runs_shim.zig`), and `process.json` records the
//! command's pid (= the group id) and the shim's pid, each beside its `/proc` start time. A cancel:
//!
//!   1. reads the run's state; a terminal run is a no-op (`already_terminal`), a crashed one is
//!      reported as such, and a run whose shim has not yet recorded `process.json`, or has not yet
//!      taken its lock, is `not_started`;
//!   2. verifies BOTH recorded identities through `proc.openCheckedPidfd` -- pidfd opened first,
//!      `/proc` read after, the pidfd then confirmed still unreadable -- so a pid that has exited
//!      and been reused by an unrelated process is refused (`refused`), and nothing is signalled;
//!   3. writes `cancel.json` exclusively (a second canceller gets `already_requested`), so the shim
//!      records `cancelled` and owns the SIGKILL escalation after the grace;
//!   4. sends SIGTERM to the command's process group through the verified pidfd
//!      (`platform.signalGroup`: `pidfd_send_signal` with `PIDFD_SIGNAL_PROCESS_GROUP` on Linux),
//!      never `kill(-pgid)` by number;
//!   5. optionally waits for the shim to record the terminal state.
//!
//! The request is written after the check and before the signal: a request with no verified
//! identity behind it would make the shim record `cancelled` for a run nobody signalled, and a
//! signal before the request could let the shim record `signalled` instead.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proc = @import("proc");
const platform = @import("platform");
const record = @import("runs_record.zig");
const read = @import("runs_read.zig");
const shim = @import("runs_shim.zig");

pub const CancelOptions = struct {
    /// How long the shim lets the group exit on SIGTERM before it sends SIGKILL.
    grace_ms: u32 = shim.default_grace_ms,
    /// How long `cancel` itself waits for the shim to record the terminal state; 0 returns as soon
    /// as the signal is sent.
    wait_ms: u32 = 0,
};

/// Why a recorded identity was not signalled. Each is `proc.KillRefusal`'s case, plus
/// `identity_unrecorded` for a start time the shim could not read.
pub const Refusal = enum {
    pid_range,
    self_or_ancestor,
    /// The caller is itself a member of the run's process group, so signalling the group would
    /// signal the caller.
    own_process_group,
    other_uid,
    start_time_mismatch,
    no_such_process,
    identity_unrecorded,
};

pub const Signalled = struct {
    /// False when the group leader exited between the identity check and the send (`SignalError.gone`). The
    /// request is written either way, so the run still records `cancelled`.
    delivered: bool,
    /// The terminal record, if the shim wrote it within `wait_ms`.
    terminal: ?record.ExitInfo,
};

pub const CancelOutcome = union(enum) {
    signalled: Signalled,
    /// The run had already ended; nothing was written or signalled.
    already_terminal: record.ExitInfo,
    /// A cancel request already exists; nothing was written or signalled.
    already_requested,
    /// The shim died without recording an exit; there is no live shim to record a cancel.
    crashed,
    /// The shim has not yet recorded `process.json` -- it has not taken its lock (`RunState.starting`)
    /// or has not spawned the command; retry.
    not_started,
    refused: Refusal,
    /// The signal could not be delivered, for this reason (`platform.SignalError`). The request stands, so the shim still sends
    /// SIGKILL once the grace ends.
    send_failed: platform.SignalError,
};

pub fn cancel(allocator: Allocator, io: Io, root: []const u8, repo_key: []const u8, run_id: []const u8, opts: CancelOptions) !CancelOutcome {
    try record.checkRunId(run_id);
    const dir_path = try record.runDirPath(allocator, root, repo_key, run_id);
    defer allocator.free(dir_path);
    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);

    {
        var st = try read.status(allocator, io, root, repo_key, run_id);
        defer st.deinit(allocator);
        switch (st.state) {
            .exited, .cancelled => |exit| return .{ .already_terminal = exit },
            .crashed => return .crashed,
            .starting => return .not_started,
            .running => {},
        }
        if (st.cancel_requested) return .already_requested;
    }

    const ident = (try record.readProcessIdentity(allocator, io, dir)) orelse return .not_started;

    const shim_start = ident.shim_start_time orelse return .{ .refused = .identity_unrecorded };
    const leader_start = ident.leader_start_time orelse return .{ .refused = .identity_unrecorded };
    if (platform.ownGroupIs(ident.pgid)) return .{ .refused = .own_process_group };

    const shim_fd = proc.openCheckedPidfd(allocator, io, ident.shim_pid, shim_start) catch |e|
        return refusalOrTerminal(allocator, io, dir, e);
    platform.closeHandle(shim_fd);
    const leader_fd = proc.openCheckedPidfd(allocator, io, ident.pgid, leader_start) catch |e|
        return refusalOrTerminal(allocator, io, dir, e);
    defer platform.closeHandle(leader_fd);

    record.writeJsonFileAtomic(allocator, io, dir, "cancel.json", record.CancelRequest{
        .requested_ms = record.nowMs(io),
        .grace_ms = opts.grace_ms,
    }) catch |e| switch (e) {
        error.PathAlreadyExists => return .already_requested,
        else => return e,
    };

    var delivered = true;
    if (platform.signalGroup(leader_fd, .term)) |e| switch (e) {
        .gone => delivered = false,
        else => return .{ .send_failed = e },
    };

    const terminal = try waitTerminal(allocator, io, dir, opts.wait_ms);
    return .{ .signalled = .{ .delivered = delivered, .terminal = terminal } };
}

/// A process that vanished during the check may simply be a run that just finished: report that
/// rather than a refusal when the shim has since recorded its exit.
fn refusalOrTerminal(allocator: Allocator, io: Io, dir: Io.Dir, err: anyerror) !CancelOutcome {
    const refusal: Refusal = switch (err) {
        error.RefusedPidRange => .pid_range,
        error.RefusedSelfOrAncestor => .self_or_ancestor,
        error.RefusedOtherUid => .other_uid,
        error.RefusedStartTimeMismatch => .start_time_mismatch,
        error.RefusedNoSuchProcess => .no_such_process,
        else => return err,
    };
    if (refusal == .no_such_process) {
        if (try record.readExitInfo(allocator, io, dir)) |exit| return .{ .already_terminal = exit };
    }
    return .{ .refused = refusal };
}

fn waitTerminal(allocator: Allocator, io: Io, dir: Io.Dir, wait_ms: u32) !?record.ExitInfo {
    const deadline_ns = Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, wait_ms) * std.time.ns_per_ms;
    while (true) {
        if (try record.readExitInfo(allocator, io, dir)) |exit| return exit;
        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) return null;
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
}
