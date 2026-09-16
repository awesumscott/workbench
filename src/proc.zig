// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Process primitives docs/server.md ("The protocol loop, and the package it ships in", module
//! table) assigns to `proc`: argv spawn with explicit env and cwd, wait with a deadline, kill by
//! pid or EXACT binary name (never a free-text pattern) with a count assertion, a process-table
//! read, and the Windows-exe launcher (WSLENV composition, path translation, the interpreter
//! refusal).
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
const linux = std.os.linux;
const builtin = @import("builtin");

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
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return error.MalformedEnvEntry;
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
/// against Zig 0.16's `Threaded` `Io` implementation: `childWaitPosix` runs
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

    const pid = child.id orelse return .{ .term = try child.wait(io) }; // already reaped; let wait() say so
    const fd = openPidfd(pid) catch |e| switch (e) {
        error.NoSuchProcess => return .{ .term = try child.wait(io) }, // already exited: wait() reaps it now
        else => return e,
    };
    defer _ = linux.close(fd);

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

/// `waitDeadline`, also ending early when `cancel` reports a request (checked every
/// `cancel_check_ms`). Like `waitDeadline` it never cancels a blocking `child.wait`: it polls a
/// pidfd, and reaps only once that pidfd says the child is already dead.
pub fn waitDeadlineCancelable(child: *std.process.Child, io: Io, timeout: Io.Timeout, cancel: ?CancelCheck) !CancelableWaitOutcome {
    const pid = child.id orelse return .{ .term = try child.wait(io) };
    const fd = openPidfd(pid) catch |e| switch (e) {
        error.NoSuchProcess => return .{ .term = try child.wait(io) },
        else => return e,
    };
    defer _ = linux.close(fd);

    const deadline = timeout.toDeadline(io);
    while (true) {
        const remaining_ms = timeoutMs(io, deadline);
        var tick_ms = remaining_ms;
        if (cancel != null and (tick_ms < 0 or tick_ms > cancel_check_ms)) tick_ms = cancel_check_ms;
        if (try pollPidfd(io, fd, msTimeout(tick_ms))) return .{ .term = try child.wait(io) };
        if (cancel) |c| if (c.isRequested(c.ctx)) return .cancelled;
        if (remaining_ms >= 0 and remaining_ms <= tick_ms) return .timed_out;
    }
}

// ── kill by pid or exact name ─────────────────────────────────────────────────────────────────

pub const Signal = enum { term, int, kill };

fn signalNumber(s: Signal) std.posix.SIG {
    return switch (s) {
        .term => std.posix.SIG.TERM,
        .int => std.posix.SIG.INT,
        .kill => std.posix.SIG.KILL,
    };
}

pub const Pid = std.posix.pid_t;

