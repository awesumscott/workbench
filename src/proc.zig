// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Process primitives docs/server.md ("The protocol loop, and the package it ships in", module
//! table) assigns to `proc`: argv spawn with explicit env and cwd, wait with a deadline, kill by
//! pid or EXACT binary name (never a free-text pattern) with a count assertion, a process-table
//! read, and the Windows-exe launcher (WSLENV composition, path translation, the interpreter
//! refusal).
//!
//! Every operating-system primitive here -- the process handle (a pidfd on Linux), the signal, the
//! process table, the path translation -- comes from `platform` (`platform.zig`), so this module
//! states the policy once for both platforms; what a platform cannot do is documented there and in
//! docs/server.md "Platforms".
//!
//! **Revised policy split (Opus review of 6b62f6f..75cdbde, findings 11/12).** This module
//! originally left every "every-caller" refusal -- pid 1, the server's own ancestors, another
//! uid's process, a `count`/`start_time` mismatch -- to the server wrapping it, on the theory that
//! a primitive baking in one server's policy is the wrong primitive for the next one. That theory
//! is still right for a scope CLASS (orchestrator-only vs subagent-callable is genuinely a server
//! concern), but it was wrong for these specific refusals: a consumer holding only a bare `Pid`
//! cannot re-verify identity/uid/ancestry without a second, independently-racing `/proc` scan, so
//! `killByName` previously reported `signalled: true` for a pid that had already exited, been
//! reused, or belonged to another uid entirely (finding 11). These refusals are now IN the
//! primitive (`openCheckedPidfd`, applied by `killPidChecked` and `killByName`), which opens the
//! pidfd FIRST, verifies identity through `/proc` AFTER, and confirms the pidfd is still unreadable
//! (the process never exited, so its pid could not have been reused during the reads) before
//! signalling through `pidfd_send_signal` on that fd -- never a bare `kill(pid, ...)` by number --
//! and reports the send's errno rather than assuming delivery (wave-2 review A19). What remains
//! genuinely a caller's own policy: `isPatternShaped`'s refusal (never a free-text pattern is the
//! primitive's own contract), and the scope class (orchestrator-only vs subagent) that decides WHO
//! may call any of this at all.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const platform = @import("platform");

// ── the platform vocabulary, re-exported ───────────────────────────────────────────────────────
//
// `proc` is the package other servers import; these names are its public surface and stay stable
// while the platform layer behind them grows.

pub const Pid = platform.Pid;
pub const Signal = platform.Signal;
pub const Identity = platform.Identity;
pub const StatFields = platform.StatFields;
pub const ProcessInfo = platform.ProcessInfo;
pub const ProcReadError = platform.ProcReadError;
pub const BoundedRead = platform.BoundedRead;
pub const PidfdOpenError = platform.OpenError;
pub const max_cmdline_bytes = platform.max_cmdline_bytes;
pub const freeProcesses = platform.freeProcesses;
pub const readWholeFile = platform.readWholeFile;
pub const readWholeFileBounded = platform.readWholeFileBounded;
pub const identity = platform.identity;
pub const statFields = platform.statFields;
pub const startTime = platform.startTime;
pub const selfPid = platform.selfPid;
pub const selfUid = platform.selfUid;
pub const selfAndAncestors = platform.selfAndAncestors;
pub const listProcesses = platform.listProcesses;
pub const composeWslenv = platform.composeWslenv;
pub const translateWindowsPath = platform.translateWindowsPath;
/// Opens the process handle (a pidfd on Linux). Open once and poll many times; see
/// `platform_linux.openHandle`.
pub const openPidfd = platform.openHandle;

const timeoutMs = platform.timeoutMs;
const msTimeout = platform.msTimeout;

/// The Linux-implementation names the host tests below reach for.
const lx = if (builtin.target.os.tag == .linux) platform.impl else struct {};
const sendSignal = platform.signal;
const pollDeadline = lx.pollDeadline;
const parseIdentity = lx.parseIdentity;
const readProcFileBounded = lx.readProcFileBounded;
const setReadFaultForTest = lx.setReadFaultForTest;

/// Polls an already-open process handle for exit, bounded by `timeout` (`.none` blocks unbounded; a
/// zero duration returns immediately). Self-bounding, so this needs no `Io.Select` race against a
/// separate timer: racing a blocking poll against an Io sleep would leave the poll's task
/// uncancelable, so `cancelDiscard` would block until the pid actually exits instead of at the
/// timeout.
pub fn pollPidfd(io: Io, h: platform.Handle, timeout: Io.Timeout) !bool {
    var hs = [1]platform.Handle{h};
    var ready = [1]bool{false};
    return try platform.waitHandles(io, &hs, &ready, timeout) > 0;
}

// ── spawn ──────────────────────────────────────────────────────────────────────────────────────

pub const SpawnOptions = struct {
    argv: []const []const u8,
    /// Absolute path, or null to inherit the caller's cwd.
    cwd: ?[]const u8 = null,
    /// Full "KEY=VALUE" entries. Empty means inherit this process's own environment unchanged; a
    /// non-empty list REPLACES it (the same choice `runs_record.StartOptions.env` documents: this
    /// module does not support layering a handful of vars on top of an inherited environment -- a
    /// caller wanting that composes the full list itself).
    env: []const []const u8 = &.{},
    stdin: std.process.SpawnOptions.StdIo = .ignore,
    stdout: std.process.SpawnOptions.StdIo = .ignore,
    stderr: std.process.SpawnOptions.StdIo = .ignore,
};

/// Spawns `opts.argv` with an explicit cwd/env, never through a shell (argv exec: no quoting hazard,
/// no pipe to mask an exit).
pub fn spawn(io: Io, gpa: Allocator, opts: SpawnOptions) !std.process.Child {
    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (opts.env.len != 0) {
        env_map = std.process.Environ.Map.init(gpa);
        for (opts.env) |kv| {
            // A caller-contract violation ("Full KEY=VALUE entries", this struct's own doc comment)
            // used to be silently DROPPED here (`orelse continue`) rather than refused -- part of
            // review finding 9's "env keys never validated": a malformed entry should never just
            // vanish from the child's environment with no signal at all.
            const eq = std.mem.findScalar(u8, kv, '=') orelse return error.MalformedEnvEntry;
            try env_map.?.put(kv[0..eq], kv[eq + 1 ..]);
        }
    }
    return std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = if (env_map) |*m| m else null,
        .stdin = opts.stdin,
        .stdout = opts.stdout,
        .stderr = opts.stderr,
    });
}

// ── cancellation and the poll tick ─────────────────────────────────────────────────────────────

/// A cancellation probe as a bare function pointer and an opaque context, never `mcp.Cancel` itself, so
/// this module (exported standalone per docs/server.md's module table) does not depend on the `mcp`
/// package. `of` adapts any type with an `isRequested(*const T) bool` method (`mcp.Cancel` is one).
pub const CancelCheck = struct {
    ctx: ?*anyopaque,
    isRequested: *const fn (ctx: ?*anyopaque) bool,

    /// The probe for `ptr.isRequested()`; `ptr` must outlive every use of the result.
    pub fn of(ptr: anytype) CancelCheck {
        const T = std.meta.Child(@TypeOf(ptr));
        const Adapter = struct {
            fn isRequested(ctx: ?*anyopaque) bool {
                const self: *const T = @ptrCast(@alignCast(ctx.?));
                return self.isRequested();
            }
        };
        return .{ .ctx = @constCast(ptr), .isRequested = Adapter.isRequested };
    }

    /// `of`, for a cancellation that may be absent (a caller outside the server).
    pub fn ofOptional(ptr: anytype) ?CancelCheck {
        return of(ptr orelse return null);
    }
};

/// How often a blocking wait rechecks its cancellation when one is present: short enough that a
/// cancellation is observed promptly, without turning every ordinary (uncancelled) wait into a
/// busy-poll. The one value `wait_tools` shares.
pub const cancel_check_ms: i64 = 100;

/// The one cap on every tool's required `timeout_s` (and `process_kill`'s `grace_s`, `disk_usage`'s
/// walk bound, `git commit`'s bound): the measured survivable stdio call (01M2GTT47), raised only by
/// measuring a longer one. Every refusal and description formats from it; docs/server.md's per-tool
/// table is parity-tested against it.
pub const max_timeout_s: f64 = 900;

/// One bounded poll of a wait that ends at a fixed `deadline` and may be watching a cancellation.
pub const Tick = struct {
    /// What to hand this one poll: the time left, capped at `cancel_check_ms` when a cancellation is
    /// being watched (`.none` for an unbounded wait nobody is cancelling).
    timeout: Io.Timeout,
    /// This poll's bound IS the deadline: if it ends with nothing to report the wait has timed out.
    /// False when the cap shortened it, which only means "look at the cancellation, then poll again".
    at_deadline: bool,

    /// `ms` (negative: unbounded) shortened to `cancel_check_ms` when a cancellation is being watched: for a
    /// wait loop that computes its own bound from several sources and polls with it.
    pub fn capMs(ms: i64, watching_cancel: bool) i64 {
        return if (watching_cancel and (ms < 0 or ms > cancel_check_ms)) cancel_check_ms else ms;
    }

    pub fn next(io: Io, deadline: Io.Timeout, watching_cancel: bool) Tick {
        const remaining_ms = timeoutMs(io, deadline); // -1: unbounded
        const tick_ms = capMs(remaining_ms, watching_cancel);
        return .{ .timeout = msTimeout(tick_ms), .at_deadline = remaining_ms >= 0 and remaining_ms <= tick_ms };
    }
};

// ── wait with a deadline ───────────────────────────────────────────────────────────────────────

pub const WaitOutcome = union(enum) {
    term: std.process.Child.Term,
    /// The deadline passed before the child exited. The child is NOT killed by this call -- a
    /// timeout is data, not an action (docs/server.md "wait": "A timeout is data, not an error").
    /// `child.id` is still set; the caller decides whether to `waitDeadline` again, or kill it.
    timed_out,
};

/// Blocks until `child` exits or `timeout` passes, whichever comes first. `timeout.none` waits
/// unbounded (a plain `child.wait`).
///
/// **Rebuilt on a pidfd, never on a cancelled `child.wait` (Opus review finding 2, BUG).** The
/// original shape raced a real `child.wait(io)` against a timer via `Io.Select`, on the theory
/// that `child.wait`'s `Io.Cancelable` error existed so cancelling the loser was safe. Measured
/// against Zig 0.16's `Threaded` `Io` implementation, and unchanged in 0.17.1 (`lib/std/Io/
/// Threaded.zig` `childWaitPosix` still opens with the same defer, re-read 2026-12-02): it runs
/// `defer childCleanupPosix(child)` even when the wait is cancelled, which sets `child.id = null`
/// and closes the child's stdio WITHOUT reaping it -- so every timeout left the child a zombie,
/// unwaitable (`child.wait` again asserts `child.id != null`, a ReleaseSafe panic) and unkillable
/// (`child.kill` early-returns on a null id). This version never cancels a blocking wait at all:
/// it opens a pidfd on `child.id` and polls IT with the deadline (the same primitive `wait_tools`'
/// `process_exits` condition uses), so a timeout leaves `child` completely untouched -- `child.id`
/// still set, still waitable, still killable -- and only calls the real `child.wait(io)` once the
/// pidfd has confirmed the child is already dead (which reaps it near-instantly, never blocking on
/// the deadline again).
pub fn waitDeadline(child: *std.process.Child, io: Io, timeout: Io.Timeout) !WaitOutcome {
    if (timeout.toDurationFromNow(io) == null) return .{ .term = try child.wait(io) }; // .none: unbounded

    const id = child.id orelse return .{ .term = try child.wait(io) }; // already reaped; let wait() say so
    const fd = platform.openChildHandle(id) catch |e| switch (e) {
        error.NoSuchProcess => return .{ .term = try child.wait(io) }, // already exited: wait() reaps it now
        else => return e,
    };
    defer platform.closeChildHandle(fd);

    if (try pollPidfd(io, fd, timeout)) {
        return .{ .term = try child.wait(io) };
    }
    return .timed_out;
}

pub const CancelableWaitOutcome = union(enum) {
    term: std.process.Child.Term,
    /// As `WaitOutcome.timed_out`: the child is untouched, still waitable and killable.
    timed_out,
    /// `cancel` reported a request first; the child is likewise untouched.
    cancelled,
};

/// What `waitExit` saw.
pub const ExitOutcome = enum {
    /// The child has exited and is NOT reaped: its pid is still its own.
    exited,
    /// The child was already reaped (no id, or its pid no longer exists): its pid may belong to another
    /// process now, so nothing may be signalled by it.
    already_reaped,
    timed_out,
    cancelled,
};

/// Polls the child's handle until it has exited, `timeout` passes, or `cancel` reports a request (checked
/// every `cancel_check_ms`), and reaps nothing. A caller that must act on the exited-but-unreaped leader
/// (end its group while its pid still names it) uses this and then `child.wait`.
pub fn waitExit(child: *std.process.Child, io: Io, timeout: Io.Timeout, cancel: ?CancelCheck) !ExitOutcome {
    const id = child.id orelse return .already_reaped;
    const fd = platform.openChildHandle(id) catch |e| switch (e) {
        error.NoSuchProcess => return .already_reaped,
        else => return e,
    };
    defer platform.closeChildHandle(fd);

    const deadline = timeout.toDeadline(io);
    while (true) {
        const tick = Tick.next(io, deadline, cancel != null);
        if (try pollPidfd(io, fd, tick.timeout)) return .exited;
        if (cancel) |c| if (c.isRequested(c.ctx)) return .cancelled;
        if (tick.at_deadline) return .timed_out;
    }
}

/// `waitDeadline`, also ending early when `cancel` reports a request (checked every
/// `cancel_check_ms`). Like `waitDeadline` it never cancels a blocking `child.wait`: it polls a
/// pidfd, and reaps only once that pidfd says the child is already dead.
/// A child that was already reaped (no id, or its pid no longer exists) has no status to report:
/// `error.ChildAlreadyReaped`, never a `wait` that would assert or fail ECHILD.
pub fn waitDeadlineCancelable(child: *std.process.Child, io: Io, timeout: Io.Timeout, cancel: ?CancelCheck) !CancelableWaitOutcome {
    return switch (try waitExit(child, io, timeout, cancel)) {
        .exited => .{ .term = try child.wait(io) },
        .already_reaped => error.ChildAlreadyReaped,
        .timed_out => .timed_out,
        .cancelled => .cancelled,
    };
}

// ── kill by pid or exact name ─────────────────────────────────────────────────────────────────

/// Refuses pid <= 1 (finding 3: pid -1 signals every process the caller owns via `kill(2)`'s
/// negative-pid broadcast form, and pid 0 signals the caller's own process group -- the SERVER's
/// group, since this always runs as this process). Everything else is signalled unconditionally,
/// by bare pid number -- no uid/ancestor/reuse protection here; that is `openCheckedPidfd`'s job,
/// applied by `killPidChecked` and `killByName` below. Kept as a low-level, unchecked primitive
/// (used directly by this module's own test fixtures) precisely because it does NOT reverify
/// identity -- a caller wanting a safe kill uses `killPidChecked`. Best-effort: a pid that cannot be
/// opened or signalled is silently left alone.
pub fn killPid(pid: Pid, signal: Signal) error{RefusedPidRange}!void {
    if (pid <= 1) return error.RefusedPidRange;
    const h = platform.openHandle(pid, .signal) catch return;
    defer platform.closeHandle(h);
    _ = platform.signal(h, signal);
}

/// The "every caller" refusals docs/server.md lists for `process_kill` -- pid <= 1; the server's
/// own pid or any ancestor of it; a process of another uid; an optional `start_time` that does not
/// match -- applied HERE (finding 12) rather than left to each consumer, which could otherwise only
/// re-check with a second, independently-racing `/proc` scan.
pub const KillRefusal = error{
    RefusedPidRange,
    RefusedSelfOrAncestor,
    RefusedOtherUid,
    RefusedStartTimeMismatch,
    RefusedNoSuchProcess,
};

/// Opens a pidfd on `pid` and verifies, THROUGH that pidfd's lifetime, that it may be signalled:
/// the "every caller" refusals above. Order is the whole point (wave-2 review A19): the pidfd is
/// opened FIRST, pinning one process; `/proc/<pid>` is read AFTER; and the pidfd is then confirmed
/// still unreadable. A pid is not reused until its process has exited, and a pidfd turns readable
/// the moment that happens, so an unreadable pidfd after the reads proves they described the
/// pinned process. (The earlier shape read `/proc` and only then opened the pidfd, so a pid that
/// exited and was reused in between had the NEW process's identity checked and then pinned.) The
/// ancestor comparison needs no pidfd: every ancestor is alive by definition, so its pid cannot
/// name anything else. Returns the open fd; the caller closes it. Exported for a caller that must
/// signal through the pinned fd with flags `killPidChecked` does not take (`runs_cancel`'s
/// process-group signal).
pub fn openCheckedPidfd(gpa: Allocator, io: Io, pid: Pid, want_start_time: ?u64) !platform.Handle {
    if (pid <= 1) return error.RefusedPidRange;
    const ancestors = try selfAndAncestors(gpa, io);
    defer gpa.free(ancestors);
    return openCheckedPidfdIn(gpa, io, ancestors, pid, want_start_time);
}

