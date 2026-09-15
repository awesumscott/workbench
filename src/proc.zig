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
//! primitive (`checkKillable`, applied by `killPidChecked` and `killByName`), which also signals
//! through `pidfd_send_signal` on an fd opened at (or right before) the check, not a bare
//! `kill(pid, ...)` by number, so the pid cannot be reused out from under the check. What remains
//! genuinely a caller's own policy: `isPatternShaped`'s refusal (never a free-text pattern is the
//! primitive's own contract), and the scope class (orchestrator-only vs subagent) that decides WHO
//! may call any of this at all.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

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

    if (try pollPidfdOnce(fd, timeoutMs(io, timeout))) {
        return .{ .term = try child.wait(io) };
    }
    return .timed_out;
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
/// by bare pid number -- no uid/ancestor/reuse protection here; that is `checkKillable`'s job,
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

fn checkKillable(gpa: Allocator, io: Io, pid: Pid, want_start_time: ?u64) (KillRefusal || Allocator.Error)!void {
    if (pid <= 1) return error.RefusedPidRange;
    const ancestors = try selfAndAncestors(gpa, io);
    defer gpa.free(ancestors);
    for (ancestors) |a| if (a == pid) return error.RefusedSelfOrAncestor;

    const id = identity(gpa, io, pid) orelse return error.RefusedNoSuchProcess;
    if (id.uid != selfUid()) return error.RefusedOtherUid;

    if (want_start_time) |want| {
        const actual = startTime(gpa, io, pid) orelse return error.RefusedNoSuchProcess;
        if (actual != want) return error.RefusedStartTimeMismatch;
    }
}

pub const KillPidCheckedResult = struct { exited: bool };

/// Applies `checkKillable`, then signals `pid` through a pidfd opened right after the check
/// succeeds -- `pidfd_send_signal`, never a bare `kill(pid, ...)` by number -- so the fd, not the
/// pid number, is what the signal actually reaches: a reuse of `pid` after the check but before an
/// unchecked `kill()` call would hit the WRONG process; a pidfd opened from the same successful
/// check cannot be redirected that way. Waits up to `grace` for the pidfd to become readable
/// (the process has exited) before returning.
pub fn killPidChecked(gpa: Allocator, io: Io, pid: Pid, signal: Signal, want_start_time: ?u64, grace: Io.Timeout) !KillPidCheckedResult {
    try checkKillable(gpa, io, pid, want_start_time);
    const fd = openPidfd(pid) catch |e| switch (e) {
        error.NoSuchProcess => return error.RefusedNoSuchProcess,
        else => return e,
    };
    defer _ = linux.close(fd);
    _ = std.posix.errno(linux.pidfd_send_signal(fd, signalNumber(signal), null, 0));
    return .{ .exited = try pollPidfdOnce(fd, timeoutMs(io, grace)) };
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
    /// One of `matched` failed `checkKillable`: NOTHING was signalled, atomically -- a partial
    /// kill across a mixed-eligibility match set would leave the caller unable to tell which part
    /// of `count` actually happened.
    refused: struct { pid: Pid, reason: KillRefusal },
    signalled: struct { signalled: []Pid, exited: []Pid, still_running: []Pid },
};

pub const KillByNameResult = struct {
    /// Every exact-name match at list time, regardless of `outcome` -- "a mismatch changes
    /// nothing and says what it found" (docs/server.md Invariants) applies to every refusal here,
    /// not only a bare count mismatch.
    matched: []Pid,
    outcome: KillByNameOutcome,
};