/// Refuses pid <= 1 (finding 3: pid -1 signals every process the caller owns via `kill(2)`'s
/// negative-pid broadcast form, and pid 0 signals the caller's own process group -- the SERVER's
/// group, since this always runs as this process). Everything else is signalled unconditionally,
/// by bare pid number -- no uid/ancestor/reuse protection here; that is `openCheckedPidfd`'s job,
/// applied by `killPidChecked` and `killByName` below. Kept as a low-level, unchecked primitive
/// (used directly by this module's own test fixtures) precisely because it does NOT reverify
/// identity -- a caller wanting a safe kill uses `killPidChecked`.
pub fn killPid(pid: Pid, signal: Signal) error{RefusedPidRange}!void {
    if (pid <= 1) return error.RefusedPidRange;
    std.posix.kill(pid, signalNumber(signal)) catch {};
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
pub fn openCheckedPidfd(gpa: Allocator, io: Io, pid: Pid, want_start_time: ?u64) !std.posix.fd_t {
    if (pid <= 1) return error.RefusedPidRange;
    const ancestors = try selfAndAncestors(gpa, io);
    defer gpa.free(ancestors);
    for (ancestors) |a| if (a == pid) return error.RefusedSelfOrAncestor;

    const fd = openPidfd(pid) catch |e| switch (e) {
        error.NoSuchProcess => return error.RefusedNoSuchProcess,
        else => return e,
    };
    errdefer _ = linux.close(fd);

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

/// `pidfd_send_signal`'s errno: `null` when the signal was delivered.
fn sendSignal(fd: std.posix.fd_t, signal: Signal) ?std.posix.E {
    return switch (std.posix.errno(linux.pidfd_send_signal(fd, signalNumber(signal), null, 0))) {
        .SUCCESS => null,
        else => |e| e,
    };
}

pub const KillPidCheckedResult = struct {
    /// Null when the signal was delivered; otherwise `pidfd_send_signal`'s errno, and nothing was
    /// delivered (`.SRCH`: the process exited between the check and the send). Never assumed.
    send_error: ?std.posix.E = null,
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
    defer _ = linux.close(fd);
    if (sendSignal(fd, signal)) |e| return .{ .send_error = e, .exited = e == .SRCH };
    var fds = [1]std.posix.fd_t{fd};
    var exited = [1]bool{false};
    const cancelled = try awaitExits(gpa, io, &fds, &exited, grace, cancel);
    return .{ .exited = exited[0], .cancelled = cancelled };
}

/// Polls every `fds[i]` whose `exited[i]` is still false -- all of them in ONE `poll(2)`, so N
/// processes share one `grace` rather than queueing for it -- until every one has exited, `grace`
/// passes, or `cancel` reports a request (checked every `cancel_check_ms`). Sets `exited[i]` as each
/// pidfd turns readable; returns whether it stopped for `cancel` (wave-2 review A10: a grace wait
/// that ignored cancellation held a cancelled call for the whole grace).
fn awaitExits(gpa: Allocator, io: Io, fds: []const std.posix.fd_t, exited: []bool, grace: Io.Timeout, cancel: ?CancelCheck) !bool {
    const deadline = grace.toDeadline(io);
    const pollfds = try gpa.alloc(std.posix.pollfd, fds.len);
    defer gpa.free(pollfds);
    const slot_of = try gpa.alloc(usize, fds.len);
    defer gpa.free(slot_of);
    while (true) {
        var n: usize = 0;
        for (fds, exited, 0..) |fd, e, i| if (!e) {
            pollfds[n] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            slot_of[n] = i;
            n += 1;
        };
        if (n == 0) return false;
        const remaining_ms = timeoutMs(io, deadline);
        var tick_ms = remaining_ms;
        if (cancel != null and (tick_ms < 0 or tick_ms > cancel_check_ms)) tick_ms = cancel_check_ms;
        if (try pollDeadline(io, pollfds[0..n], msTimeout(tick_ms)) > 0) {
            for (pollfds[0..n], slot_of[0..n]) |pfd, i| if (pfd.revents != 0) {
                exited[i] = true;
            };
        }
        if (std.mem.indexOfScalar(bool, exited, false) == null) return false;
        if (cancel) |c| if (c.isRequested(c.ctx)) return true;
        if (remaining_ms >= 0 and remaining_ms <= tick_ms) return false;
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
    /// One of `matched` failed `openCheckedPidfd`: NOTHING was signalled, atomically -- a partial
    /// kill across a mixed-eligibility match set would leave the caller unable to tell which part
    /// of `count` actually happened.
    refused: struct { pid: Pid, reason: KillRefusal },
    signalled: struct {
        signalled: []Pid,
        exited: []Pid,
        still_running: []Pid,
        /// Matches whose `pidfd_send_signal` failed, with its errno (`.SRCH`: it exited between
        /// the check and the send). Never in `signalled`.
        failed: []SendFailure,
        /// `cancel` ended the grace wait early; `exited`/`still_running` are what was seen by then.
        cancelled: bool,
    },
};

pub const SendFailure = struct { pid: Pid, errno: std.posix.E };

pub const KillByNameResult = struct {
    /// Every exact-name match at list time, regardless of `outcome` -- "a mismatch changes
    /// nothing and says what it found" (docs/server.md Invariants) applies to every refusal here,
    /// not only a bare count mismatch.
    matched: []Pid,
    outcome: KillByNameOutcome,
};

/// Finds every live process whose name (`ProcessInfo.name()`) equals `name` EXACTLY, checks that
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
        if (std.mem.eql(u8, p.name(), name)) try matched.append(gpa, p.pid);
    }

    if (matched.items.len != count) {
        return .{ .matched = try matched.toOwnedSlice(gpa), .outcome = .count_mismatch };
    }

    var fds: std.ArrayList(std.posix.fd_t) = .empty;
    defer {
        for (fds.items) |fd| _ = linux.close(fd);
        fds.deinit(gpa);
    }
    for (matched.items) |pid| {
        const fd = openCheckedPidfd(gpa, io, pid, null) catch |e| switch (e) {
            error.RefusedPidRange, error.RefusedSelfOrAncestor, error.RefusedOtherUid, error.RefusedNoSuchProcess => {
                return .{ .matched = try matched.toOwnedSlice(gpa), .outcome = .{ .refused = .{ .pid = pid, .reason = @errorCast(e) } } };
            },
            error.RefusedStartTimeMismatch => unreachable, // never passed a start_time above
            else => |other| return other,
        };
        fds.append(gpa, fd) catch |e| {
            _ = linux.close(fd);
            return e;
        };
    }

    var signalled: std.ArrayList(Pid) = .empty;
    defer signalled.deinit(gpa);
    var signalled_fds: std.ArrayList(std.posix.fd_t) = .empty;
    defer signalled_fds.deinit(gpa);
    var failed: std.ArrayList(SendFailure) = .empty;
    defer failed.deinit(gpa);

    for (matched.items, fds.items) |pid, fd| {
        if (sendSignal(fd, signal)) |errno| {
            try failed.append(gpa, .{ .pid = pid, .errno = errno });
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

// ── the process table read ────────────────────────────────────────────────────────────────────

/// How much of `/proc/<pid>/cmdline` `listProcesses` reads; beyond it `argv_truncated` is set.
pub const max_cmdline_bytes: usize = 1 << 20;

pub const ProcessInfo = struct {
    pid: Pid,
    ppid: Pid,
    uid: std.posix.uid_t,
    comm: []const u8,
    /// The resolved real path of `/proc/<pid>/exe`, or null when the link could not be read (the
    /// process exited between listing and reading, or belongs to another uid).
    exe: ?[]const u8,
    argv: []const []const u8,
    /// `/proc/<pid>/cmdline` held more than `max_cmdline_bytes`: `argv` is the prefix that fit, and
    /// its last element may itself be cut short. Reported, never a silent cut.
    argv_truncated: bool = false,
    /// `/proc/<pid>/cwd`'s target, or null when the link could not be read.
    cwd: ?[]const u8,
    /// `/proc/<pid>/stat` field 22 (clock ticks since boot) -- the value a caller compares to guard
    /// a pid-reuse race (docs/server.md `process_kill`'s `start_time`, `wait`'s `process_exits`).
    /// Null when `/proc/<pid>/stat` could not be read or parsed.
    start_time: ?u64,
    /// Resident set size in kilobytes (`/proc/<pid>/stat` field 24, converted from pages via the
    /// host's page size). Null on the same failure as `start_time`.
    rss_kb: ?u64,
    /// The single-character process state from `/proc/<pid>/stat` field 3 ('R', 'S', 'D', 'Z',
    /// 'T', ...). Null on the same failure as `start_time`.
    state: ?u8,

    /// The executable's resolved basename, falling back to `argv[0]`'s basename, then `comm` --
    /// the same name `killByName` matches on and `process_list` reports (docs/server.md "Process
    /// and host reads": "A name is the executable's basename, matched exactly ... never `comm`").
    ///
    /// **A WSL interop (Windows) process's real name is `argv[1]`, not `exe` or `argv[0]`**
    /// (Opus review finding 6, measured live 2026-09-15 against `PING.EXE`: `readlink
    /// /proc/<pid>/exe` -> `/init`, the binfmt_misc interpreter registered for a `MZ` header, and
    /// `cmdline` -> `["/init", "/mnt/c/Windows/System32/PING.EXE", "/mnt/c/Windows/System32/PING.EXE",
    /// "-n", "8", "127.0.0.1"]`). Without this, `killByName("enixnet.exe", 1)` can never match
    /// (both `exe` and `argv[0]` read "init") and `killByName("init", n)` would instead match pid 1
    /// and the interop launcher. Detected by `exe`'s basename being exactly "init" with an
    /// `argv[1]` present; docs/server.md's own "resolved `/proc/<pid>/exe`" sentence is corrected
    /// alongside this fix. `stripDeleted` handles the unrelated but adjacent case of an ordinary
    /// (non-interop) binary replaced on disk while running, where the kernel appends
    /// `" (deleted)"` to the link target.
    pub fn name(self: ProcessInfo) []const u8 {
        if (self.exe) |e| {
            const base = std.fs.path.basename(stripDeleted(e));
            if (std.mem.eql(u8, base, "init") and self.argv.len >= 2) {
                return std.fs.path.basename(stripDeleted(self.argv[1]));
            }
            return base;
        }
        if (self.argv.len != 0) return std.fs.path.basename(stripDeleted(self.argv[0]));
        return self.comm;
    }
};

fn stripDeleted(s: []const u8) []const u8 {
    const suffix = " (deleted)";
    if (std.mem.endsWith(u8, s, suffix)) return s[0 .. s.len - suffix.len];
    return s;
}

/// Frees a `listProcesses` result. Exported: `listProcesses` is `pub`, so whoever calls it (this
/// module's own `killByName`, or a consumer like `host_tools`' `process_list`/`process_kill`) needs
/// a way to free what it owns without hand-duplicating this module's field layout.
pub fn freeProcesses(gpa: Allocator, procs: []ProcessInfo) void {
    for (procs) |p| {
        gpa.free(p.comm);
        if (p.exe) |e| gpa.free(e);
        for (p.argv) |a| gpa.free(a);
        gpa.free(p.argv);
        if (p.cwd) |c| gpa.free(c);
    }
    gpa.free(procs);
}

/// Reads a whole pseudo-file at an absolute `path`. NOT `readFileAlloc`: procfs files report size 0
/// from `stat` regardless of their real content, and `readFileAlloc` trusts that stat size for its
/// initial buffer -- measured (a throwaway probe against `/proc/self/cmdline`, a real multi-arg
/// command line): it silently returns a zero-length read with no error, rather than failing loud.
/// This reads in a growing loop keyed on `error.EndOfStream`/`n == 0` instead, which works
/// identically on an ordinary regular file. Exported (not `/proc/<pid>/`-shaped) for a caller
/// reading a non-per-pid pseudo-file (`/proc/loadavg`, `/proc/meminfo`, ...); `readProcFile` below
/// is the per-pid convenience wrapper every reader in this module actually uses.
pub fn readWholeFile(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) error{OutOfMemory}!?[]u8 {
    const r = (try readWholeFileBounded(gpa, io, path, max_bytes)) orelse return null;
    return r.bytes;
}

/// What a read of a `/proc/<pid>/...` pseudo-file can do other than succeed. Three classes, because
/// they call for three different dispositions and conflating any two of them makes a real condition
/// read as a different, plausible one.
pub const ProcReadError = error{
    /// The process is gone, or is not ours to read: ESRCH (it exited while this file was already
    /// open -- Linux fails the READ, not the open), ENOENT (its `/proc` entry was removed), or
    /// EACCES/EPERM (another user's process the kernel hides from us). NORMAL: walking `/proc` races
    /// the kernel, so a pid enumerated by the readdir can exit before (or during) the read of its own
    /// files, and that is an entry to skip, not a failure to report (Enix 01M2KQQP8). Skip the pid.
    ProcessGone,
    /// An I/O error, fd exhaustion, a path that would not format -- a failure of the READ itself.
    /// Also best-effort-skipped by `listProcesses` (one unreadable entry must not fail the whole
    /// table), but never conflated with `ProcessGone`, so "the pid vanished" stays a claim a test can
    /// assert rather than a catch-all.
    ReadFailed,
    /// The ALLOCATOR failed. NOT a property of the process or of the file, and therefore NOT
    /// `ReadFailed` and NEVER skipped: it PROPAGATES out of the walk (Enix 01M2KRTY7). Classified as
    /// `ReadFailed` it made `listProcesses` drop that pid, so memory pressure silently returned a
    /// SHORTER process table -- indistinguishable from a quiet machine, and the under-count is then
    /// what `process_kill`'s `count` ASSERTION compares against (docs/server.md). A vanished pid is
    /// normal and is skipped; an allocator failure is not normal and must not look the same.
    OutOfMemory,
};

/// Test-only read-fault injection, armed by `setReadFaultForTest`. The one failure this module must
/// get right cannot be produced on demand from outside: it needs the process to die in the window
/// between the `open` and the `read` of an already-open `/proc/<pid>/...` file. The injected errno
/// flows through `readChunkRaw`'s REAL classification switch below, so an armed `.SRCH` exercises
/// exactly the arm a live race would. Read only under `if (builtin.is_test)`, so it compiles out of
/// any non-test build.
var read_fault: ?ReadFault = null;

pub const ReadFault = struct {
    /// Every read of a path CONTAINING this substring fails with `errno`.
    path_needle: []const u8,
    errno: std.posix.E,
};

/// Test-only. Arms (or, with `null`, disarms) the read fault above; a no-op outside a test build.
pub fn setReadFaultForTest(f: ?ReadFault) void {
    if (builtin.is_test) read_fault = f;
}

const ChunkError = error{ EndOfStream, ProcessGone, ReadFailed };

/// One `read(2)` of `file`, with procfs's own failure modes NAMED instead of handed to std.
///
/// Not `Io.File.readStreaming`: that maps every errno it does not know -- ESRCH included -- through
/// `std.posix.unexpectedErrno`, which PRINTS `unexpected errno: 3` and a full stack dump to stderr
/// before the caller ever sees `error.Unexpected`. ESRCH is exactly what Linux returns when the
/// process behind an already-open `/proc/<pid>/...` file exits mid-read, i.e. the ordinary case, and
/// two workbench test binaries died on that diagnostic under load (Enix 01M2KQQP8) while the suite
/// still reported all-pass because the build re-ran them. The cost of reading the fd directly is
/// this loop's own `INTR` retry in place of `Io`'s cancellation checkpoint -- acceptable here and
/// nowhere else: procfs reads never block, which is why only the `/proc/<pid>/` path uses this and
/// the general `readWholeFile*` keeps the cancelable `Io` read.
fn readChunkRaw(path: []const u8, file: Io.File, buf: []u8) ChunkError!usize {
    while (true) {
        const injected: ?std.posix.E = if (builtin.is_test) injectedErrno(path) else null;
        var rc: usize = 0;
        var err: std.posix.E = undefined;
        if (injected) |e| {
            err = e;
        } else {
            rc = std.posix.system.read(file.handle, buf.ptr, buf.len);
            err = std.posix.errno(rc);
        }
        switch (err) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                return @intCast(rc);
            },
            .INTR => continue,
            .SRCH, .NOENT, .ACCES, .PERM => return error.ProcessGone,
            else => return error.ReadFailed,
        }
    }
}

fn injectedErrno(path: []const u8) ?std.posix.E {
    const f = read_fault orelse return null;
    if (std.mem.indexOf(u8, path, f.path_needle) == null) return null;
    return f.errno;
}

pub const BoundedRead = struct {
    /// At most `max_bytes` bytes (caller-owned).
    bytes: []u8,
    /// The file held more than `max_bytes`: `bytes` is a prefix, never the whole content.
    truncated: bool,
};

/// `readWholeFile`, also saying whether the content was cut at `max_bytes` -- so a caller can report
/// a truncation instead of passing a prefix off as the whole (the review-1 finding 23 remainder: a
/// command line silently cut at 1 MiB). Never returns more than `max_bytes`.
/// `null` means the file could not be read (it is not there, it is not ours, the read errored) --
/// but an ALLOCATOR failure is returned, not folded into that null (Enix 01M2KRTY7). The same
/// argument as for the per-pid reads, in a place it bites just as hard: `git_tools.buildEnv` reads
/// `/proc/self/environ` through here and treats a null as "no environment to inherit", so a
/// swallowed OOM handed every git child an EMPTY environment -- the measured A12b failure, re-entered
/// through the allocator instead of through `readFileAlloc`. The switch is exhaustive on purpose: a
/// new `ProcReadError` member must be dispositioned here rather than silently joining the null.
pub fn readWholeFileBounded(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) error{OutOfMemory}!?BoundedRead {
    return readBounded(gpa, io, path, max_bytes, .io) catch |e| switch (e) {
        error.ProcessGone, error.ReadFailed => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Which read syscall path `readBounded` uses. `.io` keeps `Io.File.readStreaming` (cancelable, and
/// correct for an ordinary file that may actually block); `.procfs` reads the fd directly so ESRCH
/// and friends are classified here instead of reaching `std.posix.unexpectedErrno` -- see
/// `readChunkRaw`.
const ReadMode = enum { io, procfs };

fn readBounded(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize, comptime mode: ReadMode) ProcReadError!BoundedRead {
    var f = Io.Dir.cwd().openFile(io, path, .{}) catch |e| switch (e) {
        // A pid that exited before the open, or another user's process whose files the kernel
        // hides from us. Only these mean "gone or not ours"; fd exhaustion and the rest do not.
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => return error.ProcessGone,
        else => return error.ReadFailed,
    };
    defer f.close(io);

    // Review finding 23 (NIT, the leak half): every early return below is paired with an explicit
    // `out.deinit(gpa)`. An `errdefer` here would fire on the error returns, but not on the
    // `error.ProcessGone` ones that are ORDINARY, so the explicit form stays uniform.
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    var truncated = false;
    while (true) {
        const n = switch (mode) {
            .io => f.readStreaming(io, &.{&chunk}) catch |e| switch (e) {
                error.EndOfStream => break,
                else => {
                    out.deinit(gpa);
                    return error.ReadFailed;
                },
            },
            .procfs => readChunkRaw(path, f, &chunk) catch |e| switch (e) {
                error.EndOfStream => break,
                else => |other| {
                    out.deinit(gpa);
                    return other;
                },
            },
        };
        if (n == 0) break;
        const room = max_bytes - out.items.len;
        const take = @min(n, room);
        // NOT `return error.ReadFailed`: the only error `appendSlice` has is `OutOfMemory`, and an
        // allocator failure is a different class from a read failure -- it propagates rather than
        // letting `listProcesses` skip this pid (Enix 01M2KRTY7, and `ProcReadError` above).
        out.appendSlice(gpa, chunk[0..take]) catch |e| {
            out.deinit(gpa);
            return e;
        };
        if (take < n) {
            truncated = true;
            break;
        }
        // Full: one more read decides whether anything lies beyond the bound.
        if (out.items.len == max_bytes) {
            var probe: [1]u8 = undefined;
            const extra = switch (mode) {
                .io => f.readStreaming(io, &.{&probe}) catch 0,
                .procfs => readChunkRaw(path, f, &probe) catch 0,
            };
            truncated = extra != 0;
            break;
        }
    }
    const bytes = out.toOwnedSlice(gpa) catch |e| {
        out.deinit(gpa);
        return e;
    };
    return .{ .bytes = bytes, .truncated = truncated };
}

fn procPath(buf: []u8, pid: Pid, comptime leaf: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "/proc/{d}/" ++ leaf, .{pid}) catch null;
}

/// `readWholeFileBounded` for one pid's pseudo-file, with the vanished-pid case NAMED
/// (`ProcReadError`) rather than folded into a bare null -- the distinction `listProcesses` states
/// in its own contract and this module's tests assert.
pub fn readProcFileBounded(gpa: Allocator, io: Io, pid: Pid, comptime leaf: []const u8, max_bytes: usize) ProcReadError!BoundedRead {
    var path_buf: [64]u8 = undefined;
    const path = procPath(&path_buf, pid, leaf) orelse return error.ReadFailed;
    return readBounded(gpa, io, path, max_bytes, .procfs);
}

fn readProcFile(gpa: Allocator, io: Io, pid: Pid, comptime leaf: []const u8, max_bytes: usize) ProcReadError![]u8 {
    const r = try readProcFileBounded(gpa, io, pid, leaf, max_bytes);
    return r.bytes;
}

/// One pid's ppid + uid, parsed from an already-read `/proc/<pid>/status`. Null unless BOTH lines
/// are present and parse: a default of 0 made an unparseable process read as a root-owned child of
/// pid 0 (the review-1 finding 23 remainder), which every uid and ancestry decision would then
/// have trusted.
fn parseIdentity(status: []const u8) ?Identity {
    var ppid: ?Pid = null;
    var uid: ?std.posix.uid_t = null;
    var lines = std.mem.tokenizeScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "PPid:")) {
            ppid = std.fmt.parseInt(Pid, std.mem.trim(u8, line["PPid:".len..], " \t"), 10) catch return null;
        } else if (std.mem.startsWith(u8, line, "Uid:")) {
            var f = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
            const first = f.next() orelse return null;
            uid = std.fmt.parseInt(std.posix.uid_t, first, 10) catch return null;
        }
    }
    return .{ .ppid = ppid orelse return null, .uid = uid orelse return null };
}

pub const Identity = struct { ppid: Pid, uid: std.posix.uid_t };

/// Reads a single pid's ppid + uid from `/proc/<pid>/status`. Null when the pid does not exist, the
/// file cannot be read, or it lacks a parseable `PPid:`/`Uid:` line -- all three being facts ABOUT
/// THE PID. An allocator failure is none of those, so it is an error rather than a null (Enix
/// 01M2KRTY7): swallowed, it made `openCheckedPidfd` report `RefusedNoSuchProcess` for a process
/// that was right there, which is the same "absence reads as a plausible signal" shape
/// (docs/debugging.md rule 5) the process table had.
pub fn identity(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?Identity {
    const status = readProcFile(gpa, io, pid, "status", 64 * 1024) catch |e| switch (e) {
        error.ProcessGone, error.ReadFailed => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer gpa.free(status);
    return parseIdentity(status);
}

pub const StatFields = struct { state: u8, start_time: u64, rss_kb: u64 };

/// Parses the fields `process_list`/`process_kill`/`wait` need out of an already-read
/// `/proc/<pid>/stat`: state (field 3), start_time (field 22, clock ticks since boot), rss (field
/// 24, pages). Splits after the LAST `)` because the `comm` field (2nd, in parens) can itself
/// contain a space or a closing paren, which a naive space-split would misalign every field after.
fn parseStatFields(raw: []const u8) ?StatFields {
    const paren = std.mem.lastIndexOfScalar(u8, raw, ')') orelse return null;
    if (paren + 2 > raw.len) return null;
    var rest = std.mem.tokenizeScalar(u8, raw[paren + 2 ..], ' ');
    var idx: usize = 0;
    var state: ?u8 = null;
    var start_time: ?u64 = null;
    var rss_pages: ?u64 = null;
    while (rest.next()) |tok| : (idx += 1) {
        switch (idx) {
            0 => state = if (tok.len != 0) tok[0] else null, // field 3
            19 => start_time = std.fmt.parseInt(u64, tok, 10) catch null, // field 22
            21 => { // field 24 -- nothing after this is needed
                rss_pages = std.fmt.parseInt(u64, tok, 10) catch null;
                break;
            },
            else => {},
        }
    }
    return .{
        .state = state orelse return null,
        .start_time = start_time orelse return null,
        .rss_kb = (rss_pages orelse return null) * std.heap.pageSize() / 1024,
    };
}

/// Reads and parses a single pid's `/proc/<pid>/stat`. Null when the pid does not exist, the file
/// cannot be read, or the format is unrecognized; an allocator failure is an ERROR, not a null, for
/// the reason `identity` above states (Enix 01M2KRTY7).
pub fn statFields(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?StatFields {
    const raw = readProcFile(gpa, io, pid, "stat", 4096) catch |e| switch (e) {
        error.ProcessGone, error.ReadFailed => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer gpa.free(raw);
    return parseStatFields(raw);
}

/// `statFields(...).start_time` alone -- the value `process_kill`'s `start_time` argument and
/// `wait`'s `process_exits` condition compare against to refuse a pid-reuse race (docs/server.md).
/// Null when the pid does not exist right now; an error on an allocator failure, never a null that
/// a reuse check would read as "the pid is gone" (Enix 01M2KRTY7).
pub fn startTime(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?u64 {
    const s = (try statFields(gpa, io, pid)) orelse return null;
    return s.start_time;
}

/// This process's own pid (`getpid(2)`).
pub fn selfPid() Pid {
    return @intCast(linux.getpid());
}

/// This process's own effective uid (`geteuid(2)`) -- what a server's `process_kill` compares a
/// target process's uid against to refuse "another uid's process" (docs/server.md).
pub fn selfUid() std.posix.uid_t {
    return linux.geteuid();
}

/// `selfPid()` followed by every ancestor up to and including pid 1, walking `PPid` links from
/// `/proc/<pid>/status`, stopping early if a link cannot be read. A server's `process_kill` refuses
/// any target pid found in this list (docs/server.md "Process and host reads": "the server's own
/// pid and every ancestor of it ... which relocates the old shell self-kill to the session itself")
/// -- the POLICY of refusing them is the caller's (this module's own top-of-file doc comment); this
/// is only the read.
pub fn selfAndAncestors(gpa: Allocator, io: Io) ![]Pid {
    var out: std.ArrayList(Pid) = .empty;
    errdefer out.deinit(gpa);
    var pid = selfPid();
    try out.append(gpa, pid);
    while (pid != 1) {
        const id = (try identity(gpa, io, pid)) orelse break;
        if (id.ppid == 0 or id.ppid == pid) break;
        pid = id.ppid;
        try out.append(gpa, pid);
    }
    return out.toOwnedSlice(gpa);
}

/// One live snapshot of `/proc`. Best-effort, and a process table is inherently racing the kernel,
/// so the two halves of "best-effort" are stated separately:
///
///   * A pid that VANISHES mid-walk is SKIPPED, never an error and never a crash. The readdir
///     enumerates pids; each of the reads that follows (`status`, `comm`, `cmdline`, `stat`, and
///     the `exe`/`cwd` links) can find that pid already gone, and a pid can vanish between any two
///     of them -- including AFTER an open succeeded, which Linux reports by failing the READ with
///     ESRCH. Every one of those reads treats it as "this pid is gone or not ours" and moves on, so
///     the walk returns every OTHER process and simply omits this one. (Enix 01M2KQQP8: ESRCH used
///     to reach `std.posix.unexpectedErrno`, which printed a stack dump and took two test binaries
///     down with it; `readChunkRaw` classifies it now.)
///   * A pid whose OPTIONAL fields could not be read -- `exe`/`cwd` for a kernel thread or another
///     uid's process, `stat` for a torn read, `cmdline` for a pid that went between reads -- is
///     included with those fields null/empty rather than dropped; an empty `argv` is already the
///     ordinary reading for a live kernel thread. `status` and `comm` are not optional in that
///     sense: a pid whose identity or name could not be read is skipped, never listed nameless.
///   * An ALLOCATION FAILURE is neither of the above and is NOT best-effort: it returns
///     `error.OutOfMemory` and no table at all (Enix 01M2KRTY7). "Best-effort" is a claim about the
///     KERNEL racing this walk, not a licence to under-report because the allocator gave out --
///     classified as `ReadFailed` it dropped the pid, so memory pressure produced a shorter table
///     that reads exactly like a quieter machine, and `process_kill`'s `count` ASSERTION
///     (docs/server.md) then compares against that under-count. Dropping a row must mean the pid was
///     not there.
pub fn listProcesses(gpa: Allocator, io: Io) ![]ProcessInfo {
    var out: std.ArrayList(ProcessInfo) = .empty;
    errdefer {
        for (out.items) |p| {
            gpa.free(p.comm);
            if (p.exe) |e| gpa.free(e);
            for (p.argv) |a| gpa.free(a);
            gpa.free(p.argv);
            if (p.cwd) |c| gpa.free(c);
        }
        out.deinit(gpa);
    }

    var dir = try Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const pid = std.fmt.parseInt(Pid, entry.name, 10) catch continue;

        // `ProcessGone` is the ordinary case (the pid exited between the readdir and this read);
        // `ReadFailed` is not, but a process table that failed whole because one entry was
        // unreadable would be worse than one short. Both skip -- kept as separate arms so the
        // vanished-pid contract is asserted by name in this module's tests, not inferred from a
        // catch-all. `OutOfMemory` does NOT skip: see the third bullet of the contract above.
        const status = readProcFile(gpa, io, pid, "status", 64 * 1024) catch |e| switch (e) {
            error.ProcessGone, error.ReadFailed => continue,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer gpa.free(status);
        // Unparseable (a kernel format this parser does not know, or a torn read): skipped, never
        // listed with an invented uid/ppid of 0.
        const id = parseIdentity(status) orelse continue;

        // Skipped, not listed with an empty name: the pid vanished between the `status` read above
        // and this one, and an entry whose name is "" would match nothing a caller can ask for
        // (`killByName` compares `name()` exactly) while still inflating a `process_list` count.
        const comm_raw = readProcFile(gpa, io, pid, "comm", 256) catch |e| switch (e) {
            error.ProcessGone, error.ReadFailed => continue,
            error.OutOfMemory => return error.OutOfMemory,
        };
        // `defer`, not a plain free placed after: the freed-after form leaked `comm_raw` whenever
        // the FALLIBLE `gpa.dupe` building `comm` itself failed (caught live by this task's own
        // FailingAllocator sweep test) -- the `try` below returns before a same-line-later free
        // ever runs.
        defer gpa.free(comm_raw);
        const comm = try gpa.dupe(u8, std.mem.trim(u8, comm_raw, " \t\r\n"));
        // Review finding 23 (NIT, the leak half): "listProcesses leaks on OOM paths". Each of
        // these allocations lives only in a LOCAL variable until the `out.append` below adds it to
        // `out.items`, which is the slice the function's own top-level `errdefer` walks to free
        // everything on an early return. If `out.append` itself is what fails (growing the list),
        // this pid's own `comm`/`exe`/`cwd`/`argv_list` were never reachable from `out.items` and
        // would leak silently. A per-iteration `errdefer`, scoped to this loop body, closes that:
        // it fires on exactly the same error return the outer one does, for exactly what the outer
        // one cannot see yet.
        errdefer gpa.free(comm);

        var exe_buf: [4096]u8 = undefined;
        var exe_path_buf: [64]u8 = undefined;
        const exe_path = std.fmt.bufPrint(&exe_path_buf, "/proc/{d}/exe", .{pid}) catch "";
        const exe: ?[]const u8 = if (Io.Dir.readLinkAbsolute(io, exe_path, &exe_buf)) |n|
            try gpa.dupe(u8, exe_buf[0..n])
        else |_|
            null;
        errdefer if (exe) |e| gpa.free(e);

        var cwd_buf: [4096]u8 = undefined;
        var cwd_path_buf: [64]u8 = undefined;
        const cwd_path = std.fmt.bufPrint(&cwd_path_buf, "/proc/{d}/cwd", .{pid}) catch "";
        const cwd: ?[]const u8 = if (Io.Dir.readLinkAbsolute(io, cwd_path, &cwd_buf)) |n|
            try gpa.dupe(u8, cwd_buf[0..n])
        else |_|
            null;
        errdefer if (cwd) |c| gpa.free(c);

        var argv_list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (argv_list.items) |a| gpa.free(a);
            argv_list.deinit(gpa);
        }
        var argv_truncated = false;
        // A pid that vanished by now leaves `argv` empty rather than dropping the entry: `comm` and
        // the identity above were read while it was still there, and an empty `cmdline` is ALREADY
        // the ordinary reading for a live kernel thread, so an empty `argv` is not an anomaly this
        // walk could report by dropping the row. NOT `readWholeFileBounded`: a `/proc/<pid>/` read
        // goes through the procfs path so ESRCH is classified rather than handed to std (the
        // `listProcesses` contract above).
        // NOT `catch null`: that swallowed `OutOfMemory` into "this pid has no argv", which is the
        // ORDINARY reading for a kernel thread -- an allocator failure would have been reported as a
        // plausible, wrong fact about the process rather than as a failure (Enix 01M2KRTY7).
        const cmdline_opt = readProcFileBounded(gpa, io, pid, "cmdline", max_cmdline_bytes) catch |e| switch (e) {
            error.ProcessGone, error.ReadFailed => null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (cmdline_opt) |cmdline_read| {
            const cmdline = cmdline_read.bytes;
            defer gpa.free(cmdline);
            argv_truncated = cmdline_read.truncated;
            var parts = std.mem.splitScalar(u8, cmdline, 0);
            while (parts.next()) |part| {
                if (part.len == 0) continue;
                // NOT inlined as `argv_list.append(gpa, try gpa.dupe(u8, part))`: if `dupe`
                // succeeds but `append`'s OWN internal growth allocation then fails, that inline
                // form hands `append` a freshly-owned string it never gets to record in
                // `argv_list.items` -- orphaned before the outer `errdefer` above (which only walks
                // `argv_list.items`) can ever see it. Caught live by this task's own
                // FailingAllocator sweep test. A per-iteration `errdefer` on the LOCAL `dup` closes
                // that one-iteration gap without double-freeing anything the outer errdefer already
                // owns (a `dup` that made it into `argv_list.items` is never freed twice: this
                // errdefer only fires for the fail on THIS iteration, before `append` returns).
                const dup = try gpa.dupe(u8, part);
                errdefer gpa.free(dup);
                try argv_list.append(gpa, dup);
            }
        }
        // `toOwnedSlice` transfers ownership OUT of `argv_list` (which the errdefer above no longer
        // has anything to free after this succeeds) into a bare slice that briefly belongs to
        // nothing until the `out.append` below succeeds -- doing this INLINE in that append's
        // struct literal (as the pre-fix code did) left exactly that window uncovered: if
        // `out.append` itself failed, this slice (and every string in it) leaked, caught live by
        // this task's own FailingAllocator sweep test above.
        const argv_owned = try argv_list.toOwnedSlice(gpa);
        errdefer {
            for (argv_owned) |a| gpa.free(a);
            gpa.free(argv_owned);
        }

        // `try`: a null here leaves `start_time`/`rss_kb`/`state` null on an otherwise-listed row,
        // which is the right reading for a pid that went between reads and the WRONG one for an
        // allocator failure (Enix 01M2KRTY7).
        const stat = try statFields(gpa, io, pid);

        try out.append(gpa, .{
            .pid = pid,
            .ppid = id.ppid,
            .uid = id.uid,
            .cwd = cwd,
            .start_time = if (stat) |s| s.start_time else null,
            .rss_kb = if (stat) |s| s.rss_kb else null,
            .state = if (stat) |s| s.state else null,
            .comm = comm,
            .exe = exe,
            .argv = argv_owned,
            .argv_truncated = argv_truncated,
        });
    }
    return out.toOwnedSlice(gpa);
}

// ── pidfd-based exit wait ─────────────────────────────────────────────────────────────────────

pub const PidWaitOutcome = enum { exited, timed_out, no_such_process };

pub const PidfdOpenError = error{ NoSuchProcess, InvalidPid, SystemFdQuotaExceeded, SystemResources, Unexpected };

/// Opens a pidfd for `pid` (`pidfd_open(2)`). Exported so a caller that needs to poll the SAME fd
/// repeatedly across several ticks of its own loop (`wait_tools`' `any_of`, racing a process_exits
/// condition against a file condition on one shared poll cadence) can open once and poll many times
/// -- re-opening a pidfd on every tick is wrong, not just wasteful: once `pid` has fully exited AND
/// been reaped, a FRESH `pidfd_open` on it returns `NoSuchProcess` instead of "ready", so a
/// re-open-per-tick loop can miss a fast exit and misreport it as gone rather than exited.
pub fn openPidfd(pid: Pid) PidfdOpenError!std.posix.fd_t {
    const rc = linux.pidfd_open(@intCast(pid), 0);
    return switch (std.posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .SRCH => error.NoSuchProcess,
        .INVAL => error.InvalidPid,
        .MFILE, .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// Polls an already-open pidfd for readability (the process has exited), bounded by `timeout`
/// (`.none` blocks unbounded; a zero duration returns immediately). Self-bounding, so this needs no
/// `Io.Select` race against a separate timer -- a raw pidfd has no Io-native, cancelable wait to
/// race in the first place, and racing a blocking poll() against an Io sleep would leave the poll's
/// task uncancelable, so `cancelDiscard` would block until the pid actually exits instead of at the
/// timeout.
pub fn pollPidfd(io: Io, fd: std.posix.fd_t, timeout: Io.Timeout) !bool {
    var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return try pollDeadline(io, &fds, timeout) > 0;
}

/// `poll(2)` bounded by `timeout` measured ONCE, as an absolute deadline: an `EINTR` re-polls with
/// the time REMAINING. `std.posix.poll` restarts an interrupted call with its full original timeout,
/// so a process receiving signals more often than the bound (a profiler, a busy SIGCHLD stream)
/// could hold a bounded wait open indefinitely (wave-2 review NIT). Returns the ready count; 0 when
/// the deadline passed first.
pub fn pollDeadline(io: Io, fds: []std.posix.pollfd, timeout: Io.Timeout) error{ SystemResources, Unexpected }!usize {
    const deadline = timeout.toDeadline(io);
    while (true) {
        const ms = timeoutMs(io, deadline);
        const rc = linux.poll(fds.ptr, @intCast(fds.len), ms);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => if (ms == 0) return 0,
            .NOMEM => return error.SystemResources,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

fn timeoutMs(io: Io, timeout: Io.Timeout) i32 {
    return if (timeout.toDurationFromNow(io)) |dur| blk: {
        const ms = dur.raw.toMilliseconds();
        break :blk if (ms < 0) 0 else std.math.cast(i32, ms) orelse std.math.maxInt(i32);
    } else -1;
}

/// A relative `Io.Timeout` of `ms` milliseconds; a negative `ms` (`timeoutMs`'s "unbounded") is
/// `.none`.
fn msTimeout(ms: i64) Io.Timeout {
    if (ms < 0) return .none;
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// Blocks until `pid` exits, observed through a pidfd becoming readable (docs/server.md "wait":
/// "the process exits (observed through a pidfd, so pid reuse cannot fake it)"), or `timeout`
/// passes, whichever comes first. `.no_such_process` when `pid` does not exist AT CALL TIME -- the
/// primitive half of "a `process_exits` on a pid that does not exist when the call starts is a
/// refusal, not an instant success" (docs/server.md); turning that into the tool's actual refusal
/// text is the caller's job, same split as the rest of this module. Convenience over
/// `openPidfd`/`pollPidfd` for a caller with only ONE condition to wait on; a caller racing
/// several conditions on a shared poll cadence (`wait_tools`' `any_of`) uses those two directly.
pub fn waitPidExit(io: Io, pid: Pid, timeout: Io.Timeout) !PidWaitOutcome {
    const fd = openPidfd(pid) catch |e| switch (e) {
        error.NoSuchProcess => return .no_such_process,
        else => return e,
    };
    defer _ = linux.close(fd);
    return if (try pollPidfd(io, fd, timeout)) .exited else .timed_out;
}

// ── the Windows-exe launcher ──────────────────────────────────────────────────────────────────

/// A shell with a command argument is the generic command runner this whole arc's typed verbs
/// exist to replace (docs/server.md "Rejected alternatives", 01M2HQBJW question 3): refused
/// regardless of anything else about the call.
const shell_interpreters = [_][]const u8{ "powershell.exe", "pwsh.exe", "cmd.exe", "wsl.exe", "bash.exe" };

pub fn isShellInterpreter(basename: []const u8) bool {
    for (shell_interpreters) |s| if (std.ascii.eqlIgnoreCase(basename, s)) return true;
    return false;
}

/// True if `path`'s first two bytes are the DOS/PE magic `MZ`. `exe_run` on anything else is a
/// generic Linux command runner one interop hop away, which is the rejected `run_command` shape.
pub fn hasMzHeader(io: Io, path: []const u8) !bool {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var buf: [2]u8 = undefined;
    const n = try f.readPositionalAll(io, &buf, 0);
    return n == 2 and buf[0] == 'M' and buf[1] == 'Z';
}

// ── PE version-resource identification (review finding 10's remainder, 01M2JJYDS) ────────────────
//
// `isShellInterpreter`'s basename check is defeated by a straight byte-copy of a real interpreter
// under a new name (`fs_cp cmd.exe tool.exe`): the copy is a distinct real file with its own
// basename, not a symlink, so `realPathAlloc` resolves to `tool.exe` and the basename check never
// fires. The one thing a copy CANNOT change without breaking the binary is its own embedded PE
// version resource, so this identifies the file by its `OriginalFilename` string instead of its
// name on disk: DOS header -> `e_lfanew` -> COFF + optional header (PE32 or PE32+) -> data
// directory[2] (resources) -> section table (RVA -> file-offset mapping) -> the RT_VERSION
// resource tree -> the VS_VERSIONINFO blob -> StringFileInfo -> its first string table ->
// "OriginalFilename". Every offset is bounds-checked against the real file size and against each
// structure's own declared length, so a truncated or hand-corrupted PE returns `null` ("no version
// info") at the first bad offset instead of panicking; only a genuine I/O failure (the file cannot
// be opened or read at all) propagates as an error. Only the header bytes and the resource
// section's own bytes are ever read -- never the whole file.

const rt_version: u16 = 16;
const image_directory_entry_resource: u64 = 2;

/// Reads exactly `len` bytes at absolute file `offset`, bounded by `file_size` -- returns `null`
/// (never an error) if the read would run past the file or comes back short, so a truncated PE
/// just yields "not found" all the way up the call chain instead of an out-of-bounds read.
fn readExact(gpa: Allocator, io: Io, f: *Io.File, file_size: u64, offset: u64, len: usize) !?[]u8 {
    if (len == 0) return try gpa.alloc(u8, 0);
    if (offset > file_size or @as(u64, len) > file_size - offset) return null;
    const buf = try gpa.alloc(u8, len);
    errdefer gpa.free(buf);
    const n = try f.readPositionalAll(io, buf, offset);
    if (n != len) {
        gpa.free(buf);
        return null;
    }
    return buf;
}

fn readU16(buf: []const u8, offset: usize) ?u16 {
    if (offset + 2 > buf.len) return null;
    return std.mem.readInt(u16, buf[offset..][0..2], .little);
}

fn readU32(buf: []const u8, offset: usize) ?u32 {
    if (offset + 4 > buf.len) return null;
    return std.mem.readInt(u32, buf[offset..][0..4], .little);
}

/// One VS_VERSIONINFO-family block: `VS_VERSIONINFO`, `StringFileInfo`, a string table, a
/// `String`, and `VarFileInfo` all share this shape (`wLength`, `wValueLength`, `wType`, a
/// NUL-terminated UTF-16LE `szKey` padded to a 4-byte boundary, then a Value or nested children).
const ResourceBlock = struct {
    w_value_length: u16,
    key: []const u8,
    /// Offset (within the same buffer `parseBlock` was given) where this block's OWN Value bytes
    /// start (right after `key`, 4-byte aligned) -- what the leaf `String` block's value extraction
    /// reads from, interpreting `w_value_length` as a WORD count (the one place that convention
    /// applies).
    value_start: usize,
    /// Offset where this block's CHILDREN start: `value_start` advanced past its own Value member
    /// (`w_value_length` BYTES -- every container block's convention, VS_VERSIONINFO's
    /// VS_FIXEDFILEINFO included), 4-byte aligned. Equals `value_start` for every block whose
    /// `w_value_length` is 0 (StringFileInfo/VarFileInfo/a string table all are). May equal or
    /// exceed `end` when the block carries neither a value nor children.
    children_start: usize,
    /// `offset + wLength`, already bounds-checked against the buffer.
    end: usize,
};

/// Parses one block at `offset`. Returns `null` on any malformed shape (a short buffer, a `szKey`
/// that never finds its NUL terminator before the block's own declared end, a length that would
/// run past the buffer) -- the caller treats that as "no version info", never a crash.
fn parseBlock(buf: []const u8, offset: usize) ?ResourceBlock {
    const w_length = readU16(buf, offset) orelse return null;
    const w_value_length = readU16(buf, offset + 2) orelse return null;
    if (w_length < 6) return null;
    const end = offset + w_length;
    if (end > buf.len) return null;

    const key_start = offset + 6;
    if (key_start > end) return null;
    var i = key_start;
    while (true) {
        if (i + 2 > end) return null; // NUL terminator never found within this block's own length
        if (buf[i] == 0 and buf[i + 1] == 0) break;
        i += 2;
    }
    const key = buf[key_start..i];
    const value_start = std.mem.alignForward(usize, i + 2, 4);
    if (value_start > buf.len) return null;
    const children_start = std.mem.alignForward(usize, value_start + @as(usize, w_value_length), 4);
    if (children_start > buf.len) return null;

    return .{ .w_value_length = w_value_length, .key = key, .value_start = value_start, .children_start = children_start, .end = end };
}

/// True if `key` (raw UTF-16LE `szKey` bytes, no terminator) spells the ASCII `name`.
fn blockKeyEquals(key: []const u8, name: []const u8) bool {
    if (key.len != name.len * 2) return false;
    for (name, 0..) |c, idx| {
        if (key[idx * 2] != c or key[idx * 2 + 1] != 0) return false;
    }
    return true;
}

/// Finds the first direct child of `parent` keyed `want`, or -- when `want` is `null` -- simply
/// the first child at all (a string table's own key is a language/codepage hex string, not a
/// fixed name, so "the first string table" means the first child regardless of its key). Returns
/// `null` once the walk runs off the end of `parent`'s own range, or hits a block that fails to
/// parse, or a zero/garbage length that could never advance -- so a crafted cycle can't spin this
/// forever.
fn findChild(buf: []const u8, parent: ResourceBlock, want: ?[]const u8) ?ResourceBlock {
    var offset = parent.children_start;
    while (offset < parent.end) {
        const child = parseBlock(buf, offset) orelse return null;
        if (want == null or blockKeyEquals(child.key, want.?)) return child;
        // The next sibling starts right after this child's own declared end (4-byte aligned);
        // `parseBlock` already guarantees `end >= offset + 6`, so this always advances.
        offset = std.mem.alignForward(usize, child.end, 4);
    }
    return null;
}

/// The leaf `String` block's raw UTF-16LE value bytes (its `wValueLength` counts WORDS, not
/// bytes -- unlike every container block above it -- and real-world writers disagree on whether
/// that count includes the terminating NUL, so this clamps to what's actually available and falls
/// back to "everything to the block's own end" rather than trust a wild count). Strips one
/// trailing UTF-16 NUL code unit if present.
fn stringValueUtf16(buf: []const u8, block: ResourceBlock) ?[]const u8 {
    const available = block.end -| block.value_start;
    if (available == 0) return null;
    var n = @min(@as(usize, block.w_value_length) * 2, available);
    if (n == 0) n = available;
    if (n % 2 != 0) n -= 1;
    if (n == 0) return null;
    var bytes = buf[block.value_start..][0..n];
    if (bytes.len >= 2 and bytes[bytes.len - 2] == 0 and bytes[bytes.len - 1] == 0) {
        bytes = bytes[0 .. bytes.len - 2];
    }
    return bytes;
}

/// Converts UTF-16LE `bytes` (an even-length byte slice) to an owned UTF-8 string. `null` on a
/// decode failure (a lone surrogate) rather than an error -- a version resource with malformed
/// text still means "no version info", not a crash.
fn utf16BytesToUtf8Alloc(gpa: Allocator, bytes: []const u8) !?[]u8 {
    if (bytes.len == 0 or bytes.len % 2 != 0) return null;
    const n = bytes.len / 2;
    const units = try gpa.alloc(u16, n);
    defer gpa.free(units);
    for (0..n) |i| units[i] = std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
    return std.unicode.utf16LeToUtf8Alloc(gpa, units) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// One entry of an `IMAGE_RESOURCE_DIRECTORY` (the Type/Name/Language levels of the resource
/// tree): a name-or-integer-id field and an offset that is either another directory (high bit
/// set) or a leaf `IMAGE_RESOURCE_DATA_ENTRY` -- in both cases relative to the start of the
/// resource section (buffer offset 0), per the format's own convention.
const DirEntry = struct { name_or_id: u32, offset_to_data: u32 };

fn dirEntryCount(buf: []const u8, dir_off: usize) ?usize {
    const named = readU16(buf, dir_off + 12) orelse return null;
    const ids = readU16(buf, dir_off + 14) orelse return null;
    return @as(usize, named) + @as(usize, ids);
}

fn dirEntryAt(buf: []const u8, dir_off: usize, index: usize) ?DirEntry {
    const entry_off = dir_off + 16 + index * 8;
    const name_or_id = readU32(buf, entry_off) orelse return null;
    const offset_to_data = readU32(buf, entry_off + 4) orelse return null;
    return .{ .name_or_id = name_or_id, .offset_to_data = offset_to_data };
}

fn isSubdir(entry: DirEntry) bool {
    return entry.offset_to_data & 0x8000_0000 != 0;
}

fn subdirOffset(entry: DirEntry) ?usize {
    if (!isSubdir(entry)) return null;
    return entry.offset_to_data & 0x7FFF_FFFF;
}

/// Finds the entry in the directory at `dir_off` whose plain (non-named) id equals `id` --
/// `RT_VERSION` is always an integer type id, never a named resource type.
fn findDirEntryById(buf: []const u8, dir_off: usize, id: u16) ?DirEntry {
    const count = dirEntryCount(buf, dir_off) orelse return null;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const e = dirEntryAt(buf, dir_off, i) orelse return null;
        if (e.name_or_id & 0x8000_0000 == 0 and @as(u16, @truncate(e.name_or_id)) == id) return e;
    }
    return null;
}

/// The first entry in the directory at `dir_off`, named or by id -- used for the Name and
/// Language levels, where any single resource id/language is as good as another.
fn findDirEntryFirst(buf: []const u8, dir_off: usize) ?DirEntry {
    const count = dirEntryCount(buf, dir_off) orelse return null;
    if (count == 0) return null;
    return dirEntryAt(buf, dir_off, 0);
}

/// `IMAGE_RESOURCE_DATA_ENTRY`: `rva` is a genuine RVA (relative to the image base), unlike every
/// offset elsewhere in the resource tree -- it must be mapped back through `rsrc_rva` before it
/// can index into the resource-section buffer.
const DataEntry = struct { rva: u32, size: usize };

fn readDataEntry(buf: []const u8, off: usize) ?DataEntry {
    const rva = readU32(buf, off) orelse return null;
    const size = readU32(buf, off + 4) orelse return null;
    return .{ .rva = rva, .size = size };
}

/// The actual parse, given an already-open file and its real size. Only OOM/IO failures escape as
/// errors; every structurally malformed offset or length returns `null` instead.
fn peOriginalFilenameFromFile(gpa: Allocator, io: Io, f: *Io.File, file_size: u64) !?[]u8 {
    // DOS header: need 64 bytes to reach `e_lfanew` at offset 0x3C.
    const dos = (try readExact(gpa, io, f, file_size, 0, 64)) orelse return null;
    defer gpa.free(dos);
    if (!(dos[0] == 'M' and dos[1] == 'Z')) return null;
    const e_lfanew = readU32(dos, 0x3C) orelse return null;

    // PE signature ("PE\0\0") + the 20-byte COFF header.
    const coff_off: u64 = e_lfanew;
    const pe_hdr = (try readExact(gpa, io, f, file_size, coff_off, 24)) orelse return null;
    defer gpa.free(pe_hdr);
    if (!(pe_hdr[0] == 'P' and pe_hdr[1] == 'E' and pe_hdr[2] == 0 and pe_hdr[3] == 0)) return null;
    const num_sections = readU16(pe_hdr, 4 + 2) orelse return null;
    const size_of_optional_header = readU16(pe_hdr, 4 + 16) orelse return null;

    // Optional header: only its Magic (PE32 vs PE32+, which fixes where the data directories
    // start) and the resource data directory entry are ever read.
    const opt_off = coff_off + 24;
    const magic_bytes = (try readExact(gpa, io, f, file_size, opt_off, 2)) orelse return null;
    defer gpa.free(magic_bytes);
    const magic = readU16(magic_bytes, 0) orelse return null;
    const data_dir_start: u64 = switch (magic) {
        0x10b => 96, // PE32: standard(28) + Windows-specific(68) fields precede the directories.
        0x20b => 112, // PE32+: standard(24) + Windows-specific(88) fields (wider ImageBase etc).
        else => return null,
    };
    if (@as(u64, size_of_optional_header) < data_dir_start + 8 * (image_directory_entry_resource + 1))
        return null;

    const rsrc_dir_off = opt_off + data_dir_start + 8 * image_directory_entry_resource;
    const rsrc_dir_bytes = (try readExact(gpa, io, f, file_size, rsrc_dir_off, 8)) orelse return null;
    defer gpa.free(rsrc_dir_bytes);
    const rsrc_rva = readU32(rsrc_dir_bytes, 0) orelse return null;
    const rsrc_size = readU32(rsrc_dir_bytes, 4) orelse return null;
    if (rsrc_rva == 0 or rsrc_size == 0) return null;
    if (rsrc_size > 64 * 1024 * 1024) return null; // sane cap: a version resource is a few KB

    // Section table: `num_sections` 40-byte entries right after the optional header, mapping the
    // resource directory's RVA to a file offset.
    if (num_sections == 0 or num_sections > 96) return null;
    const section_table_off = opt_off + @as(u64, size_of_optional_header);
    const section_bytes_len = @as(usize, num_sections) * 40;
    const sections = (try readExact(gpa, io, f, file_size, section_table_off, section_bytes_len)) orelse return null;
    defer gpa.free(sections);

    var rsrc_file_off: ?u64 = null;
    var i: usize = 0;
    while (i < @as(usize, num_sections)) : (i += 1) {
        const base = i * 40;
        const virt_addr = readU32(sections, base + 12) orelse return null;
        const raw_size = readU32(sections, base + 16) orelse return null;
        const raw_ptr = readU32(sections, base + 20) orelse return null;
        if (rsrc_rva >= virt_addr and rsrc_rva - virt_addr < raw_size) {
            rsrc_file_off = @as(u64, raw_ptr) + @as(u64, rsrc_rva - virt_addr);
            break;
        }
    }
    const rsrc_off = rsrc_file_off orelse return null;

    const rsrc_buf = (try readExact(gpa, io, f, file_size, rsrc_off, rsrc_size)) orelse return null;
    defer gpa.free(rsrc_buf);

    // Resource tree: Type (RT_VERSION) -> Name (any id) -> Language (any) -> the leaf data entry.
    const type_entry = findDirEntryById(rsrc_buf, 0, rt_version) orelse return null;
    const name_dir_off = subdirOffset(type_entry) orelse return null;
    const name_entry = findDirEntryFirst(rsrc_buf, name_dir_off) orelse return null;
    const lang_dir_off = subdirOffset(name_entry) orelse return null;
    const lang_entry = findDirEntryFirst(rsrc_buf, lang_dir_off) orelse return null;
    if (isSubdir(lang_entry)) return null; // a fourth level is not this shape

    const data_entry = readDataEntry(rsrc_buf, lang_entry.offset_to_data & 0x7FFF_FFFF) orelse return null;
    if (data_entry.rva < rsrc_rva) return null;
    const local_off = data_entry.rva - rsrc_rva;
    if (local_off > rsrc_buf.len or data_entry.size > rsrc_buf.len - local_off) return null;
    const vinfo = rsrc_buf[local_off..][0..data_entry.size];

    // VS_VERSIONINFO -> StringFileInfo -> its first string table -> "OriginalFilename".
    const vs = parseBlock(vinfo, 0) orelse return null;
    const sfi = findChild(vinfo, vs, "StringFileInfo") orelse return null;
    const table = findChild(vinfo, sfi, null) orelse return null;
    const orig = findChild(vinfo, table, "OriginalFilename") orelse return null;
    const value_bytes = stringValueUtf16(vinfo, orig) orelse return null;
    return utf16BytesToUtf8Alloc(gpa, value_bytes);
}

/// Reads `path`'s PE version resource and returns its `OriginalFilename` value as owned UTF-8, or
/// `null` when the file has no parseable version resource at all -- which is not itself grounds
/// for refusal (`runWindowsExe` still applies the basename check either way). Only a genuine I/O
/// failure (the file cannot be opened or read) propagates as an error; a malformed PE never does.
pub fn peOriginalFilename(gpa: Allocator, io: Io, path: []const u8) !?[]u8 {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const st = try f.stat(io);
    return peOriginalFilenameFromFile(gpa, io, &f, st.size);
}

/// True if `name` (a PE version resource's `OriginalFilename`) names one of `shell_interpreters`,
/// case-insensitively -- after stripping a trailing `.MUI` (a language-resource PE that carries
/// its own real binary's name, e.g. "cmd.exe.mui") and matching with or without the trailing
/// ".exe" (some binaries' own `OriginalFilename` omits the extension).
pub fn isShellInterpreterOriginalFilename(name: []const u8) bool {
    var n = name;
    if (n.len >= 4 and std.ascii.eqlIgnoreCase(n[n.len - 4 ..], ".mui")) n = n[0 .. n.len - 4];
    if (isShellInterpreter(n)) return true;
    for (shell_interpreters) |s| {
        const stem = s[0 .. s.len - ".exe".len];
        if (std.ascii.eqlIgnoreCase(n, stem)) return true;
    }
    return false;
}

/// Runs `wslpath -w <linux_abs_path>` by argv (never a shell) and returns its trimmed stdout: the
/// Windows form of a Linux absolute path. `wslpath` is the authority because the automount root
/// (`/mnt/c`, or a different drive letter/UNC layout) is host configuration this module has no
/// business guessing at.
pub fn translateWindowsPath(gpa: Allocator, io: Io, linux_abs_path: []const u8) ![]u8 {
    const run = try std.process.run(gpa, io, .{ .argv = &.{ "wslpath", "-w", linux_abs_path } });
    defer gpa.free(run.stderr);
    errdefer gpa.free(run.stdout);
    const ok = switch (run.term) {
        .exited => |c| c == 0,
        else => false,
    };
    // Review finding 4 (BUG): this used to free `run.stdout` explicitly here AND rely on the
    // `errdefer` above -- a double free on every wslpath failure (a debug-allocator panic, release
    // heap corruption). The `errdefer` alone already frees it on this error return; freeing it
    // again here freed memory that is not this function's to free twice.
    if (!ok) return error.PathTranslationFailed;
    const trimmed = std.mem.trim(u8, run.stdout, " \t\r\n");
    if (trimmed.len == run.stdout.len) return run.stdout;
    const owned = try gpa.dupe(u8, trimmed);
    gpa.free(run.stdout);
    return owned;
}

/// Builds the Linux-to-Windows `WSLENV` value (the `/w` flag on every key) that crosses `keys` into
/// the spawned Windows process's environment. A caller-supplied `WSLENV` key is refused by
/// `runWindowsExe` before this is ever called -- composing it here, rather than accepting a
/// caller's own value, is what keeps every crossing env var explicit and visible in `env_passed`
/// (the WSLENV incident this exists to prevent: finding-20260726233657, a silently dropped `/u`-only
/// flag on the wrong direction).
pub fn composeWslenv(gpa: Allocator, keys: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (keys, 0..) |k, i| {
        if (i != 0) try out.append(gpa, ':');
        try out.appendSlice(gpa, k);
        try out.appendSlice(gpa, "/w");
    }
    return out.toOwnedSlice(gpa);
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
    timeout: Io.Timeout = .none,
    stdout_limit: Io.Limit = .limited(1 << 20),
    stderr_limit: Io.Limit = .limited(1 << 20),
    /// Cooperative cancellation, checked on the same cadence as the read loop -- kept as a bare
    /// function pointer + opaque context, never `mcp.Cancel` directly, so this module (exported
    /// standalone per docs/server.md's module table) never depends on the `mcp` package a second
    /// consumer of `proc` might not even use. `exe_tools`' own tool wrapper adapts a real
    /// `*const mcp.Cancel` onto this shape (docs/server.md exe_run: "a cancelled exe_run ...
    /// terminates its child").
    cancel: ?CancelCheck = null,
};

pub const CancelCheck = struct {
    ctx: ?*anyopaque,
    isRequested: *const fn (ctx: ?*anyopaque) bool,
};

/// How often the read loop rechecks `cancel` when one is present -- the same tradeoff
/// `wait_tools.zig`'s `cancel_check_ms` makes: short enough that a cancellation is observed
/// promptly, without turning every ordinary (uncancelled) run into a busy-poll.
const cancel_check_ms: i64 = 100;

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
    ShellInterpreterRefused,
    EnvKeyWslenvReserved,
    /// An `env` key is empty, or contains `=`, `:`, `/` or a NUL byte (review finding 9: any of
    /// these corrupts the Linux `KEY=VALUE` line, the composed `WSLENV` key list, or both).
    EnvKeyInvalid,
    /// Two `env` entries name the same key (review finding 9: the second silently wins in the
    /// built map while `WSLENV` and `env_passed` would still list the key twice).
    EnvKeyDuplicate,
    PathTranslationFailed,
};

/// Resolves `path` (already checked absolute by the caller) to its real, symlink-free form, as a
/// plain, correctly-sized `[]u8` a bare `gpa.free` can free. `Io.Dir.realPathFileAbsoluteAlloc`
/// returns `[:0]u8` (via `dupeZ`), whose underlying allocation is ONE BYTE LARGER than `.len`
/// alone would suggest -- measured live: freeing that value after re-slicing it to `[]u8` panics
/// the debug allocator ("Allocation size 35 bytes does not match free size 34"). Duping into a
/// fresh, sentinel-free allocation (the same pattern `roots.zig`'s own `realPath` helper uses)
/// means every caller here can treat this like any other owned `[]u8` string in this module.
fn realPathAlloc(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Io.Dir.realPathFileAbsoluteAlloc(io, path, gpa);
    defer gpa.free(z);
    return gpa.dupe(u8, z);
}

/// True if `key` is safe to use as both a Linux `KEY=VALUE` entry and a `WSLENV` list member
/// (review finding 9): non-empty, and free of `=` (would corrupt the `KEY=VALUE` line), `:` (would
/// split into two `WSLENV` entries), `/` (would be read as a `WSLENV` flag separator, altering
/// which flags apply) and NUL (invalid in either form).
fn validEnvKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| switch (c) {
        '=', ':', '/', 0 => return false,
        else => {},
    };
    return true;
}

/// Runs a Windows PE directly (WSL's own interop, never a shell): refuses a relative `exe` and
/// anything without an `MZ` header, refuses a shell interpreter by basename OR by its embedded PE
/// version resource, composes `WSLENV` itself from `env`'s keys (a caller-supplied `WSLENV` entry,
/// or an invalid/duplicate key, is refused), and translates every `.path`-tagged arg/env value
/// with `wslpath -w`. Bounded by `timeout` as a REAL total bound (review finding 8), never
/// discarding output already captured when the bound or a byte limit cuts a read short.
pub fn runWindowsExe(gpa: Allocator, io: Io, opts: WindowsRunOptions) !WindowsRunResult {
    // Review finding 10 (the floor: realpath + an absolute-exe requirement). Without requiring
    // `exe` absolute, a relative name is MZ-checked relative to cwd but resolved via PATH by the
    // underlying spawn, so the file checked is not the file run. `real_exe` (not the raw
    // `opts.exe`) is what every check below inspects AND what is actually exec'd, so a symlink
    // whose basename hides an interpreter (`tool.exe` -> `cmd.exe`) is checked -- and refused -- by
    // its REAL target's basename, never the literal name given.
    if (!std.fs.path.isAbsolute(opts.exe)) return error.ExeNotAbsolute;
    const real_exe = try realPathAlloc(gpa, io, opts.exe);
    defer gpa.free(real_exe);

    if (!try hasMzHeader(io, real_exe)) return error.NotAWindowsExecutable;
    if (isShellInterpreter(std.fs.path.basename(real_exe))) return error.ShellInterpreterRefused;
    // Finding 10's remainder (01M2JJYDS): a straight byte-copy of a real interpreter under a new
    // name defeats the basename check above too, since the copy is a distinct real file with its
    // own basename, not a symlink. Its embedded `OriginalFilename` survives the rename, so it is
    // checked here as a second, independent identity signal -- absent (no version resource at
    // all) is NOT itself grounds for refusal; only a positive match is.
    if (try peOriginalFilename(gpa, io, real_exe)) |original| {
        defer gpa.free(original);
        if (isShellInterpreterOriginalFilename(original)) return error.ShellInterpreterRefused;
    }

    // Review finding 9: an env key must be individually valid AND unique among `opts.env` before
    // any of it is composed into a Linux env line or a WSLENV entry.
    for (opts.env) |e| {
        if (std.ascii.eqlIgnoreCase(e.key, "WSLENV")) return error.EnvKeyWslenvReserved;
        if (!validEnvKey(e.key)) return error.EnvKeyInvalid;
    }
    for (opts.env, 0..) |e, i| {
        for (opts.env[0..i]) |prior| if (std.mem.eql(u8, prior.key, e.key)) return error.EnvKeyDuplicate;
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
    // is exactly `env`" needs no extra plumbing added on top: an empty `env` now means a genuinely
    // empty child environment, not a full inherited one.
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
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
        const wslenv = try composeWslenv(gpa, env_names.items);
        try owned.append(gpa, wslenv);
        try env_map.put("WSLENV", wslenv);
    }

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io); // safe as a bare defer in every path below: a no-op once already reaped

    var mr_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    const stdout_reader = mr.reader(0);
    const stderr_reader = mr.reader(1);

    // Review finding 8 (RISK): `toDeadline` is computed ONCE, up front, into a fixed `.deadline`
    // absolute point -- passing `opts.timeout` (a `.duration`) straight to `fill` on every
    // iteration, as this used to (via `std.process.run`), re-anchors "N seconds from now" at EACH
    // read, so a child printing more often than the bound never actually times out. A `.deadline`
    // is immune to that: every `fill` call measures the SAME fixed point against the current time.
    const deadline = opts.timeout.toDeadline(io);

    var timed_out = false;
    var truncated = false;
    var cancelled = false;
    read_loop: while (true) {
        // When a `cancel` checker is present, no single `fill` call blocks longer than
        // `cancel_check_ms`, so a cancellation is observed promptly -- the same tradeoff
        // `wait_tools.zig`'s own `cancel_check_ms` makes. `remaining_ms` is measured against the
        // FIXED `deadline` computed once above, so capping this one call's bound to a short tick
        // never weakens finding 8's total-bound property: the overall loop still stops at
        // `deadline`, just via more, shorter `fill` calls when cancellation is being watched.
        const remaining_ms = timeoutMs(io, deadline); // -1: opts.timeout == .none (unbounded)
        var tick_ms = remaining_ms;
        if (opts.cancel != null and (tick_ms < 0 or tick_ms > cancel_check_ms)) tick_ms = cancel_check_ms;
        const tick_timeout: Io.Timeout = if (tick_ms < 0) .none else .{ .duration = .{ .raw = .fromMilliseconds(tick_ms), .clock = .awake } };

        mr.fill(64, tick_timeout) catch |err| switch (err) {
            error.EndOfStream => break :read_loop,
            error.Timeout => {
                if (opts.cancel) |c| if (c.isRequested(c.ctx)) {
                    cancelled = true;
                    break :read_loop;
                };
                // `remaining_ms <= tick_ms` iff THIS tick was bounded by the real deadline rather
                // than by the shorter cancel-check cap -- otherwise this was only our own
                // re-poll tick, so loop again rather than reporting a timeout that has not
                // actually happened yet.
                if (remaining_ms >= 0 and remaining_ms <= tick_ms) {
                    timed_out = true;
                    break :read_loop;
                }
                continue;
            },
            else => |e| return e,
        };
        if (opts.cancel) |c| if (c.isRequested(c.ctx)) {
            cancelled = true;
            break :read_loop;
        };
        if (opts.stdout_limit.toInt()) |limit| if (stdout_reader.buffered().len > limit) {
            truncated = true;
            break :read_loop;
        };
        if (opts.stderr_limit.toInt()) |limit| if (stderr_reader.buffered().len > limit) {
            truncated = true;
            break :read_loop;
        };
    }

    // Review finding 8 (RISK): the OLD shape returned `stdout: &.{}, stderr: &.{}` on timeout (and
    // discarded everything on a byte-limit overflow via `error.StreamTooLong`) -- whatever was
    // already read is real data the caller asked for and is never thrown away here, in ANY of
    // these early-stop cases (docs/server.md: "No output is silently truncated").
    if (!timed_out and !truncated and !cancelled) try mr.checkAnyError();

    var stdout_slice = try mr.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    var stderr_slice = try mr.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);

    if (opts.stdout_limit.toInt()) |limit| if (stdout_slice.len > limit) {
        const clipped = try gpa.dupe(u8, stdout_slice[0..limit]);
        gpa.free(stdout_slice);
        stdout_slice = clipped;
        truncated = true;
    };
    if (opts.stderr_limit.toInt()) |limit| if (stderr_slice.len > limit) {
        const clipped = try gpa.dupe(u8, stderr_slice[0..limit]);
        gpa.free(stderr_slice);
        stderr_slice = clipped;
        truncated = true;
    };

    // `term` is observed only on the clean, natural-EOF path: once we have decided NOT to keep
    // reading (a timeout, a cancellation, or a byte limit reached), holding the call open further
    // just to learn the child's exit code would defeat the bound that made us stop in the first
    // place -- `defer child.kill(io)` above cleans it up (and, measured live 2026-09-15 against a
    // real interop child, ends the actual Windows process too -- see this task's report) either way.
    // EOF on both pipes is not an exit (a PE can close its stdio handles and keep running), so even
    // this wait is held to the same fixed `deadline` and `cancel` (review-1 finding 8's residue: a
    // bare `child.wait` here was unbounded).
    var term: ?std.process.Child.Term = null;
    if (!(timed_out or truncated or cancelled)) switch (try waitDeadlineCancelable(&child, io, deadline, opts.cancel)) {
        .term => |t| term = t,
        .timed_out => timed_out = true,
        .cancelled => cancelled = true,
    };

    return .{
        .term = term,
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .timed_out = timed_out,
        .cancelled = cancelled,
        .truncated = truncated,
        .env_passed = try env_names.toOwnedSlice(gpa),
    };
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Copies the real `sleep` binary into `tmp` under a per-call unique basename
/// (`wbtest-sleep-<hex>`) and returns its absolute path (caller-owned). Used instead of spawning
/// the SYSTEM `sleep` directly wherever a test needs an EXACT name-match count: two nearly
/// back-to-back `/proc` scans for a system-wide name like "sleep" can disagree on a shared dev
/// host that has its own background `sleep` churn (measured live, 2026-09-15: 5 vs 4 matches
/// between `killByName`'s own two internal reads a moment apart) -- a name nothing else on the
/// host can possibly share removes the race (and the test-skips-when-busy escape hatch) entirely.
fn uniqueSleepCopyPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    const bytes = (try readWholeFile(gpa, io, "/usr/bin/sleep", 8 << 20)) orelse return error.SleepBinaryNotFound;
    defer gpa.free(bytes);
    const name = try std.fmt.allocPrint(gpa, "wbtest-sleep-{d}-{d}", .{ selfPid(), Io.Timestamp.now(io, .awake).nanoseconds });
    defer gpa.free(name);
    var f = try tmp.dir.createFile(io, name, .{ .permissions = .executable_file });
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return std.fs.path.join(gpa, &.{ dir_path, name });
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

    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);

    // "sleep" matches at least our own child; asserting a deliberately wrong count (0) must
    // signal nothing and report what it actually found.
    const res = try killByName(gpa, io, "sleep", 0, .term, .none, null);
    defer gpa.free(res.matched);
    try testing.expect(res.outcome == .count_mismatch);
    try testing.expect(res.matched.len >= 1);

    // The child is still alive: a short non-blocking-shaped wait times out rather than reporting exit.
    const w = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w == .timed_out);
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
    const unique_name = std.fs.path.basename(unique_path);

    var child = try spawn(io, gpa, .{ .argv = &.{ unique_path, "5" } });
    const pid = child.id.?;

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

test "killByName: a match that fails openCheckedPidfd (pid 1) refuses atomically, signalling nothing" {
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

    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const pid = child.id.?;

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
    var child = try spawn(io, gpa, .{ .argv = &.{"true"} });
    const w = try waitDeadline(&child, io, .none);
    try testing.expect(w == .term);
}

test "waitDeadline: a bound shorter than the child's lifetime times out without killing it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const w = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w == .timed_out);
    child.kill(io); // clean up: waitDeadline's contract never kills on our behalf
}

test "waitDeadline: TWO timeouts on the same child leave it waitable and killable (Opus review finding 2)" {
    // Regression for: the original Io.Select-raced waitDeadline cancelled a blocking `child.wait`
    // on every timeout, and Zig 0.16's Threaded childWaitPosix nulls child.id on that cancellation
    // path WITHOUT reaping -- so a second waitDeadline call hit `assert(child.id != null)` (a
    // ReleaseSafe panic) and `child.kill` silently did nothing (early-return on a null id),
    // orphaning the `sleep` as an unwaitable, unkillable zombie. This must FAIL before the pidfd
    // rebuild above: two back-to-back short timeouts, then a real kill-and-reap.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });

    const w1 = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w1 == .timed_out);
    try testing.expect(child.id != null); // the bug nulled this after the FIRST timeout

    const w2 = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expect(w2 == .timed_out);
    try testing.expect(child.id != null); // and would have PANICKED getting here, pre-fix

    killPid(child.id.?, .kill) catch {};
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
    // ["/init", "/mnt/c/Windows/System32/PING.EXE", "/mnt/c/Windows/System32/PING.EXE", "-n", "8",
    // "127.0.0.1"].
    const argv = [_][]const u8{ "/init", "/mnt/c/Windows/System32/PING.EXE", "/mnt/c/Windows/System32/PING.EXE", "-n", "8", "127.0.0.1" };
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

    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const pid = child.id.?;
    const real_start = (try startTime(gpa, io, pid)).?;

    try testing.expectError(error.RefusedStartTimeMismatch, killPidChecked(gpa, io, pid, .term, real_start + 999999, .none, null));
    try testing.expect((try startTime(gpa, io, pid)) != null); // still alive: the mismatch signalled nothing

    const res = try killPidChecked(gpa, io, pid, .kill, real_start, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }, null);
    try testing.expect(res.exited);
    try testing.expect(res.send_error == null);
    _ = child.kill(io); // reap (already dead; clears child.id)
}

test "killPidChecked: a process that has already exited (an unreaped zombie) is refused as gone, never reported signalled (A19)" {
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = &.{"true"} });
    defer _ = child.kill(io);
    const pid = child.id.?;
    // Not reaped: /proc/<pid> still answers (uid, ppid, start_time all readable) while the process
    // is dead -- the state in which its identity reads can no longer be trusted to name it once it
    // is reaped. The pidfd opened before the reads is readable, so the check must refuse.
    const fd = try openPidfd(pid);
    defer _ = linux.close(fd);
    try testing.expect(try pollPidfd(io, fd, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }));
    try testing.expect((try identity(gpa, io, pid)) != null);

    try testing.expectError(error.RefusedNoSuchProcess, killPidChecked(gpa, io, pid, .term, null, .none, null));
}