/// `openCheckedPidfd` with this process's ancestry already read (`selfAndAncestors`), for a caller that
/// checks many pids in one call: the walk is a `/proc` read per ancestor on Linux and a Toolhelp snapshot per
/// ancestor on Windows, and the ancestry does not change while one call runs.
fn openCheckedPidfdIn(gpa: Allocator, io: Io, ancestors: []const Pid, pid: Pid, want_start_time: ?u64) !platform.Handle {
    if (pid <= 1) return error.RefusedPidRange;
    for (ancestors) |a| if (a == pid) return error.RefusedSelfOrAncestor;

    const fd = platform.openHandle(pid, .signal) catch |e| switch (e) {
        error.NoSuchProcess => return error.RefusedNoSuchProcess,
        // Windows: a process this user may not open is another user's process.
        error.AccessDenied => return error.RefusedOtherUid,
        else => return e,
    };
    errdefer platform.closeHandle(fd);

    // `try`, not a null-swallowing `orelse`: an allocator failure here is NOT "no such process", and
    // a kill refused as `RefusedNoSuchProcess` on the strength of an OOM is a false claim about the
    // host (Enix 01M2KRTY7).
    const id = (try identity(gpa, io, pid)) orelse return error.RefusedNoSuchProcess;
    if (id.uid != selfUid()) return error.RefusedOtherUid;
    if (want_start_time) |want| {
        const actual = (try startTime(gpa, io, pid)) orelse return error.RefusedNoSuchProcess;
        if (actual != want) return error.RefusedStartTimeMismatch;
    }
    // Exited during the reads: what `/proc/<pid>` returned may already describe a reused pid.
    if (try pollPidfd(io, fd, .{ .duration = .{ .raw = .zero, .clock = .awake } })) return error.RefusedNoSuchProcess;
    return fd;
}

pub const KillPidCheckedResult = struct {
    /// Null when the signal was delivered; otherwise why not (`platform.SignalError`), and nothing was
    /// delivered (`.gone`: the process exited between the check and the send). Never assumed.
    send_error: ?platform.SignalError = null,
    /// The pidfd turned readable (the process exited) within `grace`.
    exited: bool,
    /// `cancel` reported a request before `grace` ended; `exited` is what was observed by then.
    cancelled: bool = false,
};

/// Opens and checks a pidfd (`openCheckedPidfd`), signals through it -- `pidfd_send_signal`, never
/// a bare `kill(pid, ...)` by number, so a reuse of `pid` cannot redirect the signal -- and waits up
/// to `grace` (ended early by `cancel`) for the process to exit.
pub fn killPidChecked(gpa: Allocator, io: Io, pid: Pid, signal: Signal, want_start_time: ?u64, grace: Io.Timeout, cancel: ?CancelCheck) !KillPidCheckedResult {
    const fd = try openCheckedPidfd(gpa, io, pid, want_start_time);
    defer platform.closeHandle(fd);
    if (sendSignal(fd, signal)) |e| return .{ .send_error = e, .exited = e == .gone };
    var fds = [1]platform.Handle{fd};
    var exited = [1]bool{false};
    const cancelled = try awaitExits(gpa, io, &fds, &exited, grace, cancel);
    return .{ .exited = exited[0], .cancelled = cancelled };
}

/// Polls every `fds[i]` whose `exited[i]` is still false -- all of them in ONE `poll(2)`, so N
/// processes share one `grace` rather than queueing for it -- until every one has exited, `grace`
/// passes, or `cancel` reports a request (checked every `cancel_check_ms`). Sets `exited[i]` as each
/// pidfd turns readable; returns whether it stopped for `cancel` (wave-2 review A10: a grace wait
/// that ignored cancellation held a cancelled call for the whole grace).
fn awaitExits(gpa: Allocator, io: Io, fds: []const platform.Handle, exited: []bool, grace: Io.Timeout, cancel: ?CancelCheck) !bool {
    const deadline = grace.toDeadline(io);
    const pending = try gpa.alloc(platform.Handle, fds.len);
    defer gpa.free(pending);
    const pending_ready = try gpa.alloc(bool, fds.len);
    defer gpa.free(pending_ready);
    const slot_of = try gpa.alloc(usize, fds.len);
    defer gpa.free(slot_of);
    while (true) {
        var n: usize = 0;
        for (fds, exited, 0..) |fd, e, i| if (!e) {
            pending[n] = fd;
            slot_of[n] = i;
            n += 1;
        };
        if (n == 0) return false;
        const tick = Tick.next(io, deadline, cancel != null);
        if (try platform.waitHandles(io, pending[0..n], pending_ready[0..n], tick.timeout) > 0) {
            for (pending_ready[0..n], slot_of[0..n]) |is_ready, i| if (is_ready) {
                exited[i] = true;
            };
        }
        if (std.mem.findScalar(bool, exited, false) == null) return false;
        if (cancel) |c| if (c.isRequested(c.ctx)) return true;
        if (tick.at_deadline) return false;
    }
}

/// True if `name` is not a plain exact basename -- contains a glob/regex metacharacter, a path
/// separator, or whitespace. A caller wanting `pkill -f`-style matching has the wrong primitive.
pub fn isPatternShaped(name: []const u8) bool {
    if (name.len == 0) return true;
    for (name) |c| {
        switch (c) {
            '*', '?', '[', ']', '/', '\\', ' ', '\t', '\n' => return true,
            else => {},
        }
    }
    return false;
}

pub const KillByNameOutcome = union(enum) {
    /// `matched.len != count`: nothing was signalled.
    count_mismatch,
    /// `matched.len == count` but more than `platform.max_wait_handles`: one call cannot wait on that many
    /// exits, and signalling them before finding out would report a failure for kills that happened. Nothing
    /// was opened or signalled.
    too_many_matches,
    /// One of `matched` failed `openCheckedPidfd`: NOTHING was signalled, atomically -- a partial
    /// kill across a mixed-eligibility match set would leave the caller unable to tell which part
    /// of `count` actually happened.
    refused: struct { pid: Pid, reason: KillRefusal },
    signalled: struct {
        signalled: []Pid,
        exited: []Pid,
        still_running: []Pid,
        /// Matches whose `pidfd_send_signal` failed, with why (`.gone`: it exited between
        /// the check and the send). Never in `signalled`.
        failed: []SendFailure,
        /// `cancel` ended the grace wait early; `exited`/`still_running` are what was seen by then.
        cancelled: bool,
    },
};

pub const SendFailure = struct { pid: Pid, reason: platform.SignalError };

pub const KillByNameResult = struct {
    /// Every exact-name match at list time, regardless of `outcome` -- "a mismatch changes
    /// nothing and says what it found" (docs/server.md Invariants) applies to every refusal here,
    /// not only a bare count mismatch.
    matched: []Pid,
    outcome: KillByNameOutcome,
};

/// Finds every live process whose name (`ProcessInfo.name()`) equals `name` (`platform.processNameEql`:
/// byte-for-byte on Linux, ASCII-case-insensitive on Windows, where image names are), checks that
/// there are exactly `count` of them (a mismatch signals none and returns what it found), then --
/// per finding 11/12 and A19 -- opens and checks a pidfd for EVERY match (`openCheckedPidfd`)
/// before signalling any of them (atomic all-or-nothing), and signals through `pidfd_send_signal`
/// on those same pidfds, never a bare `kill(pid, ...)` that a reused pid number could misdirect.
/// The grace wait polls every signalled pidfd together and ends early on `cancel`.
pub fn killByName(gpa: Allocator, io: Io, name: []const u8, count: usize, signal: Signal, grace: Io.Timeout, cancel: ?CancelCheck) !KillByNameResult {
    if (isPatternShaped(name)) return error.PatternShapedName;

    var matched: std.ArrayList(Pid) = .empty;
    errdefer matched.deinit(gpa);

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    for (procs) |p| {
        if (platform.processNameEql(p.name(), name)) try matched.append(gpa, p.pid);
    }

    if (matched.items.len != count) {
        return .{ .matched = try matched.toOwnedSlice(gpa), .outcome = .count_mismatch };
    }
    if (matched.items.len > platform.max_wait_handles) {
        return .{ .matched = try matched.toOwnedSlice(gpa), .outcome = .too_many_matches };
    }

    const ancestors = try selfAndAncestors(gpa, io);
    defer gpa.free(ancestors);

    var fds: std.ArrayList(platform.Handle) = .empty;
    defer {
        for (fds.items) |fd| platform.closeHandle(fd);
        fds.deinit(gpa);
    }
    for (matched.items) |pid| {
        const fd = openCheckedPidfdIn(gpa, io, ancestors, pid, null) catch |e| switch (e) {
            error.RefusedPidRange, error.RefusedSelfOrAncestor, error.RefusedOtherUid, error.RefusedNoSuchProcess => {
                return .{ .matched = try matched.toOwnedSlice(gpa), .outcome = .{ .refused = .{ .pid = pid, .reason = @errorCast(e) } } };
            },
            error.RefusedStartTimeMismatch => unreachable, // never passed a start_time above
            else => |other| return other,
        };
        fds.append(gpa, fd) catch |e| {
            platform.closeHandle(fd);
            return e;
        };
    }

    var signalled: std.ArrayList(Pid) = .empty;
    defer signalled.deinit(gpa);
    var signalled_fds: std.ArrayList(platform.Handle) = .empty;
    defer signalled_fds.deinit(gpa);
    var failed: std.ArrayList(SendFailure) = .empty;
    defer failed.deinit(gpa);

    for (matched.items, fds.items) |pid, fd| {
        if (sendSignal(fd, signal)) |reason| {
            try failed.append(gpa, .{ .pid = pid, .reason = reason });
        } else {
            try signalled.append(gpa, pid);
            try signalled_fds.append(gpa, fd);
        }
    }

    const exited_flags = try gpa.alloc(bool, signalled.items.len);
    defer gpa.free(exited_flags);
    @memset(exited_flags, false);
    const cancelled = try awaitExits(gpa, io, signalled_fds.items, exited_flags, grace, cancel);

    var exited: std.ArrayList(Pid) = .empty;
    defer exited.deinit(gpa);
    var still: std.ArrayList(Pid) = .empty;
    defer still.deinit(gpa);
    for (signalled.items, exited_flags) |pid, e| try (if (e) &exited else &still).append(gpa, pid);

    const signalled_owned = try signalled.toOwnedSlice(gpa);
    errdefer gpa.free(signalled_owned);
    const exited_owned = try exited.toOwnedSlice(gpa);
    errdefer gpa.free(exited_owned);
    const still_owned = try still.toOwnedSlice(gpa);
    errdefer gpa.free(still_owned);
    const failed_owned = try failed.toOwnedSlice(gpa);
    errdefer gpa.free(failed_owned);
    return .{
        .matched = try matched.toOwnedSlice(gpa),
        .outcome = .{ .signalled = .{
            .signalled = signalled_owned,
            .exited = exited_owned,
            .still_running = still_owned,
            .failed = failed_owned,
            .cancelled = cancelled,
        } },
    };
}

// ── pidfd-based exit wait ─────────────────────────────────────────────────────────────────────

pub const PidWaitOutcome = enum { exited, timed_out, no_such_process };

/// Blocks until `pid` exits, observed through a pidfd becoming readable (docs/server.md "wait":
/// "the process exits (observed through a pidfd, so pid reuse cannot fake it)"), or `timeout`
/// passes, whichever comes first. `.no_such_process` when `pid` does not exist AT CALL TIME -- the
/// primitive half of "a `process_exits` on a pid that does not exist when the call starts is a
/// refusal, not an instant success" (docs/server.md); turning that into the tool's actual refusal
/// text is the caller's job, same split as the rest of this module. Convenience over
/// `openPidfd`/`pollPidfd` for a caller with only ONE condition to wait on; a caller racing
/// several conditions on a shared poll cadence (`wait_tools`' `any_of`) uses those two directly.
pub fn waitPidExit(io: Io, pid: Pid, timeout: Io.Timeout) !PidWaitOutcome {
    const fd = platform.openHandle(pid, .wait) catch |e| switch (e) {
        error.NoSuchProcess => return .no_such_process,
        else => return e,
    };
    defer platform.closeHandle(fd);
    return if (try pollPidfd(io, fd, timeout)) .exited else .timed_out;
}

// ── the Windows-exe launcher ──────────────────────────────────────────────────────────────────
//
// `exe_run` used to refuse a fixed deny-list of named shell interpreters (by basename, and by their
// embedded PE `OriginalFilename` version-resource string, to survive a straight byte-copy under a
// neutral name). RULED 01M2VMXA1N (2026-09-20), carrier 01M2JQYN8: a name/metadata deny-list is the
// ambient-authority shape `capability-endpoints.md` exists to refuse -- it asks "is this the bad
// program?" of an attacker-controlled string, when the only sound question is "is this one of the
// programs I meant to allow?". The deny-list was demonstrably incomplete (`forfiles.exe /c "cmd /c
// ..."`, `mshta.exe vbscript:...`, Git-for-Windows `sh.exe -c`, none of which were ever in the
// five-name list this module used to carry) AND unrepairable in principle: a copied `cmd.exe` whose
// UTF-16 `OriginalFilename` version-resource bytes are patched to something else defeats
// identity-by-metadata itself, so no length of deny-list and no better metadata field closes that
// hole. INVERTED to an allowlist instead (`WindowsRunOptions.allowlist`, checked below): `exe_run`
// now refuses everything by default and launches only a caller-resolved, already-realpath'd
// executable path the config explicitly names, which is true by construction rather than by keeping
// up with an open-ended bypass list. The PE version-resource parser this used to need
// (`peOriginalFilename` and everything under it) is gone with it -- nothing else in this repository
// read a version resource for any other reason.

/// True if `path`'s first two bytes are the DOS/PE magic `MZ`. `exe_run` on anything else is a
/// generic Linux command runner one interop hop away, which is the rejected `run_command` shape.
pub fn hasMzHeader(io: Io, path: []const u8) !bool {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var buf: [2]u8 = undefined;
    const n = try f.readPositionalAll(io, &buf, 0);
    return n == 2 and buf[0] == 'M' and buf[1] == 'Z';
}

pub const PathArg = union(enum) {
    text: []const u8,
    /// An absolute Linux path, translated to its Windows form before the child ever sees it --
    /// never inferred from a string that merely looks like a path.
    path: []const u8,
};

pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
    /// When true, `value` is an absolute Linux path translated to Windows form; the key is also
    /// added to the composed `WSLENV`.
    is_path: bool = false,
};

pub const WindowsRunOptions = struct {
    /// Absolute Linux path to the `.exe` -- enforced, not just documented (review finding 10's
    /// floor): a relative path is refused outright (`error.ExeNotAbsolute`) rather than resolved
    /// via PATH after being checked relative to cwd.
    exe: []const u8,
    args: []const PathArg = &.{},
    /// Absolute Linux path. WSL's own direct-exec interop maps the Linux `chdir` this module
    /// performs before exec onto the spawned Windows process's working directory; this module does
    /// not additionally translate it, since nothing downstream consumes a translated form (unlike
    /// `args`/`env`, whose Windows-side VALUES a caller's own program reads directly).
    cwd: ?[]const u8 = null,
    env: []const EnvEntry = &.{},
    /// Absolute, already-realpath'd executable paths this call may launch (RULED 01M2VMXA1N,
    /// 2026-09-20: an allowlist, not a deny-list). Checked against `real_exe` -- the caller's raw
    /// `exe` resolved through symlinks by this function itself -- by exact match, never by name or
    /// PE metadata, so a rename, a symlink, or a byte-patched version resource cannot launder an
    /// unlisted binary through. Empty is DEFAULT-DENY, never default-allow: a caller that forgot to
    /// populate this gets `error.ExeNotAllowlisted` for everything, not a silently permissive gate.
    /// `exe_tools.zig`'s handler is the one caller today, populating it from `config.exeAllowlistFor`
    /// (`.workbench.json`'s project-relative `exe` entries unioned with the host config's absolute
    /// ones, each already resolved by `roots.resolveRoot` the same way `real_exe` is here).
    allowlist: []const []const u8 = &.{},
    timeout: Io.Timeout = .none,
    stdout_limit: Io.Limit = .limited(1 << 20),
    stderr_limit: Io.Limit = .limited(1 << 20),
    /// Cooperative cancellation, checked on the same cadence as the read loop -- kept as a bare
    /// function pointer + opaque context (`CancelCheck.of` adapts an `*const mcp.Cancel`), so this module
    /// never depends on the `mcp` package (docs/server.md exe_run: "a cancelled exe_run ... terminates
    /// its child").
    cancel: ?CancelCheck = null,
};

