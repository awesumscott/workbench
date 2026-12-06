// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Linux implementation of `platform.zig`: pidfd child supervision, `/proc` for the process table,
//! `renameat2`, `fsync`, `statfs` and inotify. The contract of each primitive is stated once, in
//! `platform.zig` and docs/server.md "Platforms"; the comments here carry only what is specific to
//! this implementation.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const builtin = @import("builtin");
const P = @import("platform.zig");

const Pid = P.Pid;
const GroupLeader = P.GroupLeader;
const Identity = P.Identity;
const StatFields = P.StatFields;
const ProcessInfo = P.ProcessInfo;
const ProcReadError = P.ProcReadError;
const BoundedRead = P.BoundedRead;
const Signal = P.Signal;
const OpenError = P.OpenError;
const timeoutMs = P.timeoutMs;
const readBounded = P.readBounded;
const max_cmdline_bytes = P.max_cmdline_bytes;

pub const Handle = std.posix.fd_t;
pub const own_group: ?std.posix.pid_t = 0;

/// `PIDFD_SIGNAL_PROCESS_GROUP` (Linux 6.9, `include/uapi/linux/pidfd.h`): deliver to the process
/// group of the process the pidfd pins, not only to that process. `std.os.linux` does not name it
/// (0.16, and still not in 0.17.1).
pub const PIDFD_SIGNAL_PROCESS_GROUP: u32 = 1 << 2;

// ── procfs read fault injection and the raw chunk read ───────────────────────────────────────────

/// Test-only read-fault injection, armed by `setReadFaultForTest`. The one failure this module must
/// get right cannot be produced on demand from outside: it needs the process to die in the window
/// between the `open` and the `read` of an already-open `/proc/<pid>/...` file. The injected errno
/// flows through `readChunkRaw`'s REAL classification switch below, so an armed `.SRCH` exercises
/// exactly the arm a live race would. Read only under `if (builtin.is_test)`, so it compiles out of
/// any non-test build.
var read_fault: if (builtin.is_test) ?ReadFault else void = if (builtin.is_test) null else {};

pub const ReadFault = struct {
    /// Every read of a path CONTAINING this substring fails with `errno`.
    path_needle: []const u8,
    errno: std.posix.E,
};

/// Test-only. Arms (or, with `null`, disarms) the read fault above; a no-op outside a test build.
pub fn setReadFaultForTest(f: ?ReadFault) void {
    if (builtin.is_test) read_fault = f;
}

pub const ChunkError = error{ EndOfStream, Absent, ReadFailed };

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
pub fn readChunkRaw(path: []const u8, file: Io.File, buf: []u8) ChunkError!usize {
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
            .SRCH, .NOENT, .ACCES, .PERM => return error.Absent,
            else => return error.ReadFailed,
        }
    }
}

fn injectedErrno(path: []const u8) ?std.posix.E {
    if (comptime !builtin.is_test) return null;
    const f = read_fault orelse return null;
    if (std.mem.find(u8, path, f.path_needle) == null) return null;
    return f.errno;
}

// ── per-pid procfs reads ─────────────────────────────────────────────────────────────────────

fn procPath(buf: []u8, pid: Pid, comptime leaf: []const u8) ?[]const u8 {
    return std.mem.print(buf, "/proc/{d}/" ++ leaf, .{pid}) catch null;
}

/// `readWholeFileBounded` for one pid's pseudo-file, with the vanished-pid case NAMED
/// (`ProcReadError`) rather than folded into a bare null -- the distinction `listProcesses` states
/// in its own contract and this module's tests assert.
pub fn readProcFileBounded(gpa: Allocator, io: Io, pid: Pid, comptime leaf: []const u8, max_bytes: usize) ProcReadError!BoundedRead {
    var path_buf: [64]u8 = undefined;
    const path = procPath(&path_buf, pid, leaf) orelse return error.ReadFailed;
    return readBounded(gpa, io, path, max_bytes, .procfs);
}

pub fn readProcFile(gpa: Allocator, io: Io, pid: Pid, comptime leaf: []const u8, max_bytes: usize) ProcReadError![]u8 {
    const r = try readProcFileBounded(gpa, io, pid, leaf, max_bytes);
    return r.bytes;
}