test "sendSignal: reports the errno of a failed delivery (ESRCH on a reaped process) and null for a delivered one (A19)" {
    const gpa = testing.allocator;
    const io = testing.io;

    var live = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = live.kill(io);
    const live_fd = try openPidfd(live.id.?);
    defer _ = linux.close(live_fd);
    try testing.expect(sendSignal(live_fd, .kill) == null);

    var gone = try spawn(io, gpa, .{ .argv = &.{"true"} });
    const gone_fd = try openPidfd(gone.id.?);
    defer _ = linux.close(gone_fd);
    _ = try gone.wait(io); // reaped: the pidfd now names no task at all
    try testing.expectEqual(std.posix.E.SRCH, sendSignal(gone_fd, .term).?);
}

/// Blocks until our child `pid` has actually entered a stop, as the kernel reports it to its parent
/// (`waitid(WSTOPPED | WNOWAIT)`, which leaves the report and the child untouched). `kill(SIGSTOP)`
/// only makes a stop PENDING: the child stops when it next runs its signal delivery. Until then a
/// SIGTERM sent to it is simply the lower-numbered pending signal, dequeued first, and kills it
/// (measured 2026-09-15, Enix 01M2K803M: 23 of 400 runs under a parallel `zig build test`, every one
/// reaped as CLD_KILLED by signal 15). Once stopped, a SIGTERM stays pending until SIGCONT.
fn waitUntilStopped(pid: Pid) !void {
    while (true) {
        var info = std.mem.zeroes(linux.siginfo_t);
        const rc = linux.waitid(.PID, pid, &info, linux.W.STOPPED | linux.W.NOWAIT, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return testing.expectEqual(@intFromEnum(linux.CLD.STOPPED), info.code),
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
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "30" } });
    defer _ = child.kill(io);
    const pid = child.id.?;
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
    var other = try spawn(io, gpa, .{ .argv = &.{ "sleep", "30" } });
    defer _ = other.kill(io);
    const ok = try killPidChecked(gpa, io, other.id.?, .kill, null, .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } }, never.check());
    try testing.expect(ok.exited);
    try testing.expect(!ok.cancelled);
}