pub const WindowsRunResult = struct {
    /// Null when `timed_out`, `cancelled`, or when a `stdout_limit`/`stderr_limit` was reached
    /// before the child's own exit could be observed without holding the read open past what this
    /// call was given to capture (review finding 8) -- in every case `stdout`/`stderr` still carry
    /// everything actually read, never discarded.
    term: ?std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
    timed_out: bool,
    /// True when `opts.cancel` reported a request before the child exited or the timeout passed
    /// (docs/server.md: "a cancelled exe_run ... terminates its child").
    cancelled: bool = false,
    /// True when `stdout` or `stderr` was cut short by its byte limit -- never a silent truncation
    /// (docs/server.md, "No output is silently truncated"; review finding 8).
    truncated: bool,
    /// The env var NAMES that crossed into the child (never values) -- `run.json`'s own choice,
    /// mirrored here for the same reason (`runs_record.RunRecord.env_names`'s doc comment).
    env_passed: [][]const u8,
    /// The basename of the image that actually ran (`real_exe`, symlinks resolved), `gpa`-owned: what
    /// an image-name process query must match, which the caller's own `exe` basename is not when that
    /// path is a symlink.
    image_name: []u8,
    /// The group the child led, for `platform.groupMembers` after a timeout or cancel. Ended already
    /// when the call ends early.
    group_leader: platform.GroupLeader,
};

/// The refusals `runWindowsExe` itself names (its full return type also carries whatever
/// `hasMzHeader`, `translateWindowsPath` and `std.process.spawn` can fail with -- an inferred error
/// set, since those come from I/O this module does not want to re-enumerate and risk drifting from).
pub const WindowsRunRefusal = error{
    /// `exe` is not an absolute path (review finding 10's floor: without this, a relative `exe` is
    /// MZ-checked relative to cwd but resolved and exec'd via PATH by the underlying spawn -- the
    /// file checked is not the file run).
    ExeNotAbsolute,
    NotAWindowsExecutable,
    /// `real_exe` is not an exact member of `opts.allowlist` (RULED 01M2VMXA1N: an allowlist, not a
    /// deny-list -- everything not explicitly named is refused, whatever it is called or claims to be).
    ExeNotAllowlisted,
    EnvKeyWslenvReserved,
    /// An `env` key is empty, or contains `=`, `:`, `/` or a NUL byte (review finding 9: any of
    /// these corrupts the Linux `KEY=VALUE` line, the composed `WSLENV` key list, or both).
    EnvKeyInvalid,
    /// Two `env` entries name the same key, compared ASCII-case-insensitively (review finding 9: the second silently wins in the
    /// built map while `WSLENV` and `env_passed` would still list the key twice).
    EnvKeyDuplicate,
    PathTranslationFailed,
    /// Native Windows: the user's default environment block could not be read.
    UserEnvironmentUnavailable,
};

/// True if `key` is safe to use as both a Linux `KEY=VALUE` entry and a `WSLENV` list member
/// (review finding 9): non-empty, and free of `=` (would corrupt the `KEY=VALUE` line), `:` (would
/// split into two `WSLENV` entries), `/` (would be read as a `WSLENV` flag separator, altering
/// which flags apply) and NUL (invalid in either form).
pub fn validEnvKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| switch (c) {
        '=', ':', '/', 0 => return false,
        else => {},
    };
    return true;
}

/// True iff `real_exe` (already resolved through symlinks) exactly matches one of `allowlist`'s
/// entries (themselves expected to already be resolved the same way -- `WindowsRunOptions.allowlist`'s
/// own doc comment). Plain byte equality, never a prefix/containment match: the allowlist names
/// PROGRAMS, not directories a caller may place anything under (unlike `roots.containingRoot`'s
/// confinement shape, which this deliberately does not reuse).
fn isAllowlisted(real_exe: []const u8, allowlist: []const []const u8) bool {
    for (allowlist) |a| if (std.mem.eql(u8, real_exe, a)) return true;
    return false;
}

/// How `settleReads` ends the group: `.terminate` is `platform.terminateGroup` (SIGTERM on Linux, so a
/// git can release its locks), `.kill` is `platform.killGroup`.
pub const GroupEnd = enum { terminate, kill };

/// Cancels the pending reads of `mr` and returns once the kernel has let go of their buffers. On Windows
/// `std.Io.Batch.cancel` first sleeps alertably until SOME APC arrives, and a pending pipe read posts
/// its APC only when data arrives or every writer closes, so a cancel while a child or a descendant
/// still holds the pipe quiet waited out its whole life (30 s against `sleep 30`; "Platforms").
/// `platform.wakeBatchCancel` queues that APC first, so the cancel needs no help from the child's end.
/// A no-op on a batch with nothing pending.
pub fn cancelReads(io: Io, mr: *Io.File.MultiReader) void {
    if (mr.batch.pending.head != .none) platform.wakeBatchCancel();
    mr.batch.cancel(io);
}

/// `mr.deinit` for every exit path of a read loop: `MultiReader.deinit` cancels the batch itself, which
/// on Windows blocks behind a child that still holds a quiet pipe (`cancelReads`), so the reads are
/// cancelled here first and `deinit` then finds nothing pending. `defer deinitReads(io, &mr)`.
pub fn deinitReads(io: Io, mr: *Io.File.MultiReader) void {
    cancelReads(io, mr);
    mr.deinit();
}

/// Ends the pipe reads of an early-stopped child (timeout, cancel, byte limit) before the output is
/// taken. On Windows a read left pending on a pipe is the kernel's, aimed at the reader's buffer;
/// `MultiReader.toOwnedSlice` reallocates (frees) that buffer, so bytes the child or a descendant writes
/// next land in freed memory. The group `leader` leads is ended first (the stop must end the child anyway,
/// and a leader reaped with a live descendant is the case a bare cancel cannot see), then the reads are
/// cancelled (`cancelReads`, which no longer depends on the group dying). A no-op on a read that is not
/// pending, so every path may call it.
pub fn settleReads(io: Io, mr: *Io.File.MultiReader, leader: platform.GroupLeader, end: GroupEnd) void {
    endGroup(leader, end);
    cancelReads(io, mr);
}

// ── one captured run: spawn in a group, read to a deadline, always end the group ───────────────────

/// What `runCaptured` does with one output stream.
pub const StreamPolicy = union(enum) {
    /// Read and thrown away (the child's pipe never fills); nothing is returned.
    discard,
    /// The first `n` bytes are kept and the rest is read and thrown away, so the child is never
    /// blocked on a full pipe and its own exit status survives. The cut is counted in `dropped`.
    head: usize,
    /// The first `n` bytes are kept and more than that ENDS the run (group ended, `term` null): for a
    /// caller that has no use for a child still producing output. The cut is counted in `dropped`.
    stop: usize,
    /// The LAST `n` bytes are kept (a verdict line comes last); earlier bytes are counted in `dropped`.
    tail: usize,
    /// More than `n` bytes is `error.StreamTooLong`: the caller would rather fail than parse a partial
    /// stream.
    fail: usize,
};

/// The most `CapturedOptions.input` takes: what the smallest pipe either platform gives a child holds, so
/// the write completes without the child reading.
pub const max_input_bytes: usize = 4096;

pub const CapturedOptions = struct {
    cwd: ?[]const u8 = null,
    /// The child's whole environment; null inherits this process's own.
    env: ?*const std.process.Environ.Map = null,
    /// Written to the child's stdin, which is then closed; null leaves stdin ignored. At most
    /// `max_input_bytes` (`error.InputTooLarge` past it). A child that exits without reading it is that
    /// child's failure to report, never an error here.
    input: ?[]const u8 = null,
    /// A REAL total bound: it is fixed once, so a child that prints more often than the bound still
    /// times out.
    timeout: Io.Timeout = .none,
    stdout: StreamPolicy = .discard,
    stderr: StreamPolicy = .discard,
    cancel: ?CancelCheck = null,
    /// How the group is ended at the first stop and on the way out: `.kill` is SIGKILL (`TerminateJobObject`),
    /// `.terminate` SIGTERM then SIGCONT, so a git can release its locks (Windows: the same as `.kill`).
    end: GroupEnd = .kill,
};