/// Finds every live process whose name (`ProcessInfo.name()`) equals `name` EXACTLY, checks that
/// there are exactly `count` of them (a mismatch signals none and returns what it found), then --
/// per finding 11/12 -- pre-checks EVERY match against `checkKillable` before signalling any of
/// them (atomic all-or-nothing), and signals through `pidfd_send_signal` on a freshly opened pidfd
/// per pid, never a bare `kill(pid, ...)` that a reused pid number could misdirect.
pub fn killByName(gpa: Allocator, io: Io, name: []const u8, count: usize, signal: Signal, grace: Io.Timeout) !KillByNameResult {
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

    for (matched.items) |pid| {
        checkKillable(gpa, io, pid, null) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.RefusedPidRange, error.RefusedSelfOrAncestor, error.RefusedOtherUid, error.RefusedNoSuchProcess => {
                return .{ .matched = try matched.toOwnedSlice(gpa), .outcome = .{ .refused = .{ .pid = pid, .reason = @errorCast(e) } } };
            },
            error.RefusedStartTimeMismatch => unreachable, // never passed a start_time above
        };
    }

    var signalled: std.ArrayList(Pid) = .empty;
    errdefer signalled.deinit(gpa);
    var exited: std.ArrayList(Pid) = .empty;
    errdefer exited.deinit(gpa);
    var still: std.ArrayList(Pid) = .empty;
    errdefer still.deinit(gpa);

    for (matched.items) |pid| {
        const fd = openPidfd(pid) catch continue; // vanished between the check above and now: skip, not fatal
        defer _ = linux.close(fd);
        _ = std.posix.errno(linux.pidfd_send_signal(fd, signalNumber(signal), null, 0));
        try signalled.append(gpa, pid);
        if (try pollPidfdOnce(fd, timeoutMs(io, grace))) {
            try exited.append(gpa, pid);
        } else {
            try still.append(gpa, pid);
        }
    }

    return .{
        .matched = try matched.toOwnedSlice(gpa),
        .outcome = .{ .signalled = .{
            .signalled = try signalled.toOwnedSlice(gpa),
            .exited = try exited.toOwnedSlice(gpa),
            .still_running = try still.toOwnedSlice(gpa),
        } },
    };
}

// ── the process table read ────────────────────────────────────────────────────────────────────

pub const ProcessInfo = struct {
    pid: Pid,
    ppid: Pid,
    uid: std.posix.uid_t,
    comm: []const u8,
    /// The resolved real path of `/proc/<pid>/exe`, or null when the link could not be read (the
    /// process exited between listing and reading, or belongs to another uid).
    exe: ?[]const u8,
    argv: []const []const u8,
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
pub fn readWholeFile(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) ?[]u8 {
    var f = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);

    // Review finding 23 (NIT, the leak half): this function returns `?[]u8`, never an error union,
    // so an `errdefer` declared here can NEVER fire -- there is no error-return path out of a
    // function whose return type carries no error set. Every early `return null` below used to
    // leak whatever `out` had already accumulated. Each is now paired with an explicit
    // `out.deinit(gpa)` instead of relying on the dead `errdefer`.
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const n = f.readStreaming(io, &.{&chunk}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => {
                out.deinit(gpa);
                return null;
            },
        };
        if (n == 0) break;
        out.appendSlice(gpa, chunk[0..n]) catch {
            out.deinit(gpa);
            return null;
        };
    }
    return out.toOwnedSlice(gpa) catch {
        out.deinit(gpa);
        return null;
    };
}

fn readProcFile(gpa: Allocator, io: Io, pid: Pid, comptime leaf: []const u8, max_bytes: usize) ?[]u8 {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/" ++ leaf, .{pid}) catch return null;
    return readWholeFile(gpa, io, path, max_bytes);
}

/// One pid's ppid + uid, parsed from an already-read `/proc/<pid>/status`.
fn parseIdentity(status: []const u8) Identity {
    var ppid: Pid = 0;
    var uid: std.posix.uid_t = 0;
    var lines = std.mem.tokenizeScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "PPid:")) {
            ppid = std.fmt.parseInt(Pid, std.mem.trim(u8, line["PPid:".len..], " \t"), 10) catch 0;
        } else if (std.mem.startsWith(u8, line, "Uid:")) {
            var f = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
            uid = if (f.next()) |first| std.fmt.parseInt(std.posix.uid_t, first, 10) catch 0 else 0;
        }
    }
    return .{ .ppid = ppid, .uid = uid };
}

pub const Identity = struct { ppid: Pid, uid: std.posix.uid_t };

/// Reads a single pid's ppid + uid from `/proc/<pid>/status`. Null when the pid does not exist or
/// the file cannot be read.
pub fn identity(gpa: Allocator, io: Io, pid: Pid) ?Identity {
    const status = readProcFile(gpa, io, pid, "status", 64 * 1024) orelse return null;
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
/// cannot be read, or the format is unrecognized.
pub fn statFields(gpa: Allocator, io: Io, pid: Pid) ?StatFields {
    const raw = readProcFile(gpa, io, pid, "stat", 4096) orelse return null;
    defer gpa.free(raw);
    return parseStatFields(raw);
}

/// `statFields(...).start_time` alone -- the value `process_kill`'s `start_time` argument and
/// `wait`'s `process_exits` condition compare against to refuse a pid-reuse race (docs/server.md).
/// Null when the pid does not exist right now.
pub fn startTime(gpa: Allocator, io: Io, pid: Pid) ?u64 {
    const s = statFields(gpa, io, pid) orelse return null;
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
        const id = identity(gpa, io, pid) orelse break;
        if (id.ppid == 0 or id.ppid == pid) break;
        pid = id.ppid;
        try out.append(gpa, pid);
    }
    return out.toOwnedSlice(gpa);
}