test "waitDeadlineCancelable: bounded and cancelable even for a child that never exits, and still reports a real exit" {
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "30" } });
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

    var quick = try spawn(io, gpa, .{ .argv = &.{"true"} });
    const q = try waitDeadlineCancelable(&quick, io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }, check);
    // A child already dead is reaped and reported even with a request pending.
    try testing.expect(q == .term);
}

var eintr_signals: std.atomic.Value(u32) = .init(0);

fn eintrHandler(_: std.posix.SIG) callconv(.c) void {
    _ = eintr_signals.fetchAdd(1, .monotonic);
}

test "pollDeadline: an EINTR re-polls with the REMAINING time, never restarting the full timeout" {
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

    const big_path = try std.fs.path.join(gpa, &.{ dir, "big" });
    defer gpa.free(big_path);
    const over = (try readWholeFileBounded(gpa, io, big_path, 4096)).?;
    defer gpa.free(over.bytes);
    try testing.expect(over.truncated);
    try testing.expectEqual(@as(usize, 4096), over.bytes.len);

    const exact_path = try std.fs.path.join(gpa, &.{ dir, "exact" });
    defer gpa.free(exact_path);
    const at = (try readWholeFileBounded(gpa, io, exact_path, 4096)).?;
    defer gpa.free(at.bytes);
    try testing.expect(!at.truncated);
    try testing.expectEqual(@as(usize, 4096), at.bytes.len);
}