pub const Captured = struct {
    /// How the child ended. Null when `timed_out`, `cancelled` or a `.stop` policy ended the run first:
    /// the child was ended by the group kill and its status is not a result; also null when the leader was
    /// reaped by someone else before this call could, which leaves no status to report.
    term: ?std.process.Child.Term,
    /// Caller-owned (`deinit`). A stream that is `.discard` is empty.
    stdout: []u8,
    stderr: []u8,
    /// The deadline passed before the child had both closed its output AND exited. Output already read
    /// is still returned.
    timed_out: bool,
    /// `opts.cancel` reported a request first.
    cancelled: bool,
    /// Bytes a `.head`, `.stop` or `.tail` policy read and did not keep.
    stdout_dropped: u64,
    stderr_dropped: u64,
    leader: platform.GroupLeader,

    pub fn anyDropped(self: Captured) bool {
        return self.stdout_dropped != 0 or self.stderr_dropped != 0;
    }

    pub fn deinit(self: Captured, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// One stream's policy bookkeeping while the loop runs.
const StreamState = struct {
    policy: StreamPolicy,
    /// `.head` after its cut: the first `n` bytes, owned here until handed to the result.
    kept: ?[]u8 = null,
    dropped: u64 = 0,

    /// Applies the policy to what `r` has buffered. True when the run must end (`.stop` exceeded).
    fn apply(self: *StreamState, gpa: Allocator, r: *Io.Reader) !bool {
        switch (self.policy) {
            // Thrown away by request, not cut: nothing was lost that the caller asked to keep.
            .discard => r.tossBuffered(),
            .head => |n| {
                if (self.kept == null and r.bufferedLen() > n) {
                    self.kept = try gpa.dupe(u8, r.buffered()[0..n]);
                    self.dropped += r.bufferedLen() - n;
                    r.tossBuffered();
                } else if (self.kept != null) {
                    self.dropped += r.bufferedLen();
                    r.tossBuffered();
                }
            },
            .stop => |n| if (r.bufferedLen() > n) return true,
            .tail => |n| if (r.bufferedLen() > n) {
                self.dropped += r.bufferedLen() - n;
                r.toss(r.bufferedLen() - n);
            },
            .fail => |n| if (r.bufferedLen() > n) return error.StreamTooLong,
        }
        return false;
    }

    /// The stream's bytes once the reads are settled, with the policy enforced on whatever the last
    /// fill added after the loop's final look.
    fn take(self: *StreamState, gpa: Allocator, mr: *Io.File.MultiReader, i: usize) ![]u8 {
        if (self.policy == .discard) return gpa.alloc(u8, 0);
        if (self.kept) |k| {
            self.kept = null;
            self.dropped += mr.reader(i).bufferedLen();
            return k;
        }
        const out = try mr.toOwnedSlice(i);
        errdefer gpa.free(out);
        switch (self.policy) {
            .head, .stop => |n| if (out.len > n) {
                self.dropped += out.len - n;
                const clipped = try gpa.dupe(u8, out[0..n]);
                gpa.free(out);
                return clipped;
            },
            .tail => |n| if (out.len > n) {
                self.dropped += out.len - n;
                const clipped = try gpa.dupe(u8, out[out.len - n ..]);
                gpa.free(out);
                return clipped;
            },
            .fail => |n| if (out.len > n) return error.StreamTooLong,
            .discard => unreachable,
        }
        return out;
    }
};

/// Test seam: the error `writeInput` returns instead of writing, so both arms of the write's error handling
/// (a closed pipe is swallowed, anything else propagates) run without racing a real child. Null outside tests.
var stdin_write_fault: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {};

/// Test seam: the group leader of the latest `runCaptured`, so a test can ask about its group after an error
/// return that carries none. Null outside tests.
var last_leader: if (builtin.is_test) ?platform.GroupLeader else void = if (builtin.is_test) null else {};

/// Test seam: the outcome `runCaptured`'s final `waitExit` reports instead of asking, for the arms (a leader
/// reaped elsewhere) with no natural trigger. Null outside tests.
var wait_exit_fault: if (builtin.is_test) ?ExitOutcome else void = if (builtin.is_test) null else {};

fn writeInput(io: Io, child: *std.process.Child, input: []const u8) !void {
    if (comptime builtin.is_test) if (stdin_write_fault) |e| return e;
    try child.stdin.?.writeStreamingAll(io, input);
}

/// Runs `argv` as the leader of its own group, reads its stdout and stderr to EOF under each stream's
/// policy, and waits for it to exit, all bounded by one deadline and `opts.cancel`. The group is ENDED on
/// every way out (success, a deadline, a cancel, a byte limit, any error): a child that closes its stdio
/// and keeps a descendant running, or one that fails mid-read, leaves nothing behind, which a bare
/// `child.kill` (the leader only) cannot promise. EOF on both pipes is not an exit, so the final wait is
/// bounded too. A deadline or a cancel is data (`timed_out`, `cancelled`), never an error; output read
/// so far is returned either way.
pub fn runCaptured(gpa: Allocator, io: Io, argv: []const []const u8, opts: CapturedOptions) !Captured {
    if (opts.input) |input| if (input.len > max_input_bytes) return error.InputTooLarge;
    var spawned = try platform.spawnGroupLeader(io, .{
        .argv = argv,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = opts.env,
        .stdin = if (opts.input != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const child = &spawned.child;
    const leader = spawned.leader;
    if (comptime builtin.is_test) last_leader = leader;
    defer child.kill(io); // runs last: reaps the leader once the group is gone; a no-op if already reaped

    if (opts.input) |input| {
        // Only the write is covered here: the group-ending defer below needs the reads set up first (it must run
        // before their cleanup), so a failed write ends the group itself, and no grandchild outlives the call.
        errdefer endGroup(leader, opts.end);
        // Written before anything is read, so it must fit the pipe the child has not started draining: a
        // child that fills its own stdout first would otherwise deadlock against this write.
        writeInput(io, child, input) catch |e| switch (e) {
            error.BrokenPipe => {}, // the child exited without reading it: its failure to report
            else => return e,
        };
        child.stdin.?.close(io);
        child.stdin = null;
    }

    var mr_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer deinitReads(io, &mr);
    // Declared after the reads' cleanup, so it runs BEFORE it on every exit: the group is ended first,
    // and the cleanup then has nothing left holding a pipe (a leader's `child.kill` reaches no further).
    var group_ended = false; // once the leader is reaped its pid may be reused, so the group is not signalled again
    defer if (!group_ended) endGroup(leader, opts.end);

    var streams = [2]StreamState{ .{ .policy = opts.stdout }, .{ .policy = opts.stderr } };
    errdefer for (&streams) |*st| if (st.kept) |k| gpa.free(k);

    const deadline = opts.timeout.toDeadline(io);
    var timed_out = false;
    var cancelled = false;
    var stopped = false;
    read_loop: while (true) {
        const tick = Tick.next(io, deadline, opts.cancel != null);
        mr.fill(64, tick.timeout) catch |err| switch (err) {
            error.EndOfStream => break :read_loop,
            error.Timeout => {
                if (opts.cancel) |c| if (c.isRequested(c.ctx)) {
                    cancelled = true;
                    break :read_loop;
                };
                if (tick.at_deadline) {
                    timed_out = true;
                    break :read_loop;
                }
                continue :read_loop;
            },
            else => |e| return e,
        };
        if (opts.cancel) |c| if (c.isRequested(c.ctx)) {
            cancelled = true;
            break :read_loop;
        };
        // A child that never stops writing never makes `fill` time out, so the deadline is checked here too.
        if (timeoutMs(io, deadline) == 0) {
            timed_out = true;
            break :read_loop;
        }
        for (&streams, 0..) |*st, i| {
            if (try st.apply(gpa, mr.reader(i))) {
                stopped = true;
                break :read_loop;
            }
        }
    }

    // An early stop ends the group and the pending reads BEFORE the output is taken: the kernel owns a
    // pending read's buffer and `toOwnedSlice` frees it (`settleReads`). A clean EOF has none pending.
    if (timed_out or cancelled or stopped) {
        settleReads(io, &mr, leader, opts.end);
    } else {
        try mr.checkAnyError();
    }

    const stdout = try streams[0].take(gpa, &mr, 0);
    errdefer gpa.free(stdout);
    const stderr = try streams[1].take(gpa, &mr, 1);
    errdefer gpa.free(stderr);

    // EOF on both pipes is not an exit (a child can close its stdio and run on), so this wait is held to
    // the same deadline and cancel. A child still running at either leaves via the group end above or
    // below.
    var term: ?std.process.Child.Term = null;
    if (!(timed_out or cancelled or stopped)) switch (if (comptime builtin.is_test) (wait_exit_fault orelse try waitExit(child, io, deadline, opts.cancel)) else try waitExit(child, io, deadline, opts.cancel)) {
        .exited => {
            // The leader has exited but is not reaped, so its pid still names its group and no other: end
            // what it left behind NOW, before `wait` frees the pid for reuse.
            endGroup(leader, opts.end);
            group_ended = true;
            term = try child.wait(io);
        },
        .already_reaped => {
            // The leader was reaped by someone else: its status is gone (`wait` would assert on a null id
            // or fail ECHILD), and its pid is no longer ours to signal by. `term` stays null.
            group_ended = true;
        },
        .timed_out => timed_out = true,
        .cancelled => cancelled = true,
    };

    return .{
        .term = term,
        .stdout = stdout,
        .stderr = stderr,
        .timed_out = timed_out,
        .cancelled = cancelled,
        .stdout_dropped = streams[0].dropped,
        .stderr_dropped = streams[1].dropped,
        .leader = leader,
    };
}

fn endGroup(leader: platform.GroupLeader, end: GroupEnd) void {
    switch (end) {
        .terminate => platform.terminateGroup(leader),
        .kill => platform.killGroup(leader),
    }
}

/// Runs a Windows PE directly (WSL's own interop, never a shell): refuses a relative `exe`, anything
/// without an `MZ` header, and anything whose REAL resolved path is not on `opts.allowlist`, composes
/// `WSLENV` itself from `env`'s keys (a caller-supplied `WSLENV` entry, or an invalid/duplicate key,
/// is refused), and translates every `.path`-tagged arg/env value with `wslpath -w`. Bounded by
/// `timeout` as a REAL total bound (review finding 8), never discarding output already captured when
/// the bound or a byte limit cuts a read short.
pub fn runWindowsExe(gpa: Allocator, io: Io, opts: WindowsRunOptions) !WindowsRunResult {
    // Review finding 10 (the floor: realpath + an absolute-exe requirement). Without requiring
    // `exe` absolute, a relative name is MZ-checked relative to cwd but resolved via PATH by the
    // underlying spawn, so the file checked is not the file run. `real_exe` (not the raw
    // `opts.exe`) is what every check below inspects AND what is actually exec'd, so a symlink or a
    // `..`-laundered path is checked -- and matched against the allowlist -- by its REAL target,
    // never the literal path given.
    if (!Io.Dir.path.isAbsolute(opts.exe)) return error.ExeNotAbsolute;
    const real_exe = try platform.realPathAlloc(gpa, io, opts.exe);
    defer gpa.free(real_exe);

    if (!try hasMzHeader(io, real_exe)) return error.NotAWindowsExecutable;
    // RULED 01M2VMXA1N (2026-09-20): an allowlist of executables `exe_run` may launch, checked
    // against `real_exe` by exact match -- `opts.allowlist` entries are caller-resolved absolute real
    // paths (`config.exeAllowlistFor`'s contract), so a name, a rename, a symlink, or a byte-patched
    // PE version resource cannot walk around this: none of them change what `real_exe` resolves to.
    // Empty is default-deny, never default-allow (this module's own doc comment on
    // `WindowsRunOptions.allowlist`).
    if (!isAllowlisted(real_exe, opts.allowlist)) return error.ExeNotAllowlisted;

    // Review finding 9: an env key must be individually valid AND unique among `opts.env` before
    // any of it is composed into a Linux env line or a WSLENV entry.
    for (opts.env) |e| {
        if (std.ascii.eqlIgnoreCase(e.key, "WSLENV")) return error.EnvKeyWslenvReserved;
        if (!validEnvKey(e.key)) return error.EnvKeyInvalid;
    }
    for (opts.env, 0..) |e, i| {
        // Case-insensitive on both hosts: natively Windows folds case (the child would see only the
        // later one), and interop merges by its own rule, so neither spelling pair can mean two variables.
        for (opts.env[0..i]) |prior| if (std.ascii.eqlIgnoreCase(prior.key, e.key)) return error.EnvKeyDuplicate;
    }

    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |s| gpa.free(s);
        owned.deinit(gpa);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, real_exe);
    for (opts.args) |a| switch (a) {
        .text => |t| try argv.append(gpa, t),
        .path => |p| {
            const w = try translateWindowsPath(gpa, io, p);
            try owned.append(gpa, w);
            try argv.append(gpa, w);
        },
    };

    var env_names: std.ArrayList([]const u8) = .empty;
    errdefer env_names.deinit(gpa);

    // Review finding 7 (RISK): ALWAYS build an explicit map, even when `opts.env` is empty, rather
    // than passing `environ_map: null` (which means "inherit this server's whole environment,
    // WSLENV included" -- the invisible-crossing class the rule exists to kill). Measured
    // 2026-09-15 against a real Windows PE (`/mnt/c/Windows/System32/whoami.exe`) run through this
    // same WSL interop path: an EXPLICIT, EMPTY `environ_map` still launches the child successfully
    // ("newnuc\scott", matching every other variant tried) -- WSL interop needs no `WSL_INTEROP`,
    // `PATH`, or any other var present in the child's own environment to work, so "the environment
    // is exactly `env`" needs no extra plumbing added on top: an empty `env` now means an empty
    // CALLER contribution, not a full inherited one. (The child still starts from the user's default
    // Windows environment -- see `seedUserEnvironment` below.)
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    // The user's default Windows environment is the base on both hosts (WSL interop supplies it
    // there, `CreateEnvironmentBlock` here); the server's own environment is never inherited, and
    // the caller's `env` keys are layered on top, winning on a case-insensitive key match.
    try platform.seedUserEnvironment(&env_map);
    for (opts.env) |e| {
        const val = if (e.is_path) blk: {
            const w = try translateWindowsPath(gpa, io, e.value);
            try owned.append(gpa, w);
            break :blk w;
        } else e.value;
        try env_map.put(e.key, val);
        try env_names.append(gpa, e.key);
    }
    if (env_names.items.len != 0) {
        // Null on a native Windows host, whose child receives `env_map` directly.
        if (try platform.crossingEnv(gpa, env_names.items)) |wslenv| {
            try owned.append(gpa, wslenv);
            try env_map.put("WSLENV", wslenv);
        }
    }

    const run = try runCaptured(gpa, io, argv.items, .{
        .cwd = opts.cwd,
        .env = &env_map,
        .timeout = opts.timeout,
        .stdout = if (opts.stdout_limit.toInt()) |n| .{ .stop = n } else .{ .stop = std.math.maxInt(usize) },
        .stderr = if (opts.stderr_limit.toInt()) |n| .{ .stop = n } else .{ .stop = std.math.maxInt(usize) },
        .cancel = opts.cancel,
    });
    errdefer run.deinit(gpa);
    const image_name = try gpa.dupe(u8, Io.Dir.path.basename(real_exe));
    errdefer gpa.free(image_name);

    return .{
        .term = run.term,
        .stdout = run.stdout,
        .stderr = run.stderr,
        .timed_out = run.timed_out,
        .cancelled = run.cancelled,
        .truncated = run.anyDropped(),
        .env_passed = try env_names.toOwnedSlice(gpa),
        .image_name = image_name,
        .group_leader = run.leader,
    };
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

/// Copies the real `sleep` binary into `tmp` under a per-call unique basename
/// (`wbtest-sleep-<hex>`) and returns its absolute path (caller-owned). Used instead of spawning
/// the SYSTEM `sleep` directly wherever a test needs an EXACT name-match count: two nearly
/// back-to-back `/proc` scans for a system-wide name like "sleep" can disagree on a shared dev
/// host that has its own background `sleep` churn (measured live, 2026-09-15: 5 vs 4 matches
/// between `killByName`'s own two internal reads a moment apart) -- a name nothing else on the
/// host can possibly share removes the race (and the test-skips-when-busy escape hatch) entirely.
fn uniqueSleepCopyPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    const bytes = (try readWholeFile(gpa, io, ts.sleep_exe_path, 8 << 20)) orelse return error.SleepBinaryNotFound;
    defer gpa.free(bytes);
    const name = try gpa.print("wbtest-sleep-{d}-{d}{s}", .{ selfPid(), Io.Timestamp.now(io, .awake).nanoseconds, ts.exe_suffix });
    defer gpa.free(name);
    var f = try tmp.dir.createFile(io, name, .{ .permissions = .executable_file });
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return Io.Dir.path.join(gpa, &.{ dir_path, name });
}

test "isPatternShaped refuses glob/path/regex-shaped names and accepts a plain basename" {
    try testing.expect(isPatternShaped("qemu-system-*"));
    try testing.expect(isPatternShaped("a/b"));
    try testing.expect(isPatternShaped("a b"));
    try testing.expect(isPatternShaped(""));
    try testing.expect(!isPatternShaped("qemu-system-i386"));
    try testing.expect(!isPatternShaped("enixnet.exe"));
}

test "killByName refuses a pattern-shaped name before ever touching /proc" {
    const gpa = testing.allocator;
    const io = testing.io;
    const res = killByName(gpa, io, "sleep*", 1, .term, .none, null);
    try testing.expectError(error.PatternShapedName, res);
}

test "killByName: a name matching a different count than asserted signals nothing" {
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);

    // "sleep" matches at least our own child; asserting a deliberately wrong count (0) must
    // signal nothing and report what it actually found.
    const res = try killByName(gpa, io, ts.sleep_name, 0, .term, .none, null);
    defer gpa.free(res.matched);
    try testing.expect(res.outcome == .count_mismatch);
    try testing.expect(res.matched.len >= 1);

    // The child is still alive: a short non-blocking-shaped wait times out rather than reporting exit.
    const w = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w == .timed_out);
}

test "killByName: a name in another case matches on Windows (image names are case-insensitive) and not on Linux" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    // An asserted count no host has signals nothing and reports what matched, so the match rule is observable alone.
    const other_case = try gpa.dupe(u8, ts.sleep_name);
    defer gpa.free(other_case);
    for (other_case) |*c| c.* = if (ts.is_windows) std.ascii.toLower(c.*) else std.ascii.toUpper(c.*);
    const res = try killByName(gpa, io, other_case, 1 << 20, .term, .none, null);
    defer gpa.free(res.matched);
    try testing.expect(res.outcome == .count_mismatch);
    const found = std.mem.indexOfScalar(Pid, res.matched, pid) != null;
    try testing.expectEqual(ts.is_windows, found);
}

test "killByName: an exact count signals through pidfd_send_signal and reports exited/still_running" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A uniquely-named copy of `sleep`: nothing else on the host can ever share this basename, so
    // the exact-count assertion below cannot race against unrelated "sleep" churn the way matching
    // the real system-wide name did (measured live, 2026-09-15: 5 vs 4 between two nearly
    // simultaneous /proc scans on this shared dev host).
    const unique_path = try uniqueSleepCopyPath(gpa, io, &tmp);
    defer gpa.free(unique_path);
    const unique_name = Io.Dir.path.basename(unique_path);

    var argv_buf: [4][]const u8 = undefined;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgvExe(&argv_buf, unique_path, 5) });
    const pid = platform.childPid(child.id.?);

    const res = try killByName(gpa, io, unique_name, 1, .kill, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }, null);
    defer gpa.free(res.matched);
    try testing.expect(res.outcome == .signalled);
    defer gpa.free(res.outcome.signalled.signalled);
    defer gpa.free(res.outcome.signalled.exited);
    defer gpa.free(res.outcome.signalled.still_running);
    defer gpa.free(res.outcome.signalled.failed);
    try testing.expectEqual(@as(usize, 0), res.outcome.signalled.failed.len);
    try testing.expect(!res.outcome.signalled.cancelled);

    var found = false;
    for (res.outcome.signalled.exited) |p| if (p == pid) {
        found = true;
    };
    try testing.expect(found);
    try testing.expectEqual(@as(usize, 0), res.outcome.signalled.still_running.len);
    _ = child.kill(io); // reap (already dead; this just clears child.id)
}

test "killByName: more matches than one call can wait on is refused before anything is opened or signalled" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const unique_path = try uniqueSleepCopyPath(gpa, io, &tmp);
    defer gpa.free(unique_path);
    const unique_name = Io.Dir.path.basename(unique_path);

    const n = platform.max_wait_handles + 1;
    var children: std.ArrayList(std.process.Child) = .empty;
    defer {
        for (children.items) |*c| c.kill(io);
        children.deinit(gpa);
    }
    var argv_buf: [4][]const u8 = undefined;
    for (0..n) |_| try children.append(gpa, try std.process.spawn(io, .{
        .argv = ts.sleepArgvExe(&argv_buf, unique_path, 30),
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }));

    // The count is asserted correctly, so the refusal is the limit and not a mismatch.
    const res = try killByName(gpa, io, unique_name, n, .kill, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }, null);
    defer gpa.free(res.matched);
    try testing.expectEqual(@as(usize, n), res.matched.len);
    try testing.expect(res.outcome == .too_many_matches);
    // Nothing was signalled: every child is still running.
    for (children.items) |c| {
        const h = try platform.openHandle(platform.childPid(c.id.?), .wait);
        defer platform.closeHandle(h);
        try testing.expect(!try pollPidfd(io, h, .{ .duration = .{ .raw = .zero, .clock = .awake } }));
    }
}

test "killByName: a match that fails openCheckedPidfd (pid 1) refuses atomically, signalling nothing" {
    // POSIX-only: needs pid 1 (init), which always exists and is always refused; a Windows host
    // has no pid 1 (System is pid 4).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    // pid 1 always exists and always fails openCheckedPidfd's pid<=1 refusal -- a fact fixed for the
    // life of the boot, unlike a transient process COUNT, so this is not the host-load-dependent
    // class of flake a "how many X are running right now" assertion is. What varies by OS/
    // pid-namespace is pid 1's NAME (systemd/init/...), so that is read live, once, rather than
    // hardcoded; a hard assertion (not a skip) on finding at least one match keeps this from
    // silently no-op'ing if some environment ever fails to expose it.
    const pid1_name = blk: {
        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        for (procs) |p| if (p.pid == 1) break :blk try gpa.dupe(u8, p.name());
        break :blk try gpa.dupe(u8, "");
    };
    defer gpa.free(pid1_name);
    try testing.expect(pid1_name.len != 0);

    const procs = try listProcesses(gpa, io);
    var matched_count: usize = 0;
    for (procs) |p| if (std.mem.eql(u8, p.name(), pid1_name)) {
        matched_count += 1;
    };
    freeProcesses(gpa, procs);
    try testing.expect(matched_count >= 1);

    const res = try killByName(gpa, io, pid1_name, matched_count, .term, .none, null);
    defer gpa.free(res.matched);
    try testing.expect(res.outcome == .refused);
}

test "killByName: an exactly-asserted count signals the match, and waitDeadline observes the exit" {
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    const pid = platform.childPid(child.id.?);

    // Isolate this test's assertion from any OTHER "sleep" process that might be running on the
    // host by first proving our own pid is among the matches, then asserting that exact subset
    // count via a direct kill (killByName's count-matching is exercised above; here we exercise
    // the "count matches -> actually signals" arm without depending on the host's process table
    // being otherwise empty of "sleep").
    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    var found = false;
    for (procs) |p| if (p.pid == pid) {
        found = true;
    };
    try testing.expect(found);

    killPid(pid, .kill) catch {};
    const w = try waitDeadline(&child, io, .none);
    switch (w) {
        .term => |t| switch (t) {
            .signal => {},
            .exited => {}, // some platforms report an already-reaped child as exited
            else => return error.UnexpectedTerm,
        },
        .timed_out => return error.UnexpectedTimeout,
    }
}

test "waitDeadline: an unbounded wait observes a fast exit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.true_argv });
    const w = try waitDeadline(&child, io, .none);
    try testing.expect(w == .term);
}

test "waitDeadline: a bound shorter than the child's lifetime times out without killing it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    const w = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w == .timed_out);
    child.kill(io); // clean up: waitDeadline's contract never kills on our behalf
}

test "waitDeadline: TWO timeouts on the same child leave it waitable and killable (Opus review finding 2)" {
    // Regression for: the original Io.Select-raced waitDeadline cancelled a blocking `child.wait`
    // on every timeout, and Zig's Threaded childWaitPosix (0.16, unchanged in 0.17.1) nulls child.id
    // on that cancellation path WITHOUT reaping -- so a second waitDeadline call hit
    // `assert(child.id != null)` (a ReleaseSafe panic) and `child.kill` silently did nothing
    // (early-return on a null id),
    // orphaning the `sleep` as an unwaitable, unkillable zombie. This must FAIL before the pidfd
    // rebuild above: two back-to-back short timeouts, then a real kill-and-reap.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });

    const w1 = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w1 == .timed_out);
    try testing.expect(child.id != null); // the bug nulled this after the FIRST timeout

    const w2 = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w2 == .timed_out);
    try testing.expect(child.id != null); // and would have PANICKED getting here, pre-fix

    killPid(platform.childPid(child.id.?), .kill) catch {};
    const w3 = try waitDeadline(&child, io, .none);
    switch (w3) {
        .term => |t| switch (t) {
            .signal, .exited => {}, // reaped successfully either way
            else => return error.UnexpectedTerm,
        },
        .timed_out => return error.UnexpectedTimeout,
    }
}