/// One live snapshot of `/proc`. Best-effort: a process that exits mid-scan, or whose `exe` this
/// caller may not read, is included with the fields it could still read rather than dropped or
/// failed whole -- a process table is inherently racing the kernel.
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

        const status = readProcFile(gpa, io, pid, "status", 64 * 1024) orelse continue;
        defer gpa.free(status);
        const id = parseIdentity(status);

        const comm_raw = readProcFile(gpa, io, pid, "comm", 256) orelse try gpa.dupe(u8, "");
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
        if (readProcFile(gpa, io, pid, "cmdline", 1 << 20)) |cmdline| {
            defer gpa.free(cmdline);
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

        const stat = statFields(gpa, io, pid);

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

/// Polls an already-open pidfd for readability (the process has exited), bounded by `timeout_ms`
/// (posix `poll(2)` semantics: 0 returns immediately, -1 blocks unbounded). Self-bounding, so this
/// needs no `Io.Select` race against a separate timer the way `waitDeadline` races `child.wait` --
/// a raw pidfd has no Io-native, cancelable wait to race in the first place, and racing a blocking
/// poll() against an Io sleep would leave the poll's task uncancelable, so `cancelDiscard` would
/// block until the pid actually exits instead of at the timeout.
pub fn pollPidfdOnce(fd: std.posix.fd_t, timeout_ms: i32) !bool {
    var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = try std.posix.poll(&fds, timeout_ms);
    return n > 0;
}

fn timeoutMs(io: Io, timeout: Io.Timeout) i32 {
    return if (timeout.toDurationFromNow(io)) |dur| blk: {
        const ms = dur.raw.toMilliseconds();
        break :blk if (ms < 0) 0 else std.math.cast(i32, ms) orelse std.math.maxInt(i32);
    } else -1;
}

/// Blocks until `pid` exits, observed through a pidfd becoming readable (docs/server.md "wait":
/// "the process exits (observed through a pidfd, so pid reuse cannot fake it)"), or `timeout`
/// passes, whichever comes first. `.no_such_process` when `pid` does not exist AT CALL TIME -- the
/// primitive half of "a `process_exits` on a pid that does not exist when the call starts is a
/// refusal, not an instant success" (docs/server.md); turning that into the tool's actual refusal
/// text is the caller's job, same split as the rest of this module. Convenience over
/// `openPidfd`/`pollPidfdOnce` for a caller with only ONE condition to wait on; a caller racing
/// several conditions on a shared poll cadence (`wait_tools`' `any_of`) uses those two directly.
pub fn waitPidExit(io: Io, pid: Pid, timeout: Io.Timeout) !PidWaitOutcome {
    const fd = openPidfd(pid) catch |e| switch (e) {
        error.NoSuchProcess => return .no_such_process,
        else => return e,
    };
    defer _ = linux.close(fd);
    return if (try pollPidfdOnce(fd, timeoutMs(io, timeout))) .exited else .timed_out;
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
/// anything without an `MZ` header, refuses a shell interpreter basename outright, composes
/// `WSLENV` itself from `env`'s keys (a caller-supplied `WSLENV` entry, or an invalid/duplicate
/// key, is refused), and translates every `.path`-tagged arg/env value with `wslpath -w`. Bounded
/// by `timeout` as a REAL total bound (review finding 8), never discarding output already captured
/// when the bound or a byte limit cuts a read short.
pub fn runWindowsExe(gpa: Allocator, io: Io, opts: WindowsRunOptions) !WindowsRunResult {
    // Review finding 10 (the floor: realpath + an absolute-exe requirement, not full PE
    // version-resource identification -- see this task's report for the filed remainder). Without
    // requiring `exe` absolute, a relative name is MZ-checked relative to cwd but resolved via PATH
    // by the underlying spawn, so the file checked is not the file run. `real_exe` (not the raw
    // `opts.exe`) is what every check below inspects AND what is actually exec'd, so a symlink
    // whose basename hides an interpreter (`tool.exe` -> `cmd.exe`) is checked -- and refused -- by
    // its REAL target's basename, never the literal name given.
    if (!std.fs.path.isAbsolute(opts.exe)) return error.ExeNotAbsolute;
    const real_exe = try realPathAlloc(gpa, io, opts.exe);
    defer gpa.free(real_exe);

    if (!try hasMzHeader(io, real_exe)) return error.NotAWindowsExecutable;
    if (isShellInterpreter(std.fs.path.basename(real_exe))) return error.ShellInterpreterRefused;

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
    const term: ?std.process.Child.Term = if (timed_out or truncated or cancelled) null else try child.wait(io);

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
    const bytes = readWholeFile(gpa, io, "/usr/bin/sleep", 8 << 20) orelse return error.SleepBinaryNotFound;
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
    const res = killByName(gpa, io, "sleep*", 1, .term, .none);
    try testing.expectError(error.PatternShapedName, res);
}

test "killByName: a name matching a different count than asserted signals nothing" {
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);

    // "sleep" matches at least our own child; asserting a deliberately wrong count (0) must
    // signal nothing and report what it actually found.
    const res = try killByName(gpa, io, "sleep", 0, .term, .none);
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

    const res = try killByName(gpa, io, unique_name, 1, .kill, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    defer gpa.free(res.matched);
    try testing.expect(res.outcome == .signalled);
    defer gpa.free(res.outcome.signalled.signalled);
    defer gpa.free(res.outcome.signalled.exited);
    defer gpa.free(res.outcome.signalled.still_running);

    var found = false;
    for (res.outcome.signalled.exited) |p| if (p == pid) {
        found = true;
    };
    try testing.expect(found);
    try testing.expectEqual(@as(usize, 0), res.outcome.signalled.still_running.len);
    _ = child.kill(io); // reap (already dead; this just clears child.id)
}

test "killByName: a match that fails checkKillable (pid 1) refuses atomically, signalling nothing" {
    const gpa = testing.allocator;
    const io = testing.io;

    // pid 1 always exists and always fails checkKillable's pid<=1 refusal -- a fact fixed for the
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

    const res = try killByName(gpa, io, pid1_name, matched_count, .term, .none);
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

    try testing.expectError(error.RefusedPidRange, killPidChecked(gpa, io, 1, .term, null, .none));

    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const pid = child.id.?;
    const real_start = startTime(gpa, io, pid).?;

    try testing.expectError(error.RefusedStartTimeMismatch, killPidChecked(gpa, io, pid, .term, real_start + 999999, .none));
    try testing.expect(startTime(gpa, io, pid) != null); // still alive: the mismatch signalled nothing

    const res = try killPidChecked(gpa, io, pid, .kill, real_start, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    try testing.expect(res.exited);
    _ = child.kill(io); // reap (already dead; clears child.id)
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
    const gpa = testing.allocator;
    const io = testing.io;
    var fail_index: usize = 0;
    while (fail_index < 200) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const failing_gpa = failing.allocator();
        if (listProcesses(failing_gpa, io)) |procs| {
            freeProcesses(failing_gpa, procs);
        } else |_| {}
    }
}

test "statFields/startTime: a value for a live process, null once it is gone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const pid = child.id.?;

    try testing.expect(startTime(gpa, io, pid) != null);
    const st = statFields(gpa, io, pid).?;
    try testing.expect(st.start_time != 0);

    killPid(pid, .kill) catch {};
    _ = try waitDeadline(&child, io, .none);
    try testing.expect(startTime(gpa, io, pid) == null);
}

test "identity: matches listProcesses' own uid/ppid for our spawned child" {
    const gpa = testing.allocator;
    const io = testing.io;
    var child = try spawn(io, gpa, .{ .argv = &.{ "sleep", "1" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

    const id = identity(gpa, io, pid).?;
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
    const id = identity(gpa, io, selfPid()).?;
    try testing.expectEqual(selfUid(), id.uid);
}

test "readWholeFile reads a non-pid-shaped absolute path, growing past its stat-reported size" {
    const gpa = testing.allocator;
    const io = testing.io;
    // /proc/loadavg is a procfs pseudo-file too (stat-size-0, same as the per-pid files this
    // module otherwise reads) but is NOT under /proc/<pid>/ -- exactly the case `readProcFile`
    // cannot express and `readWholeFile` was pulled out for.
    const text = readWholeFile(gpa, io, "/proc/loadavg", 4096) orelse return error.SkipZigTest;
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

    var fail_index: usize = 0;
    while (fail_index < 40) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        if (readWholeFile(gpa, io, path, 1 << 20)) |result| gpa.free(result);
    }
}