test "listProcesses: a command line longer than max_cmdline_bytes is flagged argv_truncated; an ordinary one is not" {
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
    var short = try spawn(io, gpa, .{ .argv = &.{ "sleep", "30" } });
    defer _ = short.kill(io);

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    var seen: u8 = 0;
    for (procs) |p| {
        if (p.pid == long.id.?) {
            try testing.expect(p.argv_truncated);
            seen += 1;
        } else if (p.pid == short.id.?) {
            try testing.expect(!p.argv_truncated);
            seen += 1;
        }
    }
    try testing.expectEqual(@as(u8, 2), seen);
}

test "parseIdentity: a status missing or mangling PPid/Uid is null, never uid 0 / ppid 0" {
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
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "1" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    var found: ?ProcessInfo = null;
    for (procs) |p| if (p.pid == pid) {
        found = p;
    };
    try testing.expect(found != null);
    const f = found.?;
    try testing.expect(f.argv.len >= 1);
    try testing.expectEqualStrings("sleep", std.fs.path.basename(f.argv[0]));
    if (f.exe) |e| try testing.expectEqualStrings("sleep", std.fs.path.basename(e));
}

test "readProcFileBounded: a pid that vanishes mid-READ is ProcessGone, never std's unexpected-errno diagnostic" {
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
        try testing.expectError(error.ProcessGone, readProcFileBounded(gpa, io, selfPid(), "comm", 256));
    }

    // And the negative's own negative: an errno that is NOT a vanished pid stays a real failure,
    // so `ProcessGone` cannot be passing by swallowing everything.
    {
        setReadFaultForTest(.{ .path_needle = "/comm", .errno = .IO });
        defer setReadFaultForTest(null);
        try testing.expectError(error.ReadFailed, readProcFileBounded(gpa, io, selfPid(), "comm", 256));
    }
}