test "killPid refuses pid 1, 0 and a negative pid (finding 3: -1/0 are broadcast/group signals)" {
    try testing.expectError(error.RefusedPidRange, killPid(1, .term));
    try testing.expectError(error.RefusedPidRange, killPid(0, .term));
    try testing.expectError(error.RefusedPidRange, killPid(-1, .term));
}

test "ProcessInfo.name(): a WSL interop process's real name is basename(argv[1]), not exe/argv[0]" {
    // Fabricated, not a live process -- name() is a pure function of already-populated fields, and
    // this shape was MEASURED live 2026-09-15 against a real `PING.EXE` interop process: readlink
    // /proc/<pid>/exe -> "/init" (the binfmt_misc interpreter for an MZ header), cmdline ->
    // ["/init", ts.system32("PING.EXE"), ts.system32("PING.EXE"), "-n", "8",
    // "127.0.0.1"].
    const argv = [_][]const u8{ "/init", ts.system32("PING.EXE"), ts.system32("PING.EXE"), "-n", "8", "127.0.0.1" };
    const p = ProcessInfo{
        .pid = 1234,
        .ppid = 1,
        .uid = 1000,
        .comm = "PING.EXE",
        .exe = "/init",
        .argv = &argv,
        .cwd = null,
        .start_time = null,
        .rss_kb = null,
        .state = null,
    };
    try testing.expectEqualStrings("PING.EXE", p.name());
}

test "ProcessInfo.name(): a sysvinit `/sbin/init splash` is named init, not splash; an init running a .exe is the interop shape" {
    const init_splash = ProcessInfo{
        .pid = 1,
        .ppid = 0,
        .uid = 0,
        .comm = "init",
        .exe = "/sbin/init",
        .argv = &.{ "/sbin/init", "splash" },
        .cwd = null,
        .start_time = null,
        .rss_kb = null,
        .state = null,
    };
    try testing.expectEqualStrings("init", init_splash.name());

    // The interpreter is not always at `/init`; its `argv[1]` is then a program with a `.exe` name.
    const relocated = ProcessInfo{
        .pid = 2,
        .ppid = 1,
        .uid = 0,
        .comm = "PING.EXE",
        .exe = "/usr/libexec/init",
        .argv = &.{ "/usr/libexec/init", "/mnt/c/Windows/System32/PING.exe", "-n", "2" },
        .cwd = null,
        .start_time = null,
        .rss_kb = null,
        .state = null,
    };
    try testing.expectEqualStrings("PING.exe", relocated.name());
}

test "ProcessInfo.name(): strips a kernel-appended \" (deleted)\" suffix, interop and ordinary alike" {
    const ordinary = ProcessInfo{
        .pid = 1,
        .ppid = 1,
        .uid = 0,
        .comm = "x",
        .exe = "/usr/bin/enixnet (deleted)",
        .argv = &.{},
        .cwd = null,
        .start_time = null,
        .rss_kb = null,
        .state = null,
    };
    try testing.expectEqualStrings("enixnet", ordinary.name());

    const argv = [_][]const u8{ "/init", "/mnt/c/tool.exe (deleted)" };
    const interop = ProcessInfo{
        .pid = 1,
        .ppid = 1,
        .uid = 0,
        .comm = "tool.exe",
        .exe = "/init",
        .argv = &argv,
        .cwd = null,
        .start_time = null,
        .rss_kb = null,
        .state = null,
    };
    try testing.expectEqualStrings("tool.exe", interop.name());
}

test "ProcessInfo.name(): a normal (non-interop) process is unaffected -- exe basename wins" {
    const p = ProcessInfo{
        .pid = 1,
        .ppid = 1,
        .uid = 0,
        .comm = "sleep",
        .exe = "/usr/bin/sleep",
        .argv = &.{ "sleep", "5" },
        .cwd = null,
        .start_time = null,
        .rss_kb = null,
        .state = null,
    };
    try testing.expectEqualStrings("sleep", p.name());
}

test "killPidChecked: refuses pid 1 and a start_time mismatch; a correct call signals and reports exited" {
    const gpa = testing.allocator;
    const io = testing.io;

    try testing.expectError(error.RefusedPidRange, killPidChecked(gpa, io, 1, .term, null, .none, null));

    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    const pid = platform.childPid(child.id.?);
    const real_start = (try startTime(gpa, io, pid)).?;

    try testing.expectError(error.RefusedStartTimeMismatch, killPidChecked(gpa, io, pid, .term, real_start + 999999, .none, null));
    try testing.expect((try startTime(gpa, io, pid)) != null); // still alive: the mismatch signalled nothing

    const res = try killPidChecked(gpa, io, pid, .kill, real_start, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }, null);
    try testing.expect(res.exited);
    try testing.expect(res.send_error == null);
    _ = child.kill(io); // reap (already dead; clears child.id)
}

test "killPidChecked: a process that has already exited (an unreaped zombie) is refused as gone, never reported signalled (A19)" {
    const linux = std.os.linux; // `doclint linux-reach` allows this in the test section only
    // POSIX-only: needs an unreaped zombie (Windows has none: a process is gone the moment it
    // exits) and a pidfd.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = ts.true_argv });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);
    // Not reaped: /proc/<pid> still answers (uid, ppid, start_time all readable) while the process
    // is dead -- the state in which its identity reads can no longer be trusted to name it once it
    // is reaped. The pidfd opened before the reads is readable, so the check must refuse.
    const fd = try openPidfd(pid, .signal);
    defer _ = linux.close(fd);
    try testing.expect(try pollPidfd(io, fd, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }));
    try testing.expect((try identity(gpa, io, pid)) != null);

    try testing.expectError(error.RefusedNoSuchProcess, killPidChecked(gpa, io, pid, .term, null, .none, null));
}

test "sendSignal: reports the errno of a failed delivery (ESRCH on a reaped process) and null for a delivered one (A19)" {
    const linux = std.os.linux; // `doclint linux-reach` allows this in the test section only
    // POSIX-only: needs pidfd_send_signal's ESRCH on a reaped task and a raw pidfd.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var live = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = live.kill(io);
    const live_fd = try openPidfd(platform.childPid(live.id.?), .signal);
    defer _ = linux.close(live_fd);
    try testing.expect(sendSignal(live_fd, .kill) == null);

    var gone = try spawn(io, gpa, .{ .argv = ts.true_argv });
    const gone_fd = try openPidfd(platform.childPid(gone.id.?), .signal);
    defer _ = linux.close(gone_fd);
    _ = try gone.wait(io); // reaped: the pidfd now names no task at all
    try testing.expectEqual(platform.SignalError.gone, sendSignal(gone_fd, .term).?);
}

/// Blocks until our child `pid` has actually entered a stop, as the kernel reports it to its parent
/// (`waitid(WSTOPPED | WNOWAIT)`, which leaves the report and the child untouched). `kill(SIGSTOP)`
/// only makes a stop PENDING: the child stops when it next runs its signal delivery. Until then a
/// SIGTERM sent to it is simply the lower-numbered pending signal, dequeued first, and kills it
/// (measured 2026-09-15, Enix 01M2K803M: 23 of 400 runs under a parallel `zig build test`, every one
/// reaped as CLD_KILLED by signal 15). Once stopped, a SIGTERM stays pending until SIGCONT.
fn waitUntilStopped(pid: Pid) !void {
    const linux = std.os.linux; // `doclint linux-reach` allows this in the test section only
    while (true) {
        var info = std.mem.zeroes(linux.siginfo_t);
        const rc = linux.waitid(.PID, pid, &info, linux.W.STOPPED | linux.W.NOWAIT, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return testing.expectEqual(@backingInt(linux.CLD.STOPPED), info.code),
            .INTR => continue,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

/// A `CancelCheck` that counts its calls and reports a request from call `request_from` on (0:
/// never), so a test can place the request strictly AFTER a wait has run a tick with none pending.
const CountingCancel = struct {
    calls: std.atomic.Value(u32) = .init(0),
    request_from: u32,

    fn check(self: *CountingCancel) CancelCheck {
        return .{ .ctx = self, .isRequested = struct {
            fn f(ctx: ?*anyopaque) bool {
                const c: *CountingCancel = @ptrCast(@alignCast(ctx.?));
                const n = c.calls.fetchAdd(1, .monotonic) + 1;
                return c.request_from != 0 and n >= c.request_from;
            }
        }.f };
    }
};

test "killPidChecked: a cancellation ends the grace wait promptly, with the process reported still running (A10)" {
    // POSIX-only: needs SIGSTOP, a stopped process that can never exit inside the grace;
    // Windows has no stop signal.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);
    // A stopped process holds a delivered SIGTERM pending until SIGCONT, so it outlives any grace
    // -- but only once the stop has TAKEN EFFECT, which `waitUntilStopped` proves. `child.kill`
    // sends SIGTERM and waits, which a stopped child would never answer: SIGKILL it first (declared
    // after, so it runs before).
    try std.posix.kill(pid, std.posix.SIG.STOP);
    defer std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    try waitUntilStopped(pid);

    // No request on the first check: that call proves the grace wait is armed and has polled a full
    // tick. The request arrives on the second, and must end the wait there.
    var cancel: CountingCancel = .{ .request_from = 2 };
    const start = Io.Timestamp.now(io, .awake);
    const res = try killPidChecked(gpa, io, pid, .term, null, .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } }, cancel.check());
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(res.send_error == null);
    try testing.expect(!res.exited);
    try testing.expect(res.cancelled);
    try testing.expectEqual(2, cancel.calls.load(.monotonic));
    try testing.expect(elapsed_ms < 2000);

    // Paired positive: without a request the same grace observes a real exit.
    var never: CountingCancel = .{ .request_from = 0 };
    var other = try spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
    defer _ = other.kill(io);
    const ok = try killPidChecked(gpa, io, platform.childPid(other.id.?), .kill, null, .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } }, never.check());
    try testing.expect(ok.exited);
    try testing.expect(!ok.cancelled);
}

test "waitDeadlineCancelable: bounded and cancelable even for a child that never exits, and still reports a real exit" {
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
    defer _ = child.kill(io);
    const start = Io.Timestamp.now(io, .awake);
    const w = try waitDeadlineCancelable(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } }, null);
    try testing.expect(w == .timed_out);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 3000);
    try testing.expect(child.id != null); // untouched: still waitable and killable

    var requested = std.atomic.Value(bool).init(true);
    const check: CancelCheck = .{ .ctx = &requested, .isRequested = struct {
        fn f(ctx: ?*anyopaque) bool {
            const r: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            return r.load(.acquire);
        }
    }.f };
    const c = try waitDeadlineCancelable(&child, io, .none, check);
    try testing.expect(c == .cancelled);

    var quick = try spawn(io, gpa, .{ .argv = ts.true_argv });
    const q = try waitDeadlineCancelable(&quick, io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }, check);
    // A child already dead is reaped and reported even with a request pending.
    try testing.expect(q == .term);
}

var eintr_signals: std.atomic.Value(u32) = .init(0);

fn eintrHandler(_: std.posix.SIG) callconv(.c) void {
    _ = eintr_signals.fetchAdd(1, .monotonic);
}

test "pollDeadline: an EINTR re-polls with the REMAINING time, never restarting the full timeout" {
    const linux = std.os.linux; // `doclint linux-reach` allows this in the test section only
    // POSIX-only: needs poll(2) interrupted by a signal (EINTR) and a pipe fd; the Windows wait
    // is WaitForMultipleObjects.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;

    var act: linux.Sigaction = .{ .handler = .{ .handler = eintrHandler }, .mask = linux.sigemptyset(), .flags = 0 };
    var old: linux.Sigaction = undefined;
    try testing.expectEqual(@as(usize, 0), linux.sigaction(.USR1, &act, &old));
    defer _ = linux.sigaction(.USR1, &old, null);

    var pipe_fds: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe2(&pipe_fds, .{ .CLOEXEC = true }));
    defer _ = linux.close(pipe_fds[0]);
    defer _ = linux.close(pipe_fds[1]);

    const Sender = struct {
        fn run(tid: linux.pid_t) void {
            const sleep_ts = linux.timespec{ .sec = 0, .nsec = 250 * std.time.ns_per_ms };
            for (0..2) |_| {
                _ = linux.nanosleep(&sleep_ts, null);
                _ = linux.tgkill(linux.getpid(), tid, .USR1);
            }
        }
    };
    eintr_signals.store(0, .release);
    const t = try std.Thread.spawn(.{}, Sender.run, .{linux.gettid()});
    defer t.join();

    // Nothing ever makes the read end readable: only the bound can end this. Two signals land at
    // ~250 ms and ~500 ms inside a 600 ms bound; restarting with the full 600 ms after each would
    // end near 1100 ms.
    var fds = [1]std.posix.pollfd{.{ .fd = pipe_fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    const start = Io.Timestamp.now(io, .awake);
    const n = try pollDeadline(io, &fds, .{ .duration = .{ .raw = .fromMilliseconds(600), .clock = .awake } });
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expectEqual(@as(usize, 0), n);
    try testing.expect(eintr_signals.load(.acquire) >= 1); // the interruption really happened
    try testing.expect(elapsed_ms >= 550);
    try testing.expect(elapsed_ms < 900);
}

test "readWholeFileBounded: content beyond the bound is reported truncated; content exactly at it is not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);

    const big = try gpa.alloc(u8, 10_000);
    defer gpa.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big", .data = big });
    try tmp.dir.writeFile(io, .{ .sub_path = "exact", .data = big[0..4096] });

    const big_path = try Io.Dir.path.join(gpa, &.{ dir, "big" });
    defer gpa.free(big_path);
    const over = (try readWholeFileBounded(gpa, io, big_path, 4096)).?;
    defer gpa.free(over.bytes);
    try testing.expect(over.truncated);
    try testing.expectEqual(@as(usize, 4096), over.bytes.len);

    const exact_path = try Io.Dir.path.join(gpa, &.{ dir, "exact" });
    defer gpa.free(exact_path);
    const at = (try readWholeFileBounded(gpa, io, exact_path, 4096)).?;
    defer gpa.free(at.bytes);
    try testing.expect(!at.truncated);
    try testing.expectEqual(@as(usize, 4096), at.bytes.len);
}

test "listProcesses: a command line longer than max_cmdline_bytes is flagged argv_truncated; an ordinary one is not" {
    // The long arm is POSIX-only: it needs a command line past 128 KiB per argument, which
    // CreateProcess cannot create (32,767 characters in all, far under `max_cmdline_bytes`), so on
    // Windows only the ordinary command line is checked: read from the PEB, not truncated.
    if (ts.is_windows) {
        const gpa = testing.allocator;
        const io = testing.io;
        var short = try spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
        defer _ = short.kill(io);
        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        for (procs) |p| if (p.pid == platform.childPid(short.id.?)) {
            try testing.expect(p.argv.len == 4);
            try testing.expect(!p.argv_truncated);
            return;
        };
        return error.TestUnexpectedResult;
    }
    const gpa = testing.allocator;
    const io = testing.io;

    // `sleep` sums its operands and accepts "000...0" as 0, so 12 x 100 KiB zero-strings (each under
    // the kernel's 128 KiB per-string cap, ~1.2 MiB together) still sleep 30 s.
    const zeros = try gpa.alloc(u8, 100_000);
    defer gpa.free(zeros);
    @memset(zeros, '0');
    var argv: [14][]const u8 = undefined;
    argv[0] = "sleep";
    argv[1] = "30";
    for (argv[2..]) |*a| a.* = zeros;
    var long = try spawn(io, gpa, .{ .argv = &argv });
    defer _ = long.kill(io);
    var short = try spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
    defer _ = short.kill(io);

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    var seen: u8 = 0;
    for (procs) |p| {
        if (p.pid == platform.childPid(long.id.?)) {
            try testing.expect(p.argv_truncated);
            seen += 1;
        } else if (p.pid == platform.childPid(short.id.?)) {
            try testing.expect(!p.argv_truncated);
            seen += 1;
        }
    }
    try testing.expectEqual(@as(u8, 2), seen);
}