/// One pid's ppid + uid, parsed from an already-read `/proc/<pid>/status`. Null unless BOTH lines
/// are present and parse: a default of 0 made an unparseable process read as a root-owned child of
/// pid 0 (the review-1 finding 23 remainder), which every uid and ancestry decision would then
/// have trusted.
pub fn parseIdentity(status: []const u8) ?Identity {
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

/// Reads a single pid's ppid + uid from `/proc/<pid>/status`. Null when the pid does not exist, the
/// file cannot be read, or it lacks a parseable `PPid:`/`Uid:` line -- all three being facts ABOUT
/// THE PID. An allocator failure is none of those, so it is an error rather than a null (Enix
/// 01M2KRTY7): swallowed, it made `openCheckedPidfd` report `RefusedNoSuchProcess` for a process
/// that was right there, which is the same "absence reads as a plausible signal" shape
/// (docs/debugging.md rule 5) the process table had.
pub fn identity(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?Identity {
    const status = readProcFile(gpa, io, pid, "status", 64 * 1024) catch |e| switch (e) {
        error.Absent, error.ReadFailed => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer gpa.free(status);
    return parseIdentity(status);
}

/// Parses the fields `process_list`/`process_kill`/`wait` need out of an already-read
/// `/proc/<pid>/stat`: state (field 3), start_time (field 22, clock ticks since boot), rss (field
/// 24, pages). Splits after the LAST `)` because the `comm` field (2nd, in parens) can itself
/// contain a space or a closing paren, which a naive space-split would misalign every field after.
pub fn parseStatFields(raw: []const u8) ?StatFields {
    const paren = std.mem.findScalarLast(u8, raw, ')') orelse return null;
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
        error.Absent, error.ReadFailed => return null,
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

/// Nothing to seed: the Windows process `exe_run` starts through WSL interop already receives the
/// user's default Windows environment from interop itself, and `env` crosses over it via `WSLENV`.
pub fn seedUserEnvironment(map: *std.process.Environ.Map) error{ OutOfMemory, UserEnvironmentUnavailable }!void {
    _ = map;
}

/// Null: this platform cannot list a Windows job's processes. A WSL host sees a Windows process only
/// through `tasklist.exe`, by image name, which `exe_run` falls back to (docs/server.md "exe_run").
pub fn groupMembers(gpa: Allocator, leader: GroupLeader) error{OutOfMemory}!?[]Pid {
    _ = gpa;
    _ = leader;
    return null;
}

/// The variables that name the user's home directory, in the order they are tried.
pub const home_env_vars = [_][]const u8{"HOME"};

pub fn isHomePath(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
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
pub fn selfAndAncestors(gpa: Allocator, io: Io) error{OutOfMemory}![]Pid {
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

/// The named reading of a failure to open or iterate `/proc` itself; anything else is `Unexpected`.
fn listError(e: anyerror) P.ListProcessesError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        else => error.Unexpected,
    };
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
pub fn listProcesses(gpa: Allocator, io: Io) P.ListProcessesError![]ProcessInfo {
    var out: std.ArrayList(ProcessInfo) = .empty;
    errdefer {
        for (out.items) |p| p.deinit(gpa);
        out.deinit(gpa);
    }

    var dir = Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch |e| return listError(e);
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch |e| return listError(e)) |entry| {
        if (entry.kind != .directory) continue;
        const pid = std.fmt.parseInt(Pid, entry.name, 10) catch continue;

        // `Absent` is the ordinary case (the pid exited between the readdir and this read);
        // `ReadFailed` is not, but a process table that failed whole because one entry was
        // unreadable would be worse than one short. Both skip -- kept as separate arms so the
        // vanished-pid contract is asserted by name in this module's tests, not inferred from a
        // catch-all. `OutOfMemory` does NOT skip: see the third bullet of the contract above.
        const status = readProcFile(gpa, io, pid, "status", 64 * 1024) catch |e| switch (e) {
            error.Absent, error.ReadFailed => continue,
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
            error.Absent, error.ReadFailed => continue,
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
        const exe_path = std.mem.print(&exe_path_buf, "/proc/{d}/exe", .{pid}) catch "";
        const exe: ?[]const u8 = if (Io.Dir.readLinkAbsolute(io, exe_path, &exe_buf)) |n|
            try gpa.dupe(u8, exe_buf[0..n])
        else |_|
            null;
        errdefer if (exe) |e| gpa.free(e);

        var cwd_buf: [4096]u8 = undefined;
        var cwd_path_buf: [64]u8 = undefined;
        const cwd_path = std.mem.print(&cwd_path_buf, "/proc/{d}/cwd", .{pid}) catch "";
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
            error.Absent, error.ReadFailed => null,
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

// ── process handles (pidfd) ──────────────────────────────────────────────────────────────────────

/// Opens a pidfd for `pid` (`pidfd_open(2)`). A caller that polls the SAME fd across several ticks
/// opens once: re-opening on every tick is wrong, not just wasteful -- once `pid` has exited AND been
/// reaped, a fresh `pidfd_open` on it returns `NoSuchProcess` instead of "ready", so a re-open loop
/// can miss a fast exit and misreport it as gone.
pub fn openHandle(pid: Pid, use: P.HandleUse) OpenError!Handle {
    _ = use; // a pidfd needs no rights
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

pub fn closeHandle(h: Handle) void {
    _ = linux.close(h);
}

/// `poll(2)` bounded by `timeout` measured ONCE, as an absolute deadline: an `EINTR` re-polls with
/// the time REMAINING. `std.posix.poll` restarts an interrupted call with its full original timeout,
/// so a process receiving signals more often than the bound (a profiler, a busy SIGCHLD stream)
/// could hold a bounded wait open indefinitely (wave-2 review NIT). Returns the ready count; 0 when
/// the deadline passed first.
pub fn pollDeadline(io: Io, fds: []std.posix.pollfd, timeout: Io.Timeout) P.WaitError!usize {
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

/// One `poll(2)` over every handle (an fd that turns readable when its process exits, or a
/// watcher's fd that has events). At most `P.max_wait_handles`.
pub fn waitHandles(io: Io, handles: []const Handle, ready: []bool, timeout: Io.Timeout) P.WaitError!usize {
    std.debug.assert(handles.len == ready.len);
    if (handles.len > P.max_wait_handles) return error.SystemResources;
    var pfds: [P.max_wait_handles]std.posix.pollfd = undefined;
    for (handles, pfds[0..handles.len]) |h, *p| p.* = .{ .fd = h, .events = std.posix.POLL.IN, .revents = 0 };
    const n = try pollDeadline(io, pfds[0..handles.len], timeout);
    for (pfds[0..handles.len], ready) |p, *r| r.* = p.revents != 0;
    return n;
}

fn signalNumber(s: Signal) std.posix.SIG {
    return switch (s) {
        .term => std.posix.SIG.TERM,
        .int => std.posix.SIG.INT,
        .kill => std.posix.SIG.KILL,
    };
}

/// `pidfd_send_signal`'s errno as the platform-neutral reading: `null` when the signal was delivered.
pub fn signal(h: Handle, s: Signal) ?P.SignalError {
    return signalError(std.posix.errno(linux.pidfd_send_signal(h, signalNumber(s), null, 0)));
}

/// `signal`, delivered to the process group of the process the pidfd pins.
pub fn signalGroup(h: Handle, s: Signal) ?P.SignalError {
    return signalError(std.posix.errno(linux.pidfd_send_signal(h, signalNumber(s), null, PIDFD_SIGNAL_PROCESS_GROUP)));
}

pub fn signalError(e: std.posix.E) ?P.SignalError {
    return switch (e) {
        .SUCCESS => null,
        .SRCH => .gone,
        .PERM, .ACCES => .access_denied,
        .INVAL => .invalid,
        else => .other,
    };
}

// ── a child this process spawned ─────────────────────────────────────────────────────────────────

pub fn childPid(id: std.process.Child.Id) Pid {
    return id;
}

/// The child `spawnGroupLeader` started with `.pgid = own_group` already leads its group.
pub fn formGroup(id: std.process.Child.Id) Pid {
    return id;
}

pub fn openChildHandle(id: std.process.Child.Id) OpenError!Handle {
    return openHandle(id, .signal);
}

pub fn closeChildHandle(h: Handle) void {
    closeHandle(h);
}

pub fn killGroup(leader: GroupLeader) void {
    _ = linux.kill(-leader.pid(), .KILL);
}

pub fn wakeBatchCancel() void {}

pub fn terminateGroup(leader: GroupLeader) void {
    _ = linux.kill(-leader.pid(), .TERM);
    _ = linux.kill(-leader.pid(), .CONT);
}

/// Whether any process is left in group `pgid` (signal 0 checks without delivering).
pub fn groupAlive(leader: GroupLeader) bool {
    return std.posix.errno(linux.kill(-leader.pid(), @fromBackingInt(0))) != .SRCH;
}

pub fn killGroupOfChild(leader: GroupLeader) void {
    const fd = openHandle(leader.pid(), .signal) catch {
        killGroup(leader);
        return;
    };
    defer closeHandle(fd);
    // A kernel without the group flag: the leader is unreaped, so its pid still names the group.
    if (signalGroup(fd, .kill) != null) killGroup(leader);
}

pub fn ownGroupIs(pgid: Pid) bool {
    return pgid > 1 and linux.getpgid(0) == @as(usize, @intCast(pgid));
}

// ── this process ─────────────────────────────────────────────────────────────────────────────────

/// `/proc/self/exe` itself, not its target: reading or copying it yields the RUNNING image even
/// after the file it was started from has been replaced on disk.
pub fn selfExePath(gpa: Allocator, io: Io) P.SelfExePathError![]u8 {
    _ = io;
    return gpa.dupe(u8, "/proc/self/exe");
}

/// `/proc/self/exe` is the running image's inode whatever its names are now: nothing to pin.
pub fn pinSelfImage() void {}

/// A fresh read-only handle on the file this process is running from. The caller closes it.
pub fn openSelfImage(io: Io) P.OpenSelfImageError!Io.File {
    return Io.Dir.openFileAbsolute(io, "/proc/self/exe", .{}) catch |e| switch (e) {
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.Canceled => error.Canceled,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        else => error.Unexpected,
    };
}

/// The environment, STREAMED from `/proc/self/environ` -- never `readFileAlloc` (procfs reports
/// st_size 0, and a stat-sized read returns an empty slice with no error: measured, every git child
/// then inherited nothing but git's own fallback PATH). The bound is above the kernel's exec-time
/// ceiling for argv + envp (3/4 of an 8 MiB stack).
pub fn environBlock(gpa: Allocator, io: Io) error{OutOfMemory}!?BoundedRead {
    return P.readWholeFileBounded(gpa, io, "/proc/self/environ", 8 << 20);
}

// ── sockets ──────────────────────────────────────────────────────────────────────────────────────

pub fn socketReadTimeout(io: Io, socket: *const Io.net.Socket, buf: []u8, timeout: Io.Timeout) error{Canceled}!P.SocketRead {
    const handle = socket.handle;
    var pfd = [1]std.posix.pollfd{.{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = pollDeadline(io, &pfd, timeout) catch |e| return .{ .failed = e };
    if (ready == 0) return .timed_out;
    const n = std.posix.read(handle, buf) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        error.ConnectionResetByPeer => return .closed,
        error.SystemResources => return .{ .failed = error.SystemResources },
        error.InputOutput => return .{ .failed = error.InputOutput },
        error.SocketUnconnected => return .{ .failed = error.SocketUnconnected },
        error.WouldBlock => return .{ .failed = error.WouldBlock },
        else => return .{ .failed = error.Unexpected },
    };
    if (n == 0) return .closed;
    return .{ .data = n };
}

// ── files ────────────────────────────────────────────────────────────────────────────────────────

/// Test-only: the next `positional_fault_count` positional reads fail with this errno (0: none armed).
var positional_fault_errno: if (builtin.is_test) std.atomic.Value(u16) else void = if (builtin.is_test) .init(0) else {};
var positional_fault_count: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

/// Test-only. Arms `count` failures of `readPositional` with `errno`; a no-op outside a test build.
pub fn setPositionalFaultForTest(errno: std.posix.E, count: u32) void {
    if (comptime !builtin.is_test) return;
    positional_fault_errno.store(@backingInt(errno), .release);
    positional_fault_count.store(count, .release);
}

pub fn readPositional(io: Io, file: Io.File, buf: []u8, offset: u64) P.ReadAtError!usize {
    _ = io;
    const off = std.math.cast(i64, offset) orelse return error.ReadFailed;
    while (true) {
        var rc: usize = 0;
        var err: std.posix.E = undefined;
        const injected = if (comptime builtin.is_test) positional_fault_count.load(.acquire) > 0 else false;
        if (injected) {
            _ = positional_fault_count.fetchSub(1, .acq_rel);
            err = @fromBackingInt(@intCast(positional_fault_errno.load(.acquire)));
        } else {
            rc = linux.pread(file.handle, buf.ptr, buf.len, off);
            err = std.posix.errno(rc);
        }
        switch (err) {
            .SUCCESS => return rc,
            .INTR => continue,
            .NODATA => return error.Unavailable,
            else => return error.ReadFailed,
        }
    }
}

pub fn syncDir(io: Io, dir_path: []const u8) void {
    var d = Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return;
    defer d.close(io);
    // A directory fsync makes a completed rename durable; failing it cannot un-rename anything, so it
    // never turns a completed install into a reported failure.
    _ = std.posix.errno(linux.fsync(d.handle));
}

/// `renameat2(RENAME_EXCHANGE)`: atomically swaps two paths. `ExchangeUnsupported` when the
/// filesystem lacks it; nothing was changed.
pub fn renameExchange(gpa: Allocator, a: []const u8, b: []const u8) P.ExchangeError!void {
    const az = try gpa.dupeSentinel(u8, a, 0);
    defer gpa.free(az);
    const bz = try gpa.dupeSentinel(u8, b, 0);
    defer gpa.free(bz);
    const rc = linux.renameat2(linux.AT.FDCWD, az.ptr, linux.AT.FDCWD, bz.ptr, .{ .EXCHANGE = true });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .INVAL, .NOSYS, .OPNOTSUPP => error.ExchangeUnsupported,
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOTDIR => error.NotDir,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.SymLinkLoop,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// `renameat2(RENAME_EXCHANGE)` is atomic: there is no interrupted exchange to finish.
pub fn recoverExchange(gpa: Allocator, a: []const u8, b: []const u8) P.ExchangeError!void {
    _ = gpa;
    _ = a;
    _ = b;
}

/// `renameat2(2)` by argv-free syscall, translating the errnos the scratch mv paths care about.
/// `noreplace` sets `RENAME_NOREPLACE`, closing the exists-check-then-rename TOCTOU (review finding
/// 20): the kernel refuses the whole operation atomically if `to_abs` exists, rather than trusting a
/// separate probe to still be true by the time the rename runs.
pub fn rename(from_abs: []const u8, to_abs: []const u8, noreplace: bool) P.RenameError!void {
    var from_buf = try std.posix.toPosixPath(from_abs);
    var to_buf = try std.posix.toPosixPath(to_abs);
    const rc = linux.renameat2(std.posix.AT.FDCWD, &from_buf, std.posix.AT.FDCWD, &to_buf, .{ .NOREPLACE = noreplace });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .EXIST => error.PathAlreadyExists,
        .XDEV => error.RenameAcrossMountPoints,
        .NOENT => error.SourceNotFound,
        .NOTEMPTY => error.DirNotEmpty,
        .ISDIR => error.IsDir,
        .NOTDIR => error.NotDir,
        // Named rather than `Unexpected`, so a refusal detail that reports a failed rename (a
        // put-back's, 01M2K32NH) says why.
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .ROFS => error.ReadOnlyFileSystem,
        .IO => error.InputOutput,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.SymLinkLoop,
        .BUSY => error.FileBusy,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// `linkat(2)`: `new_abs` becomes a second name for `existing_abs`'s file (a symlink is linked itself,
/// not followed).
pub fn hardLink(existing_abs: []const u8, new_abs: []const u8) P.HardLinkError!void {
    var old_buf = std.posix.toPosixPath(existing_abs) catch return error.NameTooLong;
    var new_buf = std.posix.toPosixPath(new_abs) catch return error.NameTooLong;
    const rc = linux.linkat(linux.AT.FDCWD, &old_buf, linux.AT.FDCWD, &new_buf, 0);
    return switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .EXIST => error.PathAlreadyExists,
        .NOENT => error.SourceNotFound,
        .XDEV => error.LinkAcrossMountPoints,
        .NAMETOOLONG => error.NameTooLong,
        .ACCES => error.AccessDenied,
        // EPERM is also how a filesystem without hard links answers.
        .PERM, .MLINK, .OPNOTSUPP => error.HardLinksUnsupported,
        .ROFS => error.ReadOnlyFileSystem,
        .NOTDIR => error.NotDir,
        .LOOP => error.SymLinkLoop,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

const StatFs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

/// `statfs(2)`. The refusals a path can earn are named, so a missing mount is `FileNotFound` and not a
/// stack dump from `std.posix.unexpectedErrno`.
pub fn fsStats(gpa: Allocator, path: []const u8) P.FsStatsError!P.FsStats {
    const cpath = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(cpath);
    var out: StatFs = undefined;
    const rc = linux.syscall2(.statfs, @intFromPtr(cpath.ptr), @intFromPtr(&out));
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return error.FileNotFound,
        .ACCES, .PERM => return error.AccessDenied,
        .NOTDIR => return error.NotDir,
        .NAMETOOLONG => return error.NameTooLong,
        .LOOP => return error.SymLinkLoop,
        .NOMEM => return error.OutOfMemory,
        else => |e| return std.posix.unexpectedErrno(e),
    }
    const bsize: u64 = @intCast(out.f_bsize);
    return .{ .total = out.f_blocks * bsize, .free = out.f_bfree * bsize, .available = out.f_bavail * bsize };
}

pub fn fileId(st: Io.File.Stat) u64 {
    return @intCast(st.inode);
}

// ── host status (procfs text) ────────────────────────────────────────────────────────────────────

pub fn parseFirstFloats(text: []const u8, comptime n: usize) ?[n]f64 {
    var out: [n]f64 = undefined;
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const tok = it.next() orelse return null;
        out[i] = std.fmt.parseFloat(f64, tok) catch return null;
    }
    return out;
}

pub fn loadAverage(gpa: Allocator, io: Io) P.HostReadError!?P.Load {
    // `try`, not a null-swallow: an allocator failure is not "the host's loadavg is unreadable"
    // (Enix 01M2KRTY7). Same below for uptime and meminfo.
    const text = (try P.readWholeFile(gpa, io, "/proc/loadavg", 4096)) orelse return error.ReadFailed;
    defer gpa.free(text);
    const f = parseFirstFloats(text, 3) orelse return error.ParseFailed;
    return .{ .one = f[0], .five = f[1], .fifteen = f[2] };
}

pub fn uptimeSeconds(gpa: Allocator, io: Io) P.HostReadError!f64 {
    const text = (try P.readWholeFile(gpa, io, "/proc/uptime", 4096)) orelse return error.ReadFailed;
    defer gpa.free(text);
    const f = parseFirstFloats(text, 1) orelse return error.ParseFailed;
    return f[0];
}

pub fn meminfoFieldKb(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = line[key.len..];
        rest = std.mem.trimStart(u8, rest, " \t:");
        var it = std.mem.tokenizeAny(u8, rest, " \t");
        const tok = it.next() orelse return null;
        return std.fmt.parseInt(u64, tok, 10) catch null;
    }
    return null;
}

/// Memory and swap in BYTES.
pub fn memInfo(gpa: Allocator, io: Io) P.HostReadError!P.Meminfo {
    const text = (try P.readWholeFile(gpa, io, "/proc/meminfo", 64 * 1024)) orelse return error.ReadFailed;
    defer gpa.free(text);
    const swap_total = (meminfoFieldKb(text, "SwapTotal:") orelse 0) * 1024;
    const swap_free = (meminfoFieldKb(text, "SwapFree:") orelse 0) * 1024;
    return .{
        .mem_total = (meminfoFieldKb(text, "MemTotal:") orelse return error.ParseFailed) * 1024,
        .mem_available = (meminfoFieldKb(text, "MemAvailable:") orelse 0) * 1024,
        .swap_total = swap_total,
        .swap_used = swap_total -| swap_free,
    };
}

// ── Windows-exe interop (WSL) ────────────────────────────────────────────────────────────────────

/// Runs `wslpath -w <linux_abs_path>` by argv (never a shell) and returns its trimmed stdout: the
/// Windows form of a Linux absolute path. `wslpath` is the authority because the automount root
/// (`/mnt/c`, or a different drive letter/UNC layout) is host configuration this module has no
/// business guessing at.
pub fn translateWindowsPath(gpa: Allocator, io: Io, linux_abs_path: []const u8) P.TranslateError![]u8 {
    // A `wslpath` that cannot be started or read is a failed translation, whatever std names the cause.
    const run = std.process.run(gpa, io, .{ .argv = &.{ "wslpath", "-w", linux_abs_path } }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return error.PathTranslationFailed,
    };
    defer gpa.free(run.stderr);
    errdefer gpa.free(run.stdout);
    const ok = switch (run.term) {
        .exited => |c| c == 0,
        else => false,
    };
    // Review finding 4 (BUG): this used to free `run.stdout` explicitly here AND rely on the
    // `errdefer` above -- a double free on every wslpath failure. The `errdefer` alone already frees
    // it on this error return.
    if (!ok) return error.PathTranslationFailed;
    const trimmed = std.mem.trim(u8, run.stdout, " \t\r\n");
    if (trimmed.len == run.stdout.len) return run.stdout;
    const owned = try gpa.dupe(u8, trimmed);
    gpa.free(run.stdout);
    return owned;
}

/// The `WSLENV` value that crosses `keys` from this Linux process into a spawned Windows process.
pub fn crossingEnv(gpa: Allocator, keys: []const []const u8) error{OutOfMemory}!?[]u8 {
    return try P.composeWslenv(gpa, keys);
}

// ── file watching (inotify) ──────────────────────────────────────────────────────────────────────

const native_endian = builtin.target.cpu.arch.endian();

/// The ONE inotify instance a `wait` call uses for all of its file conditions (A26).
pub const Watcher = struct {
    fd: std.posix.fd_t = -1,
    init_failed: bool = false,

    pub fn deinit(self: *Watcher) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
    }

    /// The fd to poll for events, or null while no watch has been added.
    pub fn handle(self: *const Watcher) ?Handle {
        return if (self.fd >= 0) self.fd else null;
    }

    /// Adds a watch on `path`'s PARENT DIRECTORY (never the file itself: watching the parent is what
    /// lets `file_line` wake on a file that does not exist yet, and a directory watch delivers
    /// CREATE/MODIFY/CLOSE_WRITE for the entries inside it). `IN.MASK_ADD` merges `mask` into an
    /// existing watch on the same directory (two conditions in one directory share one watch
    /// descriptor) rather than replacing the first condition's mask. Returns -1 -- "this condition
    /// falls back to fixed-interval polling" -- for a `/mnt/` path (DrvFs, never even attempted) or
    /// when the instance or the watch cannot be created. The instance is created lazily, on the
    /// first watch, so a wait with no file condition opens none.
    pub fn add(self: *Watcher, gpa: Allocator, path: []const u8, kind: P.WatchKind) i32 {
        if (std.mem.startsWith(u8, path, "/mnt/")) return -1;
        const dir = Io.Dir.path.dirname(path) orelse return -1;
        const mask: u32 = switch (kind) {
            .appears => linux.IN.CREATE | linux.IN.MOVED_TO,
            .content => linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.MODIFY | linux.IN.CLOSE_WRITE,
        };
        if (self.fd < 0) {
            if (self.init_failed) return -1;
            const rc_init = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
            if (std.posix.errno(rc_init) != .SUCCESS) {
                self.init_failed = true;
                return -1;
            }
            self.fd = @intCast(rc_init);
        }
        const dir_z = gpa.dupeSentinel(u8, dir, 0) catch return -1;
        defer gpa.free(dir_z);
        const rc_watch = linux.inotify_add_watch(self.fd, dir_z.ptr, mask | linux.IN.MASK_ADD);
        if (std.posix.errno(rc_watch) != .SUCCESS) return -1;
        return @intCast(rc_watch);
    }

    /// Reads every pending event (non-blocking) so the fd's readiness clears -- `poll()` is
    /// level-triggered -- recording each event's watch descriptor in `fired`. The event names are
    /// not inspected: the caller re-verifies real filesystem state, so an event for an unrelated
    /// entry in a watched directory costs one extra recheck, never a missed or false match.
    pub fn drain(self: *Watcher, fired: *std.ArrayList(i32), gpa: Allocator) Allocator.Error!void {
        if (self.fd < 0) return;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = std.posix.read(self.fd, &buf) catch return;
            if (n == 0) return;
            var off: usize = 0;
            while (off + @sizeOf(linux.inotify_event) <= n) {
                // Fields read by offset, not through a cast pointer: no alignment is assumed of
                // where one variable-length event ends and the next begins.
                const wd = std.mem.readInt(i32, buf[off..][0..4], native_endian);
                const name_len = std.mem.readInt(u32, buf[off + 12 ..][0..4], native_endian);
                try fired.append(gpa, wd);
                off += @sizeOf(linux.inotify_event) + name_len;
            }
        }
    }
};