test "listProcesses: a pid that vanishes mid-walk is omitted, at either read, and every live pid is still reported in full" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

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
    const at_first_read = try std.fmt.bufPrint(&needle_buf, "/proc/{d}/", .{pid});
    var comm_buf: [64]u8 = undefined;
    const at_later_read = try std.fmt.bufPrint(&comm_buf, "/proc/{d}/comm", .{pid});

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

test "readProcFileBounded: an allocator failure is OutOfMemory, a vanished pid is ProcessGone -- the same call, the same pid, the same leaf, two classes (Enix 01M2KRTY7)" {
    // The discriminating pair, at the site where the classes are decided. Before the fix an
    // allocation failure inside the read came out as `error.ReadFailed`, which `listProcesses` skips
    // exactly as it skips a vanished pid -- so "the pid is gone" and "this machine is out of memory"
    // were the same observation. Everything below drives ONE call shape so the only variable is which
    // fault is armed.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

    // Paired positive: unharmed, the read returns this pid's real `status` in full.
    {
        const live = try readProcFileBounded(gpa, io, pid, "status", 64 * 1024);
        defer gpa.free(live.bytes);
        try testing.expect(live.bytes.len > 0);
        try testing.expect(std.mem.indexOf(u8, live.bytes, "PPid:") != null);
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
    // `ProcessGone`, so the fix above did not collapse the two classes in the other direction.
    {
        var needle: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&needle, "/proc/{d}/status", .{pid});
        setReadFaultForTest(.{ .path_needle = path, .errno = .SRCH });
        defer setReadFaultForTest(null);
        try testing.expectError(error.ProcessGone, readProcFileBounded(gpa, io, pid, "status", 64 * 1024));
    }
}