test "parseIdentity: a status missing or mangling PPid/Uid is null, never uid 0 / ppid 0" {
    // POSIX-only: parses the Linux /proc/<pid>/status text.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try testing.expect(parseIdentity("Name:\tx\nPPid:\t42\n") == null);
    try testing.expect(parseIdentity("Name:\tx\nUid:\t1000\t1000\t1000\t1000\n") == null);
    try testing.expect(parseIdentity("PPid:\tbogus\nUid:\t1000\n") == null);
    try testing.expect(parseIdentity("PPid:\t42\nUid:\t\n") == null);
    const ok = parseIdentity("Name:\tx\nPPid:\t42\nUid:\t1000\t1000\t1000\t1000\n").?;
    try testing.expectEqual(@as(Pid, 42), ok.ppid);
    try testing.expectEqual(@as(std.posix.uid_t, 1000), ok.uid);
}

test "listProcesses finds our own spawned child by exact exe basename" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(1) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    var found: ?ProcessInfo = null;
    for (procs) |p| if (p.pid == pid) {
        found = p;
    };
    try testing.expect(found != null);
    const f = found.?;
    if (ts.is_windows) {
        // Image names are case-insensitive; `argv` is the command line the spawn wrote, read back from
        // the child's PEB and split (`ping -n 2 127.0.0.1`).
        try testing.expect(std.ascii.eqlIgnoreCase(f.name(), ts.sleep_name));
        try testing.expectEqual(@as(usize, 4), f.argv.len);
        try testing.expect(std.ascii.eqlIgnoreCase(f.argv[0], "ping"));
        try testing.expectEqualStrings("-n", f.argv[1]);
        try testing.expectEqualStrings("127.0.0.1", f.argv[3]);
        return;
    }
    try testing.expect(f.argv.len >= 1);
    try testing.expectEqualStrings("sleep", Io.Dir.path.basename(f.argv[0]));
    if (f.exe) |e| try testing.expectEqualStrings("sleep", Io.Dir.path.basename(e));
}

test "readProcFileBounded: a pid that vanishes mid-READ is Absent, never std's unexpected-errno diagnostic" {
    // POSIX-only: reads /proc/<pid>/* with an injected read fault.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The failure this names cannot be raced into existence on demand: it needs the process to die
    // between the `open` and the `read` of an already-open `/proc/<pid>/...` file, which is why the
    // errno is injected. It flows through `readChunkRaw`'s real classification switch, so this
    // asserts the same arm a live race takes. Before the fix the read went through
    // `Io.File.readStreaming`, which hands an errno it does not know to `std.posix.unexpectedErrno`
    // -- a stack dump on stderr and `error.Unexpected`, i.e. `ReadFailed` here (Enix 01M2KQQP8).
    const gpa = testing.allocator;
    const io = testing.io;

    // Paired positive: with nothing armed, the same call reads our own live process in full.
    const live = try readProcFileBounded(gpa, io, selfPid(), "comm", 256);
    defer gpa.free(live.bytes);
    try testing.expect(live.bytes.len > 0);
    try testing.expect(!live.truncated);

    // Every errno that means "gone, or not ours", each asserted by name rather than as a catch-all.
    for ([_]std.posix.E{ .SRCH, .NOENT, .ACCES, .PERM }) |e| {
        setReadFaultForTest(.{ .path_needle = "/comm", .errno = e });
        defer setReadFaultForTest(null);
        try testing.expectError(error.Absent, readProcFileBounded(gpa, io, selfPid(), "comm", 256));
    }

    // And the negative's own negative: an errno that is NOT a vanished pid stays a real failure,
    // so `Absent` cannot be passing by swallowing everything.
    {
        setReadFaultForTest(.{ .path_needle = "/comm", .errno = .IO });
        defer setReadFaultForTest(null);
        try testing.expectError(error.ReadFailed, readProcFileBounded(gpa, io, selfPid(), "comm", 256));
    }
}

test "listProcesses: a pid that vanishes mid-walk is omitted, at either read, and every live pid is still reported in full" {
    // POSIX-only: walks /proc with an injected read fault; the Windows table is one Toolhelp
    // snapshot.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const contains = struct {
        fn f(procs: []const ProcessInfo, want: Pid) bool {
            for (procs) |p| if (p.pid == want) return true;
            return false;
        }
    }.f;

    // Paired positive, and what makes the two omissions below mean anything: unharmed, the walk
    // reports this child.
    {
        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        try testing.expect(contains(procs, pid));
    }

    // A pid can vanish between ANY two reads of the walk, so both the first read (`status`) and a
    // later one (`comm`, reached only after `status` already succeeded) are driven. The trailing
    // '/' keeps the needle from also matching a pid this one is a prefix of.
    var needle_buf: [64]u8 = undefined;
    const at_first_read = try std.mem.print(&needle_buf, "/proc/{d}/", .{pid});
    var comm_buf: [64]u8 = undefined;
    const at_later_read = try std.mem.print(&comm_buf, "/proc/{d}/comm", .{pid});

    for ([_][]const u8{ at_first_read, at_later_read }) |needle| {
        setReadFaultForTest(.{ .path_needle = needle, .errno = .SRCH });
        defer setReadFaultForTest(null);

        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);

        // The vanished pid is omitted...
        try testing.expect(!contains(procs, pid));
        // ...and the walk still returns the other processes, ours among them, in full -- not a
        // truncated list that stopped at the ESRCH, and not a nameless placeholder row.
        try testing.expect(procs.len > 1);
        var self_seen = false;
        for (procs) |p| {
            if (p.pid != selfPid()) continue;
            self_seen = true;
            try testing.expectEqual(selfUid(), p.uid);
            try testing.expect(p.argv.len >= 1);
            try testing.expect(p.start_time != null);
        }
        try testing.expect(self_seen);
    }
}

test "readProcFileBounded: an allocator failure is OutOfMemory, a vanished pid is Absent -- the same call, the same pid, the same leaf, two classes (Enix 01M2KRTY7)" {
    // POSIX-only: reads /proc/<pid>/* with an injected read fault.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The discriminating pair, at the site where the classes are decided. Before the fix an
    // allocation failure inside the read came out as `error.ReadFailed`, which `listProcesses` skips
    // exactly as it skips a vanished pid -- so "the pid is gone" and "this machine is out of memory"
    // were the same observation. Everything below drives ONE call shape so the only variable is which
    // fault is armed.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    // Paired positive: unharmed, the read returns this pid's real `status` in full.
    {
        const live = try readProcFileBounded(gpa, io, pid, "status", 64 * 1024);
        defer gpa.free(live.bytes);
        try testing.expect(live.bytes.len > 0);
        try testing.expect(std.mem.find(u8, live.bytes, "PPid:") != null);
    }

    // The allocator fails on its first allocation, which is the growth of the read buffer INSIDE
    // this read -- `error.OutOfMemory`, never `ReadFailed` and never a successful empty read.
    {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        const failing_gpa = failing.allocator();
        try testing.expectError(error.OutOfMemory, readProcFileBounded(failing_gpa, io, pid, "status", 64 * 1024));
        // The failure was induced, not merely absent: without this the expectError above could pass
        // on an error raised before the allocator was ever reached.
        try testing.expect(failing.has_induced_failure);
    }

    // Same call, same pid, same leaf -- a vanished pid instead of a failed allocator. Still
    // `Absent`, so the fix above did not collapse the two classes in the other direction.
    {
        var needle: [64]u8 = undefined;
        const path = try std.mem.print(&needle, "/proc/{d}/status", .{pid});
        setReadFaultForTest(.{ .path_needle = path, .errno = .SRCH });
        defer setReadFaultForTest(null);
        try testing.expectError(error.Absent, readProcFileBounded(gpa, io, pid, "status", 64 * 1024));
    }
}

test "listProcesses: an allocation failure inside a per-pid read propagates, where a vanished pid is skipped (Enix 01M2KRTY7)" {
    // POSIX-only: walks /proc with an injected read fault; the Windows table is one Toolhelp
    // snapshot.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The consequence of the class split above, at the level that matters: `process_kill`'s `count`
    // is an ASSERTION evaluated against this table (docs/server.md), so a table shortened by memory
    // pressure makes that assertion compare against an under-count -- a kill refused, or aimed, on
    // the strength of processes that were never absent.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const contains = struct {
        fn f(procs: []const ProcessInfo, want: Pid) bool {
            for (procs) |p| if (p.pid == want) return true;
            return false;
        }
    }.f;

    // Paired positive: with a healthy allocator this pid is in the table, in full.
    {
        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        var found: ?ProcessInfo = null;
        for (procs) |p| if (p.pid == pid) {
            found = p;
        };
        try testing.expect(found != null);
        try testing.expectEqualStrings("sleep", found.?.name());
        try testing.expect(found.?.argv.len >= 1);
        try testing.expect(found.?.start_time != null);
    }

    // The negative. `fail_index = 0` fails the FIRST allocation the walk makes, which is the read
    // buffer of the first pid's `/proc/<pid>/status` -- an allocation inside a per-pid read. Before
    // the fix that became `ReadFailed`, the pid was skipped, and (the allocator staying failed from
    // then on) every remaining pid was skipped too: the call SUCCEEDED, returning an empty table.
    {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        const failing_gpa = failing.allocator();
        try testing.expectError(error.OutOfMemory, listProcesses(failing_gpa, io));
        try testing.expect(failing.has_induced_failure);
    }

    // The discriminating arm: an ESRCH at that same per-pid read is still SKIPPED, and the walk
    // still returns everything else. The two classes have to stay distinguishable in both
    // directions, or the fix has only moved which one is wrong.
    {
        var needle: [64]u8 = undefined;
        const path = try std.mem.print(&needle, "/proc/{d}/status", .{pid});
        setReadFaultForTest(.{ .path_needle = path, .errno = .SRCH });
        defer setReadFaultForTest(null);

        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        try testing.expect(!contains(procs, pid));
        try testing.expect(contains(procs, selfPid()));
        try testing.expect(procs.len > 1);
    }
}

test "readPebStrings (Windows): an allocation failure at any point of the PEB read is OutOfMemory and leaks nothing" {
    // POSIX-only counterpart: the `/proc` walk above.
    if (!ts.is_windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(10) });
    defer _ = child.kill(io);

    // Paired positive: healthy, the child's argv came out of the PEB (so the path under test ran).
    {
        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        var found = false;
        for (procs) |p| if (p.pid == platform.childPid(child.id.?)) {
            try testing.expectEqual(@as(usize, 4), p.argv.len);
            found = true;
        };
        try testing.expect(found);
    }

    // The table walk allocates for hundreds of processes before (and between) the PEB reads, so a
    // fail-index sweep of `listProcesses` never reaches them for a child of ours. Sweep the reader
    // itself on our own child, whose PEB is readable: every index below the allocations it makes must
    // surface as `OutOfMemory` (`testing.allocator` proves nothing leaked on the way out), until one
    // index lets it succeed.
    const pid = platform.childPid(child.id.?);
    var induced: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = i });
        if (platform.impl.readPebStrings(failing.allocator(), pid)) |peb| {
            defer {
                for (peb.argv) |a| failing.allocator().free(a);
                failing.allocator().free(peb.argv);
                if (peb.cwd) |c| failing.allocator().free(c);
            }
            try testing.expect(!failing.has_induced_failure);
            try testing.expectEqual(@as(usize, 4), peb.argv.len); // the read really ran to the end
            try testing.expect(peb.cwd != null);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(failing.has_induced_failure);
            induced += 1;
        }
        try testing.expect(i < 64); // far more than the reader allocates: it is not terminating
    }
    try testing.expect(induced >= 3); // cwd string, command-line string, argv pieces at least
}

test "identity/statFields/openCheckedPidfd: an allocator failure is an error, never the null that reads as 'no such process' (Enix 01M2KRTY7)" {
    const linux = std.os.linux; // `doclint linux-reach` allows this in the test section only
    // POSIX-only: asserts on the Linux /proc reads and a raw pidfd.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The `?`-returning readers are where the ripple lands, and they had the same defect in a form
    // that is worse than a short table: `openCheckedPidfd` turned a null into `RefusedNoSuchProcess`,
    // so an OOM refused a kill by CLAIMING the target did not exist.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    // Paired positive: healthy, all three describe the live child.
    try testing.expect((try identity(gpa, io, pid)) != null);
    try testing.expectEqual(selfPid(), (try identity(gpa, io, pid)).?.ppid);
    try testing.expect((try statFields(gpa, io, pid)) != null);
    {
        const fd = try openCheckedPidfd(gpa, io, pid, null);
        _ = linux.close(fd);
    }

    for ([_]enum { identity_call, stat_call, checked_pidfd }{ .identity_call, .stat_call, .checked_pidfd }) |which| {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        const failing_gpa = failing.allocator();
        switch (which) {
            .identity_call => try testing.expectError(error.OutOfMemory, identity(failing_gpa, io, pid)),
            .stat_call => try testing.expectError(error.OutOfMemory, statFields(failing_gpa, io, pid)),
            // Not `RefusedNoSuchProcess`: the process is right there.
            .checked_pidfd => try testing.expectError(error.OutOfMemory, openCheckedPidfd(failing_gpa, io, pid, null)),
        }
        try testing.expect(failing.has_induced_failure);
    }
}

test "listProcesses reports a live start_time/rss/state for our own spawned child" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(1) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    var found: ?ProcessInfo = null;
    for (procs) |p| if (p.pid == pid) {
        found = p;
    };
    try testing.expect(found != null);
    const f = found.?;
    try testing.expect(f.start_time != null);
    try testing.expect(f.rss_kb != null);
    try testing.expect(f.state != null);
    // A freshly-spawned "sleep" is running or sleeping, never a zombie/stopped state.
    try testing.expect(f.state.? == 'R' or f.state.? == 'S');
}

test "listProcesses: an allocation failure mid-entry frees that pid's own comm/exe/cwd/argv too, not just the entries already appended (review finding 23, the leak half)" {
    // Before the fix, `comm`/`exe`/`cwd`/`argv_list` for the pid CURRENTLY being read were only
    // reachable from `out.items` once `out.append` succeeded -- if `out.append` itself was what
    // failed (growing the list), that one pid's own allocations were never in `out.items` for the
    // function's top-level `errdefer` to find, and leaked silently ("listProcesses leaks on OOM
    // paths"). Sweeping `fail_index` across a real (nondeterministic-length) `/proc` scan and
    // relying on `testing.allocator`'s own leak check at teardown is the regression signal --
    // whether a given `fail_index` makes the whole call fail or happens to land past every
    // allocation it ever makes (a clean success), nothing may be left unfreed either way.
    //
    // The sweep ALSO asserts the disposition now, which it did not before (Enix 01M2KRTY7). It used
    // to accept either outcome at every index -- `else |_| {}` -- so it passed just as happily when
    // an induced failure was swallowed into a skipped pid as when it propagated, and the OOM defect
    // lived under a green FailingAllocator test for exactly that reason. The two arms below are the
    // whole claim: a SUCCESS may not have induced a failure (a table returned after the allocator
    // said no is a SHORT table), and a FAILURE is `error.OutOfMemory` and nothing else.
    const gpa = testing.allocator;
    const io = testing.io;
    var oom_seen: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 200) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const failing_gpa = failing.allocator();
        if (listProcesses(failing_gpa, io)) |procs| {
            freeProcesses(failing_gpa, procs);
            try testing.expect(!failing.has_induced_failure);
        } else |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            oom_seen += 1;
        }
    }
    // `/proc` on any live host has far more than 200 allocations' worth of entries, so every index
    // in this range lands inside the walk; without this the two arms above could both be vacuous.
    try testing.expect(oom_seen > 0);
}

test "statFields/startTime: a value for a live process, null once it is gone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    const pid = platform.childPid(child.id.?);

    try testing.expect((try startTime(gpa, io, pid)) != null);
    const st = (try statFields(gpa, io, pid)).?;
    try testing.expect(st.start_time != 0);

    killPid(pid, .kill) catch {};
    _ = try waitDeadline(&child, io, .none);
    try testing.expect((try startTime(gpa, io, pid)) == null);
}

test "identity: matches listProcesses' own uid/ppid for our spawned child" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(1) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const id = (try identity(gpa, io, pid)).?;
    try testing.expectEqual(selfPid(), id.ppid); // we are the direct parent

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    for (procs) |p| if (p.pid == pid) {
        try testing.expectEqual(id.uid, p.uid);
        try testing.expectEqual(id.ppid, p.ppid);
    };
}

test "selfAndAncestors starts with our own pid and walks up to pid 1" {
    const gpa = testing.allocator;
    const io = testing.io;
    const chain = try selfAndAncestors(gpa, io);
    defer gpa.free(chain);
    try testing.expect(chain.len >= 1);
    try testing.expectEqual(selfPid(), chain[0]);
    // Linux chains end at init; a Windows chain ends at whichever ancestor has no live parent.
    if (!ts.is_windows) try testing.expectEqual(@as(Pid, 1), chain[chain.len - 1]);
}

test "waitPidExit: a pid that never existed is no_such_process, not an instant success" {
    const io = testing.io;
    const outcome = try waitPidExit(io, 2_000_000_000, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expectEqual(PidWaitOutcome.no_such_process, outcome);
}

test "waitPidExit: exited when the process exits before the deadline" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.brief_argv });
    const pid = platform.childPid(child.id.?);
    const outcome = try waitPidExit(io, pid, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expectEqual(PidWaitOutcome.exited, outcome);
    _ = try waitDeadline(&child, io, .none); // reap
}

test "waitPidExit: timed_out (data, not an error) when the process outlives the bound" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    const pid = platform.childPid(child.id.?);
    const outcome = try waitPidExit(io, pid, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } });
    try testing.expectEqual(PidWaitOutcome.timed_out, outcome);
    _ = child.kill(io); // kill() itself reaps -- a further waitDeadline would assert on child.id
}

test "spawn: explicit env replaces rather than layers, and cwd is honored" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);

    try ts.skipIfUnc(io, tmp.dir); // cmd.exe falls back to C:\Windows when its cwd is a UNC path
    var child = try spawn(io, gpa, .{
        .argv = if (ts.is_windows)
            &.{ "cmd", "/c", "echo %ONLY_VAR%> out.txt & cd >> out.txt" }
        else
            &.{ "sh", "-c", "echo \"$ONLY_VAR\" > out.txt; pwd >> out.txt" },
        .cwd = dir_path,
        .env = &.{"ONLY_VAR=hello"},
        .stdout = .ignore,
    });
    const w = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expect(w == .term);

    const text = try tmp.dir.readFileAlloc(io, "out.txt", gpa, .limited(4096));
    defer gpa.free(text);
    try testing.expect(std.mem.find(u8, text, "hello") != null);
    try testing.expect(std.mem.find(u8, text, dir_path) != null);
}

test "hasMzHeader distinguishes a PE from an ordinary file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake.exe", .data = "MZ\x90\x00 the rest of a PE header" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.txt", .data = "not a PE at all" });

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const exe_path = try Io.Dir.path.join(testing.allocator, &.{ dir_path, "fake.exe" });
    defer testing.allocator.free(exe_path);
    const txt_path = try Io.Dir.path.join(testing.allocator, &.{ dir_path, "plain.txt" });
    defer testing.allocator.free(txt_path);

    try testing.expect(try hasMzHeader(io, exe_path));
    try testing.expect(!try hasMzHeader(io, txt_path));
}

test "composeWslenv builds the /w-flagged colon-joined key list" {
    const gpa = testing.allocator;
    const out = try composeWslenv(gpa, &.{ "FOO", "BAR" });
    defer gpa.free(out);
    try testing.expectEqualStrings("FOO/w:BAR/w", out);
}

fn wslpathAvailable(io: Io) bool {
    if (ts.is_windows) return false; // `wslpath` is WSL's own tool; a Windows host's path is already its own
    Io.Dir.accessAbsolute(io, "/usr/bin/wslpath", .{}) catch return false;
    return true;
}

test "translateWindowsPath calls the real wslpath -w when this host has WSL interop" {
    const gpa = testing.allocator;
    const io = testing.io;
    if (!wslpathAvailable(io)) return error.SkipZigTest;
    const w = try translateWindowsPath(gpa, io, "/tmp");
    defer gpa.free(w);
    // A Windows-form path: either a drive letter ("C:\...") or a UNC root ("\\...").
    try testing.expect(w.len >= 2 and (w[1] == ':' or (w[0] == '\\' and w[1] == '\\')));
}

test "translateWindowsPath: a wslpath failure frees run.stdout exactly once (review finding 4, BUG)" {
    // Before the fix, `errdefer gpa.free(run.stdout)` PLUS an explicit `gpa.free(run.stdout)` on
    // this exact path double-freed on every wslpath failure -- `testing.allocator` (a
    // `SafeAllocator`, which panics on a double free) brings the whole test binary down on this
    // path pre-fix; passing here (a clean `error.PathTranslationFailed`, no crash) is the
    // regression signal.
    const gpa = testing.allocator;
    const io = testing.io;
    if (!wslpathAvailable(io)) return error.SkipZigTest;
    // wslpath -w treats a leading '-' as an unknown flag rather than a path (measured: `wslpath -w
    // /nonexistent/path` still exits 0, since wslpath does pure string translation with no
    // filesystem check -- a flag-shaped argument is the reliable way to make the real binary exit
    // non-zero on every host).
    const res = translateWindowsPath(gpa, io, "-not-a-real-flag");
    try testing.expectError(error.PathTranslationFailed, res);
}

fn realWindowsExe(io: Io) ?[]const u8 {
    const p = ts.system32("whoami.exe");
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

test "runWindowsExe refuses a non-PE before ever consulting the allowlist, and refuses a valid PE that simply is not on it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notreally.exe", .data = "not a PE" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const not_pe = try Io.Dir.path.join(gpa, &.{ dir_path, "notreally.exe" });
    defer gpa.free(not_pe);

    try testing.expectError(error.NotAWindowsExecutable, runWindowsExe(gpa, io, .{ .exe = not_pe }));

    // A valid MZ header, and a deliberately BORING, non-shell-sounding name -- the point being
    // proved is that the allowlist refuses it purely for not being listed, never for what it is
    // called (the old deny-list only ever refused a program because its NAME matched; this refuses
    // one because it has no name on the list at all, an unnamed default-deny).
    try tmp.dir.writeFile(io, .{ .sub_path = "totally_ordinary_tool.exe", .data = "MZ fake header" });
    const ordinary = try Io.Dir.path.join(gpa, &.{ dir_path, "totally_ordinary_tool.exe" });
    defer gpa.free(ordinary);
    try testing.expectError(error.ExeNotAllowlisted, runWindowsExe(gpa, io, .{ .exe = ordinary }));
}

test "runWindowsExe refuses a caller-supplied WSLENV key" {
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, exe);
    defer gpa.free(real);
    const res = runWindowsExe(gpa, io, .{ .exe = exe, .allowlist = &.{real}, .env = &.{.{ .key = "WSLENV", .value = "FOO" }} });
    try testing.expectError(error.EnvKeyWslenvReserved, res);
}

test "runWindowsExe refuses an env key that is empty or contains '=', ':', '/', or NUL (review finding 9)" {
    // Before the fix, "A=B" corrupted the Linux env line into `A="B=v"`; "X/p" altered the
    // composed WSLENV flags; ":" split into two WSLENV entries; an empty key produced a bare "/w".
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, exe);
    defer gpa.free(real);
    const bad_keys = [_][]const u8{ "", "A=B", "X/p", "A:B", "A\x00B" };
    for (bad_keys) |k| {
        const res = runWindowsExe(gpa, io, .{ .exe = exe, .allowlist = &.{real}, .env = &.{.{ .key = k, .value = "v" }} });
        try testing.expectError(error.EnvKeyInvalid, res);
    }
}

test "runWindowsExe refuses two env entries naming the same key (review finding 9)" {
    // Before the fix, the second entry silently won in the built map while `env_passed` and the
    // composed WSLENV would still have listed the key twice.
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, exe);
    defer gpa.free(real);
    const res = runWindowsExe(gpa, io, .{ .exe = exe, .allowlist = &.{real}, .env = &.{
        .{ .key = "FOO", .value = "1" },
        .{ .key = "FOO", .value = "2" },
    } });
    try testing.expectError(error.EnvKeyDuplicate, res);

    // The same key in another case is the same variable to Windows, so it is a duplicate too.
    const cased = runWindowsExe(gpa, io, .{ .exe = exe, .allowlist = &.{real}, .env = &.{
        .{ .key = "TMP", .value = "a" },
        .{ .key = "tmp", .value = "b" },
    } });
    try testing.expectError(error.EnvKeyDuplicate, cased);
}

test "runWindowsExe refuses a relative exe outright (review finding 10's floor)" {
    // Before the fix, a relative `exe` was MZ-checked relative to cwd but resolved and exec'd via
    // PATH by the underlying spawn -- the file checked was never guaranteed to be the file run.
    const gpa = testing.allocator;
    const io = testing.io;
    const res = runWindowsExe(gpa, io, .{ .exe = "whoami.exe" });
    try testing.expectError(error.ExeNotAbsolute, res);
}

test "runWindowsExe checks the allowlist against a symlink's REAL target, never its own path (review finding 10's shape, now for the allowlist)" {
    // Before the deny-list inversion, the basename check ran on the LITERAL path given ("tool.exe",
    // never a refused shell name) even though `hasMzHeader` already follows the symlink to read the
    // real `cmd.exe`'s own bytes -- exactly the bypass finding 10 describes (`fs_cp` a real
    // interpreter to a new name, or -- as here -- point a symlink at one). The allowlist inherits the
    // same fix for free (`real_exe` is what both `hasMzHeader` and the allowlist compare against),
    // but the shape is worth a paired proof of its own: a symlink to something NOT allowlisted is
    // refused by its real target, and a symlink to something that IS allowlisted (by that same real
    // target, never the symlink's own path) launches -- a negative-only proof would not show the
    // allowlist actually admits anything (docs/debugging.md rule 5).
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "cmd.exe", .data = "MZ fake header" });
    const real_cmd = try Io.Dir.path.join(gpa, &.{ dir_path, "cmd.exe" });
    defer gpa.free(real_cmd);
    const link_path = try Io.Dir.path.join(gpa, &.{ dir_path, "tool.exe" });
    defer gpa.free(link_path);
    try ts.symLinkAbsolute(io, real_cmd, link_path, .{});

    // Negative: the symlink's OWN path is what a caller-supplied allowlist entry naming it (rather
    // than its real target) would be -- proving the check follows the symlink rather than accepting
    // a match on the literal path given.
    try testing.expectError(error.ExeNotAllowlisted, runWindowsExe(gpa, io, .{ .exe = link_path, .allowlist = &.{link_path} }));
    // Positive: the symlink's REAL target, allowlisted, admits it through the symlink.
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const link2 = try Io.Dir.path.join(gpa, &.{ dir_path, "whoami-link.exe" });
    defer gpa.free(link2);
    try ts.symLinkAbsolute(io, exe, link2, .{});
    const real_exe = try platform.realPathAlloc(gpa, io, exe);
    defer gpa.free(real_exe);
    const res = try runWindowsExe(gpa, io, .{ .exe = link2, .allowlist = &.{real_exe}, .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } } });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
    defer gpa.free(res.image_name);
    try testing.expect(res.term != null);
    try testing.expect(!res.timed_out);
    // The image that ran is the symlink's target, not the name the caller passed.
    try testing.expectEqualStrings(Io.Dir.path.basename(real_exe), res.image_name);
    try testing.expect(!std.mem.eql(u8, "whoami-link.exe", res.image_name));
}

// ── allowlist tests: the named bypasses the OLD deny-list missed, and a straight copy under a
// neutral name (01M2VMXA1N, carrier 01M2JQYN8) ────────────────────────────────────────────────────
//
// The old `shell_interpreters` deny-list carried exactly five names (`powershell.exe`, `pwsh.exe`,
// `cmd.exe`, `wsl.exe`, `bash.exe`). None of `forfiles.exe`, `mshta.exe` or Git-for-Windows `sh.exe`
// was ever in it, so `exe_run` would have launched any of them outright -- each is a real,
// off-the-shelf Windows program that reaches a shell with a command argument one hop away
// (`forfiles /c "cmd /c ..."`, `mshta vbscript:...`, `sh.exe -c ...`). These tests run the REAL
// binaries (skipped individually when a given one is not present on this host) through the NEW
// allowlist gate and show each is refused -- not because of what it is named, but purely for not
// being on the allowlist, which is the whole point of the inversion: no bypass list to keep pace
// with, because nothing is admitted without being named first.

fn realForfilesExe(io: Io) ?[]const u8 {
    const p = ts.system32("forfiles.exe");
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

fn realMshtaExe(io: Io) ?[]const u8 {
    const p = ts.system32("mshta.exe");
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

fn realGitBashShExe(io: Io) ?[]const u8 {
    const p = ts.git_bash_sh;
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

test "runWindowsExe refuses forfiles.exe, mshta.exe and Git-for-Windows sh.exe -- none was ever in the old deny-list, and none is on the allowlist either" {
    const gpa = testing.allocator;
    const io = testing.io;
    const candidates = [_]struct { name: []const u8, path_fn: *const fn (Io) ?[]const u8 }{
        .{ .name = "forfiles.exe", .path_fn = realForfilesExe },
        .{ .name = "mshta.exe", .path_fn = realMshtaExe },
        .{ .name = "git-bash sh.exe", .path_fn = realGitBashShExe },
    };
    var exercised: usize = 0;
    for (candidates) |c| {
        const path = c.path_fn(io) orelse continue;
        exercised += 1;
        const res = runWindowsExe(gpa, io, .{ .exe = path });
        testing.expectError(error.ExeNotAllowlisted, res) catch |e| {
            std.debug.print("{s} ({s}) was not refused as ExeNotAllowlisted\n", .{ c.name, path });
            return e;
        };
    }
    // A test that skips every candidate silently proves nothing (docs/debugging.md rule 5) -- this
    // host is WSL with real System32 access, so at least forfiles.exe and mshta.exe are expected.
    if (exercised == 0) return error.SkipZigTest;
}

fn realCmdExe(io: Io) ?[]const u8 {
    const p = ts.system32("cmd.exe");
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

fn realPowershellExe(io: Io) ?[]const u8 {
    const p = ts.powershell_exe;
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

test "runWindowsExe refuses a straight byte-copy of real cmd.exe/powershell.exe under a neutral name -- no metadata read needed, because it is simply not on the allowlist" {
    // Under the old deny-list this needed the PE `OriginalFilename` version-resource read (review
    // finding 10's remainder, 01M2JJYDS): a byte-copy under a neutral name defeats a basename check,
    // and the deny-list's own structural flaw was that a byte-patched `OriginalFilename` defeats that
    // metadata read too (RULED 01M2VMXA1N). The allowlist needs neither: a copy is refused for the
    // same reason ANY unlisted program is, whatever its bytes claim about themselves.
    const gpa = testing.allocator;
    const io = testing.io;
    const cmd_src = realCmdExe(io) orelse return error.SkipZigTest;
    const ps_src = realPowershellExe(io) orelse return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const cmd_copy = try Io.Dir.path.join(gpa, &.{ dir_path, "neutral_one.exe" });
    defer gpa.free(cmd_copy);
    const ps_copy = try Io.Dir.path.join(gpa, &.{ dir_path, "neutral_two.exe" });
    defer gpa.free(ps_copy);

    try Io.Dir.copyFileAbsolute(cmd_src, cmd_copy, io, .{ .replace = true });
    try Io.Dir.copyFileAbsolute(ps_src, ps_copy, io, .{ .replace = true });

    try testing.expectError(error.ExeNotAllowlisted, runWindowsExe(gpa, io, .{ .exe = cmd_copy }));
    try testing.expectError(error.ExeNotAllowlisted, runWindowsExe(gpa, io, .{ .exe = ps_copy }));
}

test "runWindowsExe runs a real Windows PE directly through WSL interop and captures its stdout" {
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, exe);
    defer gpa.free(real);

    const res = try runWindowsExe(gpa, io, .{ .exe = exe, .allowlist = &.{real}, .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } } });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
    defer gpa.free(res.image_name);
    try testing.expect(!res.timed_out);
    try testing.expect(res.term != null);
    try testing.expect(res.stdout.len > 0);
}

/// Whether `set`'s output has a line `KEY=value` (key case-insensitive, as on Windows).
fn setOutputHas(out: []const u8, key: []const u8, value: ?[]const u8) bool {
    var it = std.mem.tokenizeAny(u8, out, "\r\n");
    while (it.next()) |line| {
        if (line.len <= key.len or line[key.len] != '=') continue;
        if (!std.ascii.eqlIgnoreCase(line[0..key.len], key)) continue;
        return if (value) |v| std.mem.eql(u8, line[key.len + 1 ..], v) else true;
    }
    return false;
}

extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) i32;

test "runWindowsExe: the child starts from the user's default Windows environment (SystemRoot present), a caller key overrides a default one, and the server's own variables never cross" {
    const gpa = testing.allocator;
    const io = testing.io;
    const cmd = ts.system32("cmd.exe");
    Io.Dir.accessAbsolute(io, cmd, .{}) catch return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, cmd);
    defer gpa.free(real);

    // A server-only variable: set in THIS process before the spawn, never named in `env`.
    const server_only = std.unicode.utf8ToUtf16LeStringLiteral("WORKBENCH_SERVER_ONLY_PROBE");
    if (builtin.os.tag == .windows) {
        try testing.expect(SetEnvironmentVariableW(server_only, std.unicode.utf8ToUtf16LeStringLiteral("leak")) != 0);
    }
    defer if (builtin.os.tag == .windows) {
        _ = SetEnvironmentVariableW(server_only, null);
    };

    const args = [_]PathArg{ .{ .text = "/c" }, .{ .text = "set" } };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } };

    const plain = try runWindowsExe(gpa, io, .{ .exe = cmd, .allowlist = &.{real}, .args = &args, .timeout = timeout });
    defer gpa.free(plain.stdout);
    defer gpa.free(plain.stderr);
    defer gpa.free(plain.env_passed);
    defer gpa.free(plain.image_name);
    try testing.expect(setOutputHas(plain.stdout, "SystemRoot", null));
    // Windows only: a WSL host has no portable way to set a variable in this process, so the probe
    // would not exist and the assertion would pass vacuously.
    if (builtin.os.tag == .windows) try testing.expect(!setOutputHas(plain.stdout, "WORKBENCH_SERVER_ONLY_PROBE", null));
    try testing.expectEqual(@as(usize, 0), plain.env_passed.len);

    const over = try runWindowsExe(gpa, io, .{
        .exe = cmd,
        .allowlist = &.{real},
        .args = &args,
        .env = &.{.{ .key = "TMP", .value = "zzz" }},
        .timeout = timeout,
    });
    defer gpa.free(over.stdout);
    defer gpa.free(over.stderr);
    defer gpa.free(over.env_passed);
    defer gpa.free(over.image_name);
    try testing.expect(setOutputHas(over.stdout, "TMP", "zzz"));
    try testing.expect(setOutputHas(over.stdout, "SystemRoot", null));
    try testing.expectEqual(@as(usize, 1), over.env_passed.len);
    try testing.expectEqualStrings("TMP", over.env_passed[0]);

    // Natively the match is case-insensitive, as Windows' own: `Tmp` replaces `TMP`, never joins it.
    if (builtin.os.tag != .windows) return;
    const cased = try runWindowsExe(gpa, io, .{
        .exe = cmd,
        .allowlist = &.{real},
        .args = &args,
        .env = &.{.{ .key = "tMp", .value = "yyy" }},
        .timeout = timeout,
    });
    defer gpa.free(cased.stdout);
    defer gpa.free(cased.stderr);
    defer gpa.free(cased.env_passed);
    defer gpa.free(cased.image_name);
    try testing.expect(setOutputHas(cased.stdout, "TMP", "yyy"));
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, cased.stdout, "\r\n");
    while (it.next()) |line| if (line.len > 3 and std.ascii.eqlIgnoreCase(line[0..4], "tmp=")) {
        n += 1;
    };
    try testing.expectEqual(@as(usize, 1), n);
}