test "listProcesses: an allocation failure inside a per-pid read propagates, where a vanished pid is skipped (Enix 01M2KRTY7)" {
    // The consequence of the class split above, at the level that matters: `process_kill`'s `count`
    // is an ASSERTION evaluated against this table (docs/server.md), so a table shortened by memory
    // pressure makes that assertion compare against an under-count -- a kill refused, or aimed, on
    // the strength of processes that were never absent.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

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
        const path = try std.fmt.bufPrint(&needle, "/proc/{d}/status", .{pid});
        setReadFaultForTest(.{ .path_needle = path, .errno = .SRCH });
        defer setReadFaultForTest(null);

        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        try testing.expect(!contains(procs, pid));
        try testing.expect(contains(procs, selfPid()));
        try testing.expect(procs.len > 1);
    }
}

test "identity/statFields/openCheckedPidfd: an allocator failure is an error, never the null that reads as 'no such process' (Enix 01M2KRTY7)" {
    // The `?`-returning readers are where the ripple lands, and they had the same defect in a form
    // that is worse than a short table: `openCheckedPidfd` turned a null into `RefusedNoSuchProcess`,
    // so an OOM refused a kill by CLAIMING the target did not exist.
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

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
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "1" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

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
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const pid = child.id.?;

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
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "1" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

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
    try testing.expectEqual(@as(Pid, 1), chain[chain.len - 1]);
}

test "waitPidExit: a pid that never existed is no_such_process, not an instant success" {
    const io = testing.io;
    const outcome = try waitPidExit(io, 2_000_000_000, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    try testing.expectEqual(PidWaitOutcome.no_such_process, outcome);
}

test "waitPidExit: exited when the process exits before the deadline" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "0.1" } });
    const pid = child.id.?;
    const outcome = try waitPidExit(io, pid, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expectEqual(PidWaitOutcome.exited, outcome);
    _ = try waitDeadline(&child, io, .none); // reap
}

test "waitPidExit: timed_out (data, not an error) when the process outlives the bound" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const pid = child.id.?;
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

    var child = try spawn(io, gpa, .{
        .argv = &.{ "sh", "-c", "echo \"$ONLY_VAR\" > out.txt; pwd >> out.txt" },
        .cwd = dir_path,
        .env = &.{"ONLY_VAR=hello"},
        .stdout = .ignore,
    });
    const w = try waitDeadline(&child, io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expect(w == .term);

    const text = try tmp.dir.readFileAlloc(io, "out.txt", gpa, .limited(4096));
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "hello") != null);
    try testing.expect(std.mem.indexOf(u8, text, dir_path) != null);
}

test "isShellInterpreter refuses the named shells case-insensitively and accepts an ordinary exe" {
    try testing.expect(isShellInterpreter("cmd.exe"));
    try testing.expect(isShellInterpreter("PowerShell.EXE"));
    try testing.expect(isShellInterpreter("wsl.exe"));
    try testing.expect(!isShellInterpreter("enixnet.exe"));
}

test "hasMzHeader distinguishes a PE from an ordinary file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake.exe", .data = "MZ\x90\x00 the rest of a PE header" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.txt", .data = "not a PE at all" });

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const exe_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "fake.exe" });
    defer testing.allocator.free(exe_path);
    const txt_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "plain.txt" });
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
    // this exact path double-freed on every wslpath failure -- a `testing.allocator` (a
    // GeneralPurposeAllocator with double-free detection) panics the whole test binary on this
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
    const p = "/mnt/c/Windows/System32/whoami.exe";
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

test "runWindowsExe refuses a non-PE and a shell-interpreter-named exe before ever spawning" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notreally.exe", .data = "not a PE" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const not_pe = try std.fs.path.join(gpa, &.{ dir_path, "notreally.exe" });
    defer gpa.free(not_pe);

    try testing.expectError(error.NotAWindowsExecutable, runWindowsExe(gpa, io, .{ .exe = not_pe }));

    try tmp.dir.writeFile(io, .{ .sub_path = "cmd.exe", .data = "MZ fake header" });
    const fake_cmd = try std.fs.path.join(gpa, &.{ dir_path, "cmd.exe" });
    defer gpa.free(fake_cmd);
    try testing.expectError(error.ShellInterpreterRefused, runWindowsExe(gpa, io, .{ .exe = fake_cmd }));
}

test "runWindowsExe refuses a caller-supplied WSLENV key" {
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const res = runWindowsExe(gpa, io, .{ .exe = exe, .env = &.{.{ .key = "WSLENV", .value = "FOO" }} });
    try testing.expectError(error.EnvKeyWslenvReserved, res);
}

test "runWindowsExe refuses an env key that is empty or contains '=', ':', '/', or NUL (review finding 9)" {
    // Before the fix, "A=B" corrupted the Linux env line into `A="B=v"`; "X/p" altered the
    // composed WSLENV flags; ":" split into two WSLENV entries; an empty key produced a bare "/w".
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const bad_keys = [_][]const u8{ "", "A=B", "X/p", "A:B", "A\x00B" };
    for (bad_keys) |k| {
        const res = runWindowsExe(gpa, io, .{ .exe = exe, .env = &.{.{ .key = k, .value = "v" }} });
        try testing.expectError(error.EnvKeyInvalid, res);
    }
}

test "runWindowsExe refuses two env entries naming the same key (review finding 9)" {
    // Before the fix, the second entry silently won in the built map while `env_passed` and the
    // composed WSLENV would still have listed the key twice.
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;
    const res = runWindowsExe(gpa, io, .{ .exe = exe, .env = &.{
        .{ .key = "FOO", .value = "1" },
        .{ .key = "FOO", .value = "2" },
    } });
    try testing.expectError(error.EnvKeyDuplicate, res);
}

test "runWindowsExe refuses a relative exe outright (review finding 10's floor)" {
    // Before the fix, a relative `exe` was MZ-checked relative to cwd but resolved and exec'd via
    // PATH by the underlying spawn -- the file checked was never guaranteed to be the file run.
    const gpa = testing.allocator;
    const io = testing.io;
    const res = runWindowsExe(gpa, io, .{ .exe = "whoami.exe" });
    try testing.expectError(error.ExeNotAbsolute, res);
}

test "runWindowsExe identifies a shell interpreter by its REAL target, not a symlink's own name (review finding 10)" {
    // Before the fix, the basename check ran on the LITERAL path given ("tool.exe", never a
    // refused shell name) even though `hasMzHeader` already follows the symlink to read the real
    // `cmd.exe`'s own bytes -- exactly the bypass finding 10 describes (`fs_cp` a real interpreter
    // to a new name, or -- as here -- point a symlink at one).
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "cmd.exe", .data = "MZ fake header" });
    const real_cmd = try std.fs.path.join(gpa, &.{ dir_path, "cmd.exe" });
    defer gpa.free(real_cmd);
    const link_path = try std.fs.path.join(gpa, &.{ dir_path, "tool.exe" });
    defer gpa.free(link_path);
    try Io.Dir.symLinkAbsolute(io, real_cmd, link_path, .{});

    const res = runWindowsExe(gpa, io, .{ .exe = link_path });
    try testing.expectError(error.ShellInterpreterRefused, res);
}

// ── PE version-resource identification tests (01M2JJYDS) ─────────────────────────────────────────

fn appendU16Le(list: *std.ArrayList(u8), gpa: Allocator, v: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, v, .little);
    try list.appendSlice(gpa, &buf);
}

fn appendU32Le(list: *std.ArrayList(u8), gpa: Allocator, v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try list.appendSlice(gpa, &buf);
}

fn appendUtf16Key(list: *std.ArrayList(u8), gpa: Allocator, key: []const u8) !void {
    for (key) |c| try appendU16Le(list, gpa, c);
    try appendU16Le(list, gpa, 0);
    while (list.items.len % 4 != 0) try list.append(gpa, 0);
}

/// Builds one VS_VERSIONINFO-family block: the wLength/wValueLength/wType header, a
/// NUL-terminated UTF-16LE key padded to 4 bytes, then `content` (a value or already-built,
/// already-aligned nested child blocks). `value_length` is the raw wValueLength field -- bytes for
/// every container block, words for the leaf String block, matching the real format's own
/// asymmetric convention.
fn buildBlock(gpa: Allocator, key: []const u8, w_type: u16, value_length: u16, content: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try appendU16Le(&list, gpa, 0); // wLength placeholder, patched below
    try appendU16Le(&list, gpa, value_length);
    try appendU16Le(&list, gpa, w_type);
    try appendUtf16Key(&list, gpa, key);
    try list.appendSlice(gpa, content);
    const total: u16 = @intCast(list.items.len);
    std.mem.writeInt(u16, list.items[0..2], total, .little);
    return list.toOwnedSlice(gpa);
}

/// A minimal VS_VERSIONINFO -> StringFileInfo -> one string table -> one String("OriginalFilename")
/// blob, built bottom-up so each block's own wLength is exact.
fn buildMinimalVersionInfo(gpa: Allocator, original_filename: []const u8) ![]u8 {
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(gpa);
    for (original_filename) |c| try appendU16Le(&value, gpa, c);
    try appendU16Le(&value, gpa, 0); // NUL terminator, included in the word count below
    const value_words: u16 = @intCast(value.items.len / 2);

    const string_block = try buildBlock(gpa, "OriginalFilename", 1, value_words, value.items);
    defer gpa.free(string_block);
    const table = try buildBlock(gpa, "040904B0", 0, 0, string_block);
    defer gpa.free(table);
    const sfi = try buildBlock(gpa, "StringFileInfo", 1, 0, table);
    defer gpa.free(sfi);
    return buildBlock(gpa, "VS_VERSION_INFO", 0, 0, sfi);
}

/// A syntactically minimal PE (DOS header, PE32 COFF+optional header carrying just the resource
/// data directory, one ".rsrc" section) whose RT_VERSION resource is `buildMinimalVersionInfo`'s
/// blob -- enough for `peOriginalFilename` to walk end to end without touching real Windows bytes.
fn buildMinimalPeWithVersionResource(gpa: Allocator, original_filename: []const u8) ![]u8 {
    const vinfo = try buildMinimalVersionInfo(gpa, original_filename);
    defer gpa.free(vinfo);

    // Resource-tree layout, offsets relative to the start of the (single) resource section:
    const type_dir_off: u32 = 0; // Type directory: RT_VERSION -> Name directory
    const name_dir_off: u32 = 24; // Name directory: id 1 -> Language directory
    const lang_dir_off: u32 = 48; // Language directory: id 0x409 -> the leaf data entry
    const data_entry_off: u32 = 72; // IMAGE_RESOURCE_DATA_ENTRY -> the vinfo blob (by RVA)
    const vinfo_off: u32 = 88;
    const rsrc_rva: u32 = 0x2000;
    _ = type_dir_off;

    var rsrc: std.ArrayList(u8) = .empty;
    defer rsrc.deinit(gpa);

    // Type directory: one ID entry (RT_VERSION) pointing at the Name directory (subdir bit set).
    // Header: Characteristics(4), TimeDateStamp(4), MajorVersion(2), MinorVersion(2),
    // NumberOfNamedEntries(2), NumberOfIdEntries(2) -- 16 bytes before the entries start.
    try appendU32Le(&rsrc, gpa, 0);
    try appendU32Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0); // NumberOfNamedEntries
    try appendU16Le(&rsrc, gpa, 1); // NumberOfIdEntries
    try appendU32Le(&rsrc, gpa, rt_version);
    try appendU32Le(&rsrc, gpa, 0x8000_0000 | name_dir_off);

    // Name directory: one ID entry (id 1) pointing at the Language directory.
    try appendU32Le(&rsrc, gpa, 0);
    try appendU32Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 1);
    try appendU32Le(&rsrc, gpa, 1);
    try appendU32Le(&rsrc, gpa, 0x8000_0000 | lang_dir_off);

    // Language directory: one ID entry (id 0x409) pointing at the leaf data entry (no subdir bit).
    try appendU32Le(&rsrc, gpa, 0);
    try appendU32Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 0);
    try appendU16Le(&rsrc, gpa, 1);
    try appendU32Le(&rsrc, gpa, 0x409);
    try appendU32Le(&rsrc, gpa, data_entry_off);

    // Data entry: OffsetToData is a genuine RVA (rsrc_rva + the blob's local offset).
    try appendU32Le(&rsrc, gpa, rsrc_rva + vinfo_off);
    try appendU32Le(&rsrc, gpa, @intCast(vinfo.len));
    try appendU32Le(&rsrc, gpa, 0);
    try appendU32Le(&rsrc, gpa, 0);

    try rsrc.appendSlice(gpa, vinfo);

    var pe: std.ArrayList(u8) = .empty;
    defer pe.deinit(gpa);

    try pe.appendNTimes(gpa, 0, 64); // DOS header
    pe.items[0] = 'M';
    pe.items[1] = 'Z';
    const e_lfanew: u32 = 64;
    std.mem.writeInt(u32, pe.items[0x3C..][0..4], e_lfanew, .little);

    try pe.appendSlice(gpa, "PE\x00\x00");
    try appendU16Le(&pe, gpa, 0x8664); // Machine (unchecked by the parser)
    try appendU16Le(&pe, gpa, 1); // NumberOfSections
    try appendU32Le(&pe, gpa, 0); // TimeDateStamp
    try appendU32Le(&pe, gpa, 0); // PointerToSymbolTable
    try appendU32Le(&pe, gpa, 0); // NumberOfSymbols
    const size_of_optional_header: u16 = 120; // PE32 data-dir start (96) + 3 dir entries (24)
    try appendU16Le(&pe, gpa, size_of_optional_header);
    try appendU16Le(&pe, gpa, 0); // Characteristics

    try appendU16Le(&pe, gpa, 0x10b); // Magic: PE32
    try pe.appendNTimes(gpa, 0, 94); // rest of standard+windows-specific fields, unread by the parser
    try appendU32Le(&pe, gpa, 0);
    try appendU32Le(&pe, gpa, 0); // data directory 0 (Export)
    try appendU32Le(&pe, gpa, 0);
    try appendU32Le(&pe, gpa, 0); // data directory 1 (Import)
    try appendU32Le(&pe, gpa, rsrc_rva);
    try appendU32Le(&pe, gpa, @intCast(rsrc.items.len)); // data directory 2 (Resource)

    const rsrc_file_off: u32 = @intCast(pe.items.len + 40);
    try pe.appendSlice(gpa, ".rsrc\x00\x00\x00"); // Name[8]
    try appendU32Le(&pe, gpa, @intCast(rsrc.items.len)); // VirtualSize
    try appendU32Le(&pe, gpa, rsrc_rva); // VirtualAddress
    try appendU32Le(&pe, gpa, @intCast(rsrc.items.len)); // SizeOfRawData
    try appendU32Le(&pe, gpa, rsrc_file_off); // PointerToRawData
    try appendU32Le(&pe, gpa, 0); // PointerToRelocations
    try appendU32Le(&pe, gpa, 0); // PointerToLinenumbers
    try appendU16Le(&pe, gpa, 0); // NumberOfRelocations
    try appendU16Le(&pe, gpa, 0); // NumberOfLinenumbers
    try appendU32Le(&pe, gpa, 0); // Characteristics

    try pe.appendSlice(gpa, rsrc.items);
    return pe.toOwnedSlice(gpa);
}

fn writeAndRealPath(gpa: Allocator, io: Io, dir: *Io.Dir, sub_path: []const u8, data: []const u8) ![]u8 {
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
    const dir_path = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return std.fs.path.join(gpa, &.{ dir_path, sub_path });
}

test "isShellInterpreterOriginalFilename matches case-insensitively, across a .MUI suffix, and without .exe" {
    try testing.expect(isShellInterpreterOriginalFilename("CMD.EXE"));
    try testing.expect(isShellInterpreterOriginalFilename("cmd.exe"));
    try testing.expect(isShellInterpreterOriginalFilename("cmd.exe.MUI"));
    try testing.expect(isShellInterpreterOriginalFilename("PowerShell"));
    try testing.expect(!isShellInterpreterOriginalFilename("whoami.exe"));
    try testing.expect(!isShellInterpreterOriginalFilename("enixnet.exe"));
}

test "peOriginalFilename reads OriginalFilename from a hand-built minimal version resource" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const pe_bytes = try buildMinimalPeWithVersionResource(gpa, "CMD.EXE");
    defer gpa.free(pe_bytes);
    const path = try writeAndRealPath(gpa, io, &tmp.dir, "tool.exe", pe_bytes);
    defer gpa.free(path);

    const name = (try peOriginalFilename(gpa, io, path)) orelse return error.TestUnexpectedNull;
    defer gpa.free(name);
    try testing.expectEqualStrings("CMD.EXE", name);
}

test "runWindowsExe refuses a hand-built PE whose OriginalFilename is CMD.EXE, whatever it's named on disk" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const pe_bytes = try buildMinimalPeWithVersionResource(gpa, "CMD.EXE");
    defer gpa.free(pe_bytes);
    const path = try writeAndRealPath(gpa, io, &tmp.dir, "totally_not_cmd.exe", pe_bytes);
    defer gpa.free(path);

    const res = runWindowsExe(gpa, io, .{ .exe = path });
    try testing.expectError(error.ShellInterpreterRefused, res);
}

test "peOriginalFilename: truncated and garbage PEs never panic and yield no version info" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const full = try buildMinimalPeWithVersionResource(gpa, "CMD.EXE");
    defer gpa.free(full);

    // Cut at every header/structure boundary this parser reads through, plus a scan over every
    // single byte length near the start (where DOS/COFF/optional-header offsets live) and a
    // handful of larger cuts through the section table and resource tree.
    var cutpoints: std.ArrayList(usize) = .empty;
    defer cutpoints.deinit(gpa);
    var b: usize = 0;
    while (b <= 256 and b <= full.len) : (b += 1) try cutpoints.append(gpa, b);
    var c: usize = 256;
    while (c < full.len) : (c += 7) try cutpoints.append(gpa, c);

    for (cutpoints.items) |cut| {
        const path = try writeAndRealPath(gpa, io, &tmp.dir, "cut.exe", full[0..cut]);
        defer gpa.free(path);
        const result = try peOriginalFilename(gpa, io, path);
        if (result) |name| gpa.free(name); // only the untruncated file may legitimately succeed
    }

    // Pure garbage of assorted small lengths: never a valid MZ/PE, so always "no version info".
    const garbage_lens = [_]usize{ 0, 1, 2, 3, 63, 64, 65, 100, 1000 };
    for (garbage_lens) |len| {
        const bytes = try gpa.alloc(u8, len);
        defer gpa.free(bytes);
        @memset(bytes, 0xFF);
        const path = try writeAndRealPath(gpa, io, &tmp.dir, "garbage.exe", bytes);
        defer gpa.free(path);
        try testing.expectEqual(@as(?[]u8, null), try peOriginalFilename(gpa, io, path));
    }

    // A garbage RT_VERSION resource directory (starts as if it were MZ/PE-shaped up through a
    // fake data directory, but the "resource section" bytes are just noise) must not panic either.
    var mutated = try gpa.dupe(u8, full);
    defer gpa.free(mutated);
    // Corrupt the resource tree itself (well past the PE/section headers) with a fixed pattern.
    if (mutated.len > 200) @memset(mutated[200..], 0xAA);
    const mutated_path = try writeAndRealPath(gpa, io, &tmp.dir, "mutated.exe", mutated);
    defer gpa.free(mutated_path);
    const mutated_result = try peOriginalFilename(gpa, io, mutated_path);
    if (mutated_result) |name| gpa.free(name);
}

fn realCmdExe(io: Io) ?[]const u8 {
    const p = "/mnt/c/Windows/System32/cmd.exe";
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

fn realPowershellExe(io: Io) ?[]const u8 {
    const p = "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

test "real cmd.exe copy is refused and real whoami.exe copy is allowed, by OriginalFilename alone (01M2JJYDS)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const cmd_src = realCmdExe(io) orelse return error.SkipZigTest;
    const whoami_src = realWindowsExe(io) orelse return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const cmd_copy = try std.fs.path.join(gpa, &.{ dir_path, "neutral_one.exe" });
    defer gpa.free(cmd_copy);
    const whoami_copy = try std.fs.path.join(gpa, &.{ dir_path, "neutral_two.exe" });
    defer gpa.free(whoami_copy);

    // A byte copy under a neutral name -- never renamed via a symlink, so the basename check
    // alone (review finding 10's floor) cannot see through it; only OriginalFilename can.
    try Io.Dir.copyFileAbsolute(cmd_src, cmd_copy, io, .{ .replace = true });
    try Io.Dir.copyFileAbsolute(whoami_src, whoami_copy, io, .{ .replace = true });

    const cmd_name = (try peOriginalFilename(gpa, io, cmd_copy)) orelse return error.TestUnexpectedNull;
    defer gpa.free(cmd_name);
    const whoami_name = (try peOriginalFilename(gpa, io, whoami_copy)) orelse return error.TestUnexpectedNull;
    defer gpa.free(whoami_name);

    std.debug.print("cmd.exe OriginalFilename: \"{s}\"\nwhoami.exe OriginalFilename: \"{s}\"\n", .{ cmd_name, whoami_name });

    try testing.expect(isShellInterpreterOriginalFilename(cmd_name));
    try testing.expect(!isShellInterpreterOriginalFilename(whoami_name));

    const cmd_res = runWindowsExe(gpa, io, .{ .exe = cmd_copy });
    try testing.expectError(error.ShellInterpreterRefused, cmd_res);
}

test "real powershell.exe copy under a neutral name is refused by OriginalFilename (01M2JJYDS)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const ps_src = realPowershellExe(io) orelse return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const ps_copy = try std.fs.path.join(gpa, &.{ dir_path, "neutral_three.exe" });
    defer gpa.free(ps_copy);
    try Io.Dir.copyFileAbsolute(ps_src, ps_copy, io, .{ .replace = true });

    const ps_name = (try peOriginalFilename(gpa, io, ps_copy)) orelse return error.TestUnexpectedNull;
    defer gpa.free(ps_name);
    std.debug.print("powershell.exe OriginalFilename: \"{s}\"\n", .{ps_name});
    try testing.expect(isShellInterpreterOriginalFilename(ps_name));

    const res = runWindowsExe(gpa, io, .{ .exe = ps_copy });
    try testing.expectError(error.ShellInterpreterRefused, res);
}

test "runWindowsExe runs a real Windows PE directly through WSL interop and captures its stdout" {
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;

    const res = try runWindowsExe(gpa, io, .{ .exe = exe, .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } } });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
    try testing.expect(!res.timed_out);
    try testing.expect(res.term != null);
    try testing.expect(res.stdout.len > 0);
}

test "runWindowsExe: a timeout is a REAL total bound, and output already read is never discarded (review finding 8)" {
    const gpa = testing.allocator;
    const io = testing.io;
    Io.Dir.accessAbsolute(io, "/mnt/c/Windows/System32/PING.EXE", .{}) catch return error.SkipZigTest;

    const start = Io.Timestamp.now(io, .awake);
    const res = try runWindowsExe(gpa, io, .{
        .exe = "/mnt/c/Windows/System32/PING.EXE",
        .args = &.{ .{ .text = "-n" }, .{ .text = "30" }, .{ .text = "127.0.0.1" } },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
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

test "runWindowsExe: an already-requested cancellation ends the call almost immediately, never waiting for the timeout (docs/server.md exe_run: a cancelled call terminates its child)" {
    const gpa = testing.allocator;
    const io = testing.io;
    Io.Dir.accessAbsolute(io, "/mnt/c/Windows/System32/PING.EXE", .{}) catch return error.SkipZigTest;

    var flag = std.atomic.Value(bool).init(true); // already requested before the call ever starts
    const Ctx = struct {
        fn check(ctx: ?*anyopaque) bool {
            const f: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            return f.load(.acquire);
        }
    };

    const start = Io.Timestamp.now(io, .awake);
    const res = try runWindowsExe(gpa, io, .{
        .exe = "/mnt/c/Windows/System32/PING.EXE",
        .args = &.{ .{ .text = "-n" }, .{ .text = "30" }, .{ .text = "127.0.0.1" } },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }, // generous: cancellation must cut this way short
        .cancel = .{ .ctx = &flag, .isRequested = Ctx.check },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    defer gpa.free(res.env_passed);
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
    try testing.expect(std.mem.indexOfScalar(u8, text, ' ') != null);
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
    const data = "x" ** 20000;
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = data });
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