test "runWindowsExe: a timeout is a REAL total bound, and output already read is never discarded (review finding 8)" {
    const gpa = testing.allocator;
    const io = testing.io;
    Io.Dir.accessAbsolute(io, ts.system32("PING.EXE"), .{}) catch return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, ts.system32("PING.EXE"));
    defer gpa.free(real);

    const start = Io.Timestamp.now(io, .awake);
    const res = try runWindowsExe(gpa, io, .{
        .exe = ts.system32("PING.EXE"),
        .allowlist = &.{real},
        .args = &.{ .{ .text = "-n" }, .{ .text = "30" }, .{ .text = "127.0.0.1" } },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
    defer gpa.free(res.image_name);
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();

    try testing.expect(res.timed_out);
    try testing.expect(res.term == null);
    // BEFORE the fix, `opts.timeout` (a `.duration`) was handed straight to `fill` on every
    // iteration, re-anchoring "N seconds from now" at each read -- ping prints roughly once a
    // second, well inside the 2s bound, so the old code rode that renewal all the way to ping's
    // own ~29s run instead of stopping at 2s. This bound (generous, to absorb host scheduling
    // jitter) is what a fixed `.deadline` computed ONCE keeps this call well under.
    try testing.expect(elapsed_ms < 10_000);
    // AND the old code returned `stdout: &.{}` on ANY timeout, discarding real data the ping
    // process had already printed well within the 2-second bound.
    try testing.expect(res.stdout.len > 0);
}

test "deinitReads: a live child holding quiet pipes never holds the teardown (std's Batch.cancel waits for an APC on Windows)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try std.process.spawn(io, .{
        .argv = ts.sleepArgv(30),
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = platform.own_group,
    });
    defer child.kill(io);
    var mr_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    // A read is now pending on each pipe and nothing will ever complete it; the child is NOT ended.
    mr.fill(1, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch |e| switch (e) {
        error.Timeout => {},
        else => return e,
    };
    const start = Io.Timestamp.now(io, .awake);
    deinitReads(io, &mr);
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(elapsed_ms < 5_000); // the child lives 30 s: waiting on it would be ~30000
}

test "runWindowsExe: a timeout with a descendant holding the pipes open returns promptly, the group ended before the output is taken" {
    const gpa = testing.allocator;
    const io = testing.io;
    Io.Dir.accessAbsolute(io, ts.system32("cmd.exe"), .{}) catch return error.SkipZigTest;
    Io.Dir.accessAbsolute(io, ts.system32("PING.EXE"), .{}) catch return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, ts.system32("cmd.exe"));
    defer gpa.free(real);

    const start = Io.Timestamp.now(io, .awake);
    const res = try runWindowsExe(gpa, io, .{
        .exe = ts.system32("cmd.exe"),
        .allowlist = &.{real},
        .args = &.{ .{ .text = "/c" }, .{ .text = "C:\\Windows\\System32\\PING.EXE" }, .{ .text = "-n" }, .{ .text = "30" }, .{ .text = "127.0.0.1" } },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
    defer gpa.free(res.image_name);
    try testing.expect(res.timed_out);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);
}

test "runWindowsExe: an already-requested cancellation ends the call almost immediately, never waiting for the timeout (docs/server.md exe_run: a cancelled call terminates its child)" {
    const gpa = testing.allocator;
    const io = testing.io;
    Io.Dir.accessAbsolute(io, ts.system32("PING.EXE"), .{}) catch return error.SkipZigTest;
    const real = try platform.realPathAlloc(gpa, io, ts.system32("PING.EXE"));
    defer gpa.free(real);

    var flag = std.atomic.Value(bool).init(true); // already requested before the call ever starts
    const Ctx = struct {
        fn check(ctx: ?*anyopaque) bool {
            const f: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            return f.load(.acquire);
        }
    };

    const start = Io.Timestamp.now(io, .awake);
    const res = try runWindowsExe(gpa, io, .{
        .exe = ts.system32("PING.EXE"),
        .allowlist = &.{real},
        .args = &.{ .{ .text = "-n" }, .{ .text = "30" }, .{ .text = "127.0.0.1" } },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }, // generous: cancellation must cut this way short
        .cancel = .{ .ctx = &flag, .isRequested = Ctx.check },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
    defer gpa.free(res.image_name);
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();

    try testing.expect(res.cancelled);
    try testing.expect(!res.timed_out);
    try testing.expect(res.term == null);
    // Before this mechanism existed, there was no way to stop short of the full 30s timeout.
    try testing.expect(elapsed_ms < 5_000);
}

test "selfUid matches identity()'s read-back of our own pid" {
    const gpa = testing.allocator;
    const io = testing.io;
    const id = (try identity(gpa, io, selfPid())).?;
    try testing.expectEqual(selfUid(), id.uid);
}

test "readWholeFile reads a non-pid-shaped absolute path, growing past its stat-reported size" {
    const gpa = testing.allocator;
    const io = testing.io;
    // /proc/loadavg is a procfs pseudo-file too (stat-size-0, same as the per-pid files this
    // module otherwise reads) but is NOT under /proc/<pid>/ -- exactly the case `readProcFile`
    // cannot express and `readWholeFile` was pulled out for.
    const text = (try readWholeFile(gpa, io, "/proc/loadavg", 4096)) orelse return error.SkipZigTest;
    defer gpa.free(text);
    try testing.expect(text.len > 0);
    try testing.expect(std.mem.findScalar(u8, text, ' ') != null);
}

test "readWholeFile: an allocation failure partway through frees everything accumulated so far (review finding 23, the leak half)" {
    // Before the fix, `errdefer out.deinit(gpa)` in this function could never fire (the function
    // returns `?[]u8`, never an error union, so there is no error-return path an `errdefer` can
    // trigger on) -- every early `return null` leaked whatever `out` had grown to. A file bigger
    // than one 4096-byte read chunk forces more than one `appendSlice` growth call, so an injected
    // failure partway through leaves real bytes already accumulated in `out` -- exactly finding
    // 23's "a mid-read failure leaks the buffer" window. Looping `fail_index` over every early
    // allocation this call can make and relying on `testing.allocator`'s own leak check at test
    // teardown (which panics if anything is left unfreed) is the regression signal: it fails loud
    // pre-fix and passes clean post-fix.
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data: [20000]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = &data });
    const path = try tmp.dir.realPathFileAlloc(io, "big.txt", testing.allocator);
    defer testing.allocator.free(path);

    // The sweep also asserts the DISPOSITION, not only the absence of a leak (Enix 01M2KRTY7): an
    // induced allocator failure must come out as `error.OutOfMemory`, never as the `null` this
    // function uses for "the file could not be read" -- `git_tools.buildEnv` reads its inherited
    // environment through here and treats that null as "nothing to inherit".
    var oom_seen: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 40) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        if (readWholeFile(gpa, io, path, 1 << 20)) |result| {
            if (result) |bytes| gpa.free(bytes);
            try testing.expect(!failing.has_induced_failure);
        } else |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            oom_seen += 1;
        }
    }
    // The sweep must actually have induced something, or every assertion above is vacuous.
    try testing.expect(oom_seen > 0);
}

const groupGoneWithin = ts.groupGoneWithin;

test "runCaptured: a child that closes its stdio and keeps a grandchild running past the timeout leaves no group behind" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // `sh`, and a Linux group
    const gpa = testing.allocator;
    const io = testing.io;
    const start = Io.Timestamp.now(io, .awake);
    const res = try runCaptured(gpa, io, &.{ "sh", "-c", "exec >&- 2>&-; sleep 30 & wait" }, .{
        .timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } },
    });
    defer res.deinit(gpa);
    // Both pipes closed at once, so EOF is not an exit: the final wait is what the bound ends.
    try testing.expect(res.timed_out);
    try testing.expect(res.term == null);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);
    try testing.expect(try groupGoneWithin(io, res.leader, 30_000));
}

test "runCaptured: a failure mid-read (a stream over its hard limit) still ends the group the child led" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);

    // The leader names its own group (its pid) through a renamed file, then floods stdout past the limit
    // while a grandchild sleeps.
    const err = runCaptured(gpa, io, &.{ "sh", "-c", "sleep 30 & echo $$ > leader.tmp && mv leader.tmp leader.pid; head -c 400000 /dev/zero; wait" }, .{
        .cwd = cwd,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        .stdout = .{ .fail = 1000 },
    });
    try testing.expectError(error.StreamTooLong, err);

    const text = try tmp.dir.readFileAlloc(io, "leader.pid", gpa, .limited(64));
    defer gpa.free(text);
    const leader = platform.GroupLeader.fromPid(try std.fmt.parseInt(Pid, std.mem.trim(u8, text, " \n"), 10)).?;
    try testing.expect(try groupGoneWithin(io, leader, 30_000));
}

test "runCaptured: a cancellation ends a long run and its group within a tick, and is reported as cancelled, not timed out" {
    const gpa = testing.allocator;
    const io = testing.io;
    var flag = std.atomic.Value(bool).init(true);
    const Probe = struct {
        fn check(ctx: ?*anyopaque) bool {
            const f: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            return f.load(.acquire);
        }
    };
    const start = Io.Timestamp.now(io, .awake);
    const res = try runCaptured(gpa, io, ts.sleepArgv(30), .{
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        .cancel = .{ .ctx = &flag, .isRequested = Probe.check },
    });
    defer res.deinit(gpa);
    try testing.expect(res.cancelled);
    try testing.expect(!res.timed_out);
    try testing.expect(res.term == null);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 5_000);
    try testing.expect(try groupGoneWithin(io, res.leader, 30_000));
}

test "runCaptured: each stream policy keeps what it promises and counts what it dropped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // `sh`
    const gpa = testing.allocator;
    const io = testing.io;
    const bound: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } };

    const head = try runCaptured(gpa, io, &.{ "sh", "-c", "head -c 5000 /dev/zero | tr '\\0' a" }, .{ .timeout = bound, .stdout = .{ .head = 100 } });
    defer head.deinit(gpa);
    try testing.expectEqual(@as(usize, 100), head.stdout.len);
    try testing.expectEqual(@as(u64, 4900), head.stdout_dropped);
    // The rest was drained, so the child ran to its own exit.
    try testing.expectEqual(@as(u8, 0), head.term.?.exited);

    const tail = try runCaptured(gpa, io, &.{ "sh", "-c", "printf 0123456789 >&2" }, .{ .timeout = bound, .stderr = .{ .tail = 4 } });
    defer tail.deinit(gpa);
    try testing.expectEqualStrings("6789", tail.stderr);
    try testing.expectEqual(@as(u64, 6), tail.stderr_dropped);

    const kept = try runCaptured(gpa, io, &.{ "sh", "-c", "printf abc" }, .{ .timeout = bound, .stdout = .{ .head = 100 }, .stderr = .discard });
    defer kept.deinit(gpa);
    try testing.expectEqualStrings("abc", kept.stdout);
    try testing.expect(!kept.anyDropped());

    const stop = try runCaptured(gpa, io, &.{ "sh", "-c", "head -c 100000 /dev/zero; sleep 30" }, .{ .timeout = bound, .stdout = .{ .stop = 100 } });
    defer stop.deinit(gpa);
    try testing.expectEqual(@as(usize, 100), stop.stdout.len);
    try testing.expect(stop.stdout_dropped > 0);
    try testing.expect(stop.term == null and !stop.timed_out);
    try testing.expect(try groupGoneWithin(io, stop.leader, 30_000));

    try testing.expectError(error.StreamTooLong, runCaptured(gpa, io, &.{ "sh", "-c", "head -c 5000 /dev/zero" }, .{ .timeout = bound, .stdout = .{ .fail = 100 } }));
}

test "runCaptured: input reaches the child's stdin, which is then closed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // `cat`
    const gpa = testing.allocator;
    const res = try runCaptured(gpa, testing.io, &.{"cat"}, .{
        .input = "hello\n",
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        .stdout = .{ .head = 100 },
    });
    defer res.deinit(gpa);
    try testing.expectEqualStrings("hello\n", res.stdout);
    try testing.expectEqual(@as(u8, 0), res.term.?.exited);
}

test "runCaptured: a child that never stops writing still times out at the deadline, and its group is gone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // `cat /dev/zero`
    const gpa = testing.allocator;
    const io = testing.io;
    const start = Io.Timestamp.now(io, .awake);
    const res = try runCaptured(gpa, io, &.{ "cat", "/dev/zero" }, .{
        .timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } },
        .stdout = .discard,
    });
    defer res.deinit(gpa);
    try testing.expect(res.timed_out);
    try testing.expect(res.term == null);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 5_000);
    try testing.expect(try groupGoneWithin(io, res.leader, 30_000));
    // Discarded by request is not a cut.
    try testing.expectEqual(@as(u64, 0), res.stdout_dropped);
}

test "runCaptured: input past the pipe-sized bound is refused by name, never written" {
    const big: [max_input_bytes + 1]u8 = @splat('x');
    try testing.expectError(error.InputTooLarge, runCaptured(testing.allocator, testing.io, ts.sleepArgv(1), .{ .input = &big }));
}

test "runCaptured: a closed stdin pipe is the child's failure to report, any other write error propagates" {
    const gpa = testing.allocator;
    const io = testing.io;
    defer stdin_write_fault = null;
    const bound: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } };

    stdin_write_fault = error.BrokenPipe;
    const res = try runCaptured(gpa, io, ts.brief_argv, .{ .input = "ignored\n", .timeout = bound });
    res.deinit(gpa);

    // The error return must still end the group: a grandchild the leader started would otherwise outlive it.
    stdin_write_fault = error.AccessDenied;
    try testing.expectError(error.AccessDenied, runCaptured(gpa, io, ts.descendantArgv(60), .{ .input = "x", .timeout = bound }));
    try testing.expect(try groupGoneWithin(io, last_leader.?, 30_000));
}

test "a leader reaped elsewhere has no status to report: runCaptured's term is null, waitDeadlineCancelable names it" {
    const gpa = testing.allocator;
    const io = testing.io;
    defer wait_exit_fault = null;
    wait_exit_fault = .already_reaped;
    const res = try runCaptured(gpa, io, ts.brief_argv, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } } });
    defer res.deinit(gpa);
    try testing.expect(res.term == null);
    try testing.expect(!res.timed_out and !res.cancelled);

    var child = try spawn(io, gpa, .{ .argv = ts.true_argv });
    _ = try child.wait(io); // reaps it: the id is gone
    try testing.expectError(error.ChildAlreadyReaped, waitDeadlineCancelable(&child, io, .none, null));
}
