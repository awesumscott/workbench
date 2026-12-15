// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The one platform layer (docs/server.md "Platforms"). Every operating-system primitive workbench
//! needs beyond `std.Io` -- supervising a child, signalling a process or its group, reading the
//! process table, an atomic rename, a directory sync, free disk space, a file watch -- is stated
//! here ONCE, with a Linux implementation (`platform_linux.zig`) and a Windows one
//! (`platform_windows.zig`) selected at compile time. `proc`, `install`, `scratch`, `host_tools`,
//! `wait_tools`, `git_tools` and the `runs` shim call this interface and never `std.os.linux`,
//! `std.posix` or a raw syscall themselves, so a new platform is one new file here and no edit
//! anywhere else.
//!
//! File leases need no entry: `Io.File.lock`/`tryLock`/`unlock` are `flock(2)` on Linux and
//! `LockFileEx` on Windows inside `std`, and every lease in this tree already goes through them.
//!
//! The shared vocabulary (pids, the process-table row, `SignalError`, `Signal`, every error set) lives
//! in this file; an implementation supplies only the primitives, and each primitive is declared below
//! with its FULL type, so an implementation whose signature or error set differs from the other's does
//! not compile. A primitive a platform genuinely lacks
//! (Windows has no `RENAME_EXCHANGE`, no process groups of its own, no load average) is a NAMED
//! refusal or an optional result in this interface, never a silent no-op: the per-platform contract
//! is in docs/server.md.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

pub const impl = switch (builtin.target.os.tag) {
    .linux => @import("platform_linux.zig"),
    .windows => @import("platform_windows.zig"),
    else => @compileError("workbench supports linux and windows only (docs/server.md \"Platforms\")"),
};

// ── shared vocabulary ─────────────────────────────────────────────────────────────────────────

/// A process id. `i32` on both platforms: a Windows process id is a `DWORD` but the system never
/// issues one above `i32`'s range, and the on-disk run record (`process.json`) stores it as a plain
/// integer either way.
pub const Pid = i32;
pub const Uid = u32;

/// A pollable, closeable reference to a process (a pidfd on Linux, a process `HANDLE` on Windows).
pub const Handle = impl.Handle;

/// Why a signal was not delivered, the same on both platforms. Each implementation maps its own codes
/// (Linux errno, Windows `GetLastError`) onto these, so a report names one condition by one word.
pub const SignalError = enum {
    /// The process had already exited (ESRCH).
    gone,
    /// The caller may not signal it (EPERM, or Windows `ERROR_ACCESS_DENIED`).
    access_denied,
    /// The handle or the signal was invalid (EINVAL).
    invalid,
    /// Anything else the platform reported.
    other,
};

pub const Signal = enum { term, int, kill };

pub const OpenError = error{ NoSuchProcess, InvalidPid, AccessDenied, SystemFdQuotaExceeded, SystemResources, Unexpected };

/// What `waitHandles` can refuse: more than `max_wait_handles`, or the wait itself failing.
pub const WaitError = error{ SystemResources, Unexpected };

/// `selfExePath`: the path is always known (Linux names `/proc/self/exe`, Windows asks the loader).
pub const SelfExePathError = error{ OutOfMemory, Unexpected };

/// `openSelfImage`: `FileNotFound` is Windows' "the image was never pinned" (`pinSelfImage`).
pub const OpenSelfImageError = error{ FileNotFound, AccessDenied, SystemResources, Canceled, Unexpected };

/// `listProcesses`: only a failure to read the table at all. A pid that exits mid-walk is skipped, never an error.
pub const ListProcessesError = error{ OutOfMemory, AccessDenied, SystemResources, Canceled, Unexpected };

/// `fsStats`. The path-shaped refusals every filesystem call has; `InvalidUtf8` is a path Windows
/// cannot encode (Linux paths are bytes and never raise it).
pub const FsStatsError = error{ FileNotFound, AccessDenied, NotDir, NameTooLong, SymLinkLoop, InvalidUtf8, OutOfMemory, Unexpected };

/// What `loadAverage`, `uptimeSeconds` and `memInfo` can do other than succeed.
pub const HostReadError = error{ OutOfMemory, ReadFailed, ParseFailed };

/// `translateWindowsPath`. `PathTranslationFailed` is `wslpath` refusing (or not running); Windows never raises it.
pub const TranslateError = error{ OutOfMemory, Canceled, PathTranslationFailed };

/// What `readPositional` can do other than succeed.
pub const ReadAtError = error{
    /// The filesystem has nothing to give for this range right now and may have it a moment later: DrvFs
    /// (`/mnt/c`) answers ENODATA to a read that races a Windows-side append. A caller that polls retries.
    Unavailable,
    /// Any other failure of the read itself.
    ReadFailed,
    /// An `Io` cancellation (Windows; the Linux read is a bare `pread(2)` and never raises it).
    Canceled,
};

/// What `socketReadTimeout` reports as a `failed` result: the wait or the read broke for a reason that
/// is neither the peer closing nor an `Io` cancellation.
pub const SocketReadError = error{ SystemResources, InputOutput, SocketUnconnected, WouldBlock, Unexpected };

/// What an open process handle will be used for, which decides the rights Windows is asked for (Linux's
/// pidfd needs none, so it ignores this). `.signal` includes `.wait`: a handle that may be signalled is
/// also polled for the exit that follows.
pub const HandleUse = enum {
    /// Wait for the exit and read the identity (SYNCHRONIZE and PROCESS_QUERY_LIMITED_INFORMATION): granted for
    /// a process this user may not terminate, such as an elevated one.
    wait,
    /// `.wait`, and deliver a signal (PROCESS_TERMINATE).
    signal,
};

pub const Identity = struct { ppid: Pid, uid: Uid };

pub const StatFields = struct {
    state: u8,
    start_time: u64,
    /// Null where the platform will not say (Windows: a process that refuses `PROCESS_VM_READ`, which still
    /// has a state and a start time). Linux always has it.
    rss_kb: ?u64,
};

/// The most handles one `waitHandles` call is given.
pub const max_wait_handles = 256;

/// `spawn`'s `.pgid` value that starts the child as the leader of a NEW process group, or null where
/// the platform has no such spawn option. Null does not mean "no group": Windows forms the group (a Job
/// Object) after the spawn. Only `spawnGroupLeader` and the detached `runs` start use it directly.
pub const own_group: ?std.posix.pid_t = impl.own_group;

/// The leader of a process group workbench itself formed: the pid of a child that `spawnGroupLeader`
/// started as the head of its own group (Linux: a new process group; Windows: a Job Object formed in
/// the same call). It is not a bare `Pid` so a group primitive cannot be handed a pid that leads no
/// group of ours: on Linux `kill(-0)` is the caller's own group and `kill(-1)` is everything the
/// caller may signal, and on Windows a pid with no job is a stranger. The sanctioned ways to hold one are
/// `spawnGroupLeader` and `GroupLeader.fromPid` (which refuses pid <= 1). The enum is non-exhaustive, so a
/// value can still be forged with `@enumFromInt`: that is for this layer and for tests that need a fixture
/// pid, never for a caller.
pub const GroupLeader = enum(Pid) {
    _,

    /// The leader's pid, for a record that names it (`process.json`) or a report.
    pub fn pid(self: GroupLeader) Pid {
        return @backingInt(self);
    }

    /// A leader named only by a pid read back from somewhere (a test, a record). Null for pid <= 1:
    /// those name no group a caller may end.
    pub fn fromPid(p: Pid) ?GroupLeader {
        if (p <= 1) return null;
        return @fromBackingInt(@intCast(p));
    }
};

// ── spawning without leaking /dev/null ────────────────────────────────────────────────────────

/// The one process-wide `/dev/null` (POSIX), opened `O_RDWR|O_CLOEXEC` on first use and never closed: it
/// lives exactly as long as the process, which is why nothing owns or closes it. -1 until opened.
///
/// Why this exists: Zig 0.17.1's `Io.Threaded` serves `.ignore` by opening `/dev/null` WITHOUT `O_CLOEXEC`,
/// caching the fd in the `Io` for its whole life, and `dup2`ing it onto 0-2 in the child. The cached fd is
/// never closed in the parent, so after the first `.ignore` spawn every later child of that process
/// inherits one stray `/dev/null` fd (docs/upstream/zig-0.17.1-devnull-leak.md). Passing this CLOEXEC fd as
/// `.file` instead leaks nothing: the child's `dup2` onto 0-2 clears the flag on the copy only.
var dev_null_fd: std.atomic.Value(i32) = .init(-1);

/// This process's `/dev/null` as a `.file` stdio, or null where `.ignore` is already right (Windows opens
/// the NUL device inside std; see the upstream note) or when `/dev/null` cannot be opened (the caller then
/// keeps `.ignore` and std reports its own failure). Thread-safe: racing first callers each open one, one
/// wins the `cmpxchg`, and the losers close theirs.
fn devNullStdio(io: Io) ?std.process.SpawnOptions.StdIo {
    if (builtin.target.os.tag == .windows) return null;
    var fd = dev_null_fd.load(.acquire);
    if (fd == -1) {
        // `openFile` sets O_CLOEXEC on every POSIX target; that is the whole point of using it.
        const f = Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write }) catch return null;
        if (dev_null_fd.cmpxchgStrong(-1, f.handle, .acq_rel, .acquire)) |winner| {
            f.close(io);
            fd = winner;
        } else fd = f.handle;
    }
    return .{ .file = .{ .handle = fd, .flags = .{ .nonblocking = false } } };
}

/// `std.process.spawn` with every `.ignore` stream replaced by this process's CLOEXEC `/dev/null`, so
/// the child sees exactly fds 0-2 plus what the caller deliberately passes. Every spawn in this tree
/// goes through here, `spawnGroupLeader` or `run`: `doclint spawn-reach` (part of `zig build check`)
/// refuses a `std.process.spawn` or `std.process.run` anywhere else in `src/`, because one `.ignore` in
/// the process opens std's non-CLOEXEC `/dev/null`, which no later `platform.spawn` can take back.
pub fn spawn(io: Io, opts: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    var o = opts;
    inline for (.{ "stdin", "stdout", "stderr" }) |name| {
        if (@field(o, name) == .ignore) {
            if (devNullStdio(io)) |f| @field(o, name) = f;
        }
    }
    return std.process.spawn(io, o);
}

/// `std.process.run` (same options, result and errors) with its stdin `.ignore` served by this
/// process's CLOEXEC `/dev/null` instead of std's cached non-CLOEXEC one. The body is std's, line for
/// line, except for the `spawn`; keep it in step with `lib/std/process.zig` `run` when the pin moves.
pub fn run(gpa: Allocator, io: Io, options: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    var child = try spawn(io, .{
        .exe = options.exe,
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .expand_arg0 = options.expand_arg0,
        .progress_node = options.progress_node,
        .create_no_window = options.create_no_window,

        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    while (multi_reader.fill(options.reserve_amount, options.timeout)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit)
                return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit)
                return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    try multi_reader.checkAnyError();

    const term = try child.wait(io);

    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);

    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);

    return .{
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .term = term,
    };
}

/// A child started as the leader of its own group, and the group's name.
pub const GroupSpawn = struct {
    child: std.process.Child,
    leader: GroupLeader,
};

/// Spawns `opts.argv` as the leader of a NEW process group and forms the group's kill handle in the same
/// call: `.pgid = own_group` on Linux, a Job Object assigned right after the spawn on Windows, so a
/// descendant the child starts from then on is in the group. `opts.pgid` is overwritten. This is the one
/// way a group comes into being; every group primitive takes the `GroupLeader` it returns.
pub fn spawnGroupLeader(io: Io, opts: std.process.SpawnOptions) std.process.SpawnError!GroupSpawn {
    var o = opts;
    o.pgid = own_group;
    const child = try spawn(io, o);
    return .{ .child = child, .leader = @fromBackingInt(@intCast(impl.formGroup(child.id.?))) };
}

pub const Load = struct { one: f64, five: f64, fifteen: f64 };

pub const Meminfo = struct {
    mem_total: u64,
    mem_available: u64,
    swap_total: u64,
    /// Swap in use, never negative: Windows derives swap from the page file minus physical memory, so
    /// the two counters it is made from can cross, and a bare `total - free` would underflow.
    swap_used: u64,
};

/// Filesystem totals in BYTES for the mount holding a path.
pub const FsStats = struct { total: u64, free: u64, available: u64 };

pub const RenameError = error{ PathAlreadyExists, RenameAcrossMountPoints, SourceNotFound, DirNotEmpty, IsDir, NotDir, AccessDenied, PermissionDenied, ReadOnlyFileSystem, InputOutput, NameTooLong, SymLinkLoop, NoSpaceLeft, FileBusy, Unexpected };

/// What `hardLink` can refuse. `HardLinksUnsupported` names a filesystem that has none (a `\\wsl.localhost`
/// share, FAT, some network mounts); nothing was linked.
pub const HardLinkError = error{ PathAlreadyExists, SourceNotFound, LinkAcrossMountPoints, HardLinksUnsupported, AccessDenied, PermissionDenied, ReadOnlyFileSystem, NameTooLong, NotDir, SymLinkLoop, NoSpaceLeft, Unexpected };

pub const ExchangeError = error{ ExchangeUnsupported, FileNotFound, AccessDenied, NotDir, NameTooLong, SymLinkLoop, ExchangeNotRecovered, Unexpected, OutOfMemory };

/// What a read of a process-table pseudo-file can do other than succeed (`readProcFileBounded`).
pub const ProcReadError = error{
    /// The file is not there, or is not ours to read -- for a `/proc/<pid>/...` file, the process is gone or
    /// belongs to another user. NORMAL there: walking the process table races the kernel, so a pid enumerated
    /// by one read can exit before the next. Skip the pid.
    Absent,
    /// An I/O error, fd exhaustion, a path that would not format -- a failure of the READ itself.
    ReadFailed,
    /// The ALLOCATOR failed. Never skipped: it propagates (a swallowed OOM made `listProcesses`
    /// return a SHORTER table that reads exactly like a quieter machine).
    OutOfMemory,
};

pub const BoundedRead = struct {
    /// At most `max_bytes` bytes (caller-owned).
    bytes: []u8,
    /// The file held more than `max_bytes`: `bytes` is a prefix, never the whole content.
    truncated: bool,
};

pub const max_cmdline_bytes: usize = 1 << 20;

pub const ProcessInfo = struct {
    pid: Pid,
    ppid: Pid,
    uid: Uid,
    comm: []const u8,
    /// The resolved real path of the executable, or null when it could not be read (the process
    /// exited between listing and reading, or belongs to another user).
    exe: ?[]const u8,
    /// Empty where the command line cannot be read: Linux, a process of another user; Windows, a
    /// process this one may not open for memory reads, and a 32-bit (WOW64) process (docs/server.md
    /// "Platforms").
    argv: []const []const u8,
    /// The command line held more than `max_cmdline_bytes`: `argv` is the prefix that fit.
    argv_truncated: bool = false,
    cwd: ?[]const u8,
    /// A value that cannot repeat for one pid on one boot -- the guard a caller compares to refuse a
    /// pid-reuse race (docs/server.md `process_kill`'s `start_time`, `wait`'s `process_exits`).
    /// Linux: `/proc/<pid>/stat` field 22 (clock ticks since boot). Windows: the process creation
    /// time (100 ns ticks since 1601). Compared only for equality with the same call's earlier
    /// result, never across platforms. Null when it could not be read.
    start_time: ?u64,
    /// Resident set size in kilobytes. Null on the same failure as `start_time`.
    rss_kb: ?u64,
    /// The single-character process state (Linux `R`, `S`, `D`, `Z`, `T`; Windows reports `R` for a
    /// live process and nothing finer). Null on the same failure as `start_time`.
    state: ?u8,

    /// Frees what `listProcesses` allocated for this row (not the row itself).
    pub fn deinit(self: ProcessInfo, gpa: Allocator) void {
        gpa.free(self.comm);
        if (self.exe) |e| gpa.free(e);
        for (self.argv) |a| gpa.free(a);
        gpa.free(self.argv);
        if (self.cwd) |c| gpa.free(c);
    }

    /// The executable's resolved basename, falling back to `argv[0]`'s basename, then `comm` -- the
    /// same name `killByName` matches on and `process_list` reports (docs/server.md "Process and
    /// host reads": "A name is the executable's basename, matched exactly ... never `comm`").
    ///
    /// **A WSL interop (Windows) process seen from Linux has its real name in `argv[1]`**: its
    /// `/proc/<pid>/exe` is `/init`, the binfmt_misc interpreter registered for an `MZ` header, and
    /// `cmdline` is `["/init", "/mnt/c/Windows/System32/PING.EXE", ...]`. Detected by `exe` being exactly
    /// `/init` with an `argv[1]` present (or an `init` whose `argv[1]` is a `.exe`, case-insensitively): a
    /// sysvinit `/sbin/init splash` is named "init", not "splash". `stripDeleted` handles the unrelated case of
    /// a binary replaced on disk while running, where Linux appends `" (deleted)"` to the link
    /// target.
    pub fn name(self: ProcessInfo) []const u8 {
        if (self.exe) |e| {
            const real = stripDeleted(e);
            if (self.argv.len >= 2 and isWslInterop(real, self.argv[1])) return baseName(stripDeleted(self.argv[1]));
            return baseName(real);
        }
        if (self.argv.len != 0) return baseName(stripDeleted(self.argv[0]));
        return self.comm;
    }
};

/// Whether a process whose resolved executable is `exe` and whose `argv[1]` is `arg1` is a Windows program
/// run through WSL interop: the binfmt_misc interpreter is exactly `/init`, and its `argv[1]` is the program.
/// An `init` elsewhere (a sysvinit `/sbin/init splash`) is not one unless `argv[1]` is itself a `.exe`.
fn isWslInterop(exe: []const u8, arg1: []const u8) bool {
    if (std.mem.eql(u8, exe, "/init")) return true;
    return std.mem.eql(u8, baseName(exe), "init") and std.ascii.endsWithIgnoreCase(stripDeleted(arg1), ".exe");
}

/// The last path component, split on `/` always and on `\` too on Windows: a process path read on
/// one platform is named in that platform's own separator.
fn baseName(p: []const u8) []const u8 {
    return if (builtin.target.os.tag == .windows) Io.Dir.path.basenameWindows(p) else Io.Dir.path.basename(p);
}

fn stripDeleted(s: []const u8) []const u8 {
    const suffix = " (deleted)";
    if (std.mem.endsWith(u8, s, suffix)) return s[0 .. s.len - suffix.len];
    return s;
}

/// Frees a `listProcesses` result.
pub fn freeProcesses(gpa: Allocator, procs: []ProcessInfo) void {
    for (procs) |p| p.deinit(gpa);
    gpa.free(procs);
}

/// Swap as Windows reports it: the commit limit minus physical memory (`ullTotalPageFile` includes
/// RAM). Both subtractions saturate -- the two counters come from different instants and can cross, and a
/// plain `total - free` was a ReleaseSafe panic in `system_status`.
pub fn swapFromCommit(total_commit: u64, avail_commit: u64, total_phys: u64, avail_phys: u64) struct { total: u64, used: u64 } {
    const total = total_commit -| total_phys;
    const free = avail_commit -| avail_phys;
    return .{ .total = total, .used = total -| free };
}

/// Resolves an absolute `path` to its real, symlink-free form as a plain, correctly-sized `[]u8` a bare
/// `gpa.free` can free. `Io.Dir.realPathFileAbsoluteAlloc` returns `[:0]u8` (via `dupeSentinel(u8, s, 0)`),
/// whose allocation is ONE BYTE LARGER than `.len` suggests: freeing it re-sliced to `[]u8` panics the
/// debug allocator ("Allocation size 35 bytes does not match free size 34"; measured on 0.16, and 0.17.1's
/// `SafeAllocator` likewise refuses a mismatch). Duping into a sentinel-free allocation lets every caller
/// treat the result like any other owned string.
pub fn realPathAlloc(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Io.Dir.realPathFileAbsoluteAlloc(io, path, gpa);
    defer gpa.free(z);
    return gpa.dupe(u8, z);
}

/// The process's real current directory as a plain `[]u8` owned by `gpa`. `realPathFile(".")` opens a
/// real fd for ".": `cwd().realPath` reads `/proc/self/fd/<handle>`, and `Io.Dir.cwd()`'s handle is
/// the `AT_FDCWD` sentinel, which never exists there.
pub fn realCwdAlloc(gpa: Allocator, io: Io) ![]u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPathFile(io, ".", &buf);
    return gpa.dupe(u8, buf[0..n]);
}

// ── time ──────────────────────────────────────────────────────────────────────────────────────

/// Milliseconds left until `timeout`, `-1` for "unbounded" (`.none`), clamped to `[0, i32 max]`.
pub fn timeoutMs(io: Io, timeout: Io.Timeout) i32 {
    return if (timeout.toDurationFromNow(io)) |dur| blk: {
        const ms = dur.raw.toMilliseconds();
        break :blk if (ms < 0) 0 else std.math.cast(i32, ms) orelse std.math.maxInt(i32);
    } else -1;
}

/// A relative `Io.Timeout` of `ms` milliseconds; a negative `ms` (`timeoutMs`'s "unbounded") is
/// `.none`.
pub fn msTimeout(ms: i64) Io.Timeout {
    if (ms < 0) return .none;
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// Whether two process names are the same name. Linux compares bytes (names are case-sensitive);
/// Windows compares ASCII-case-insensitively, as the OS does for image names (`PING.EXE` is `ping.exe`).
pub fn processNameEql(a: []const u8, b: []const u8) bool {
    return if (builtin.target.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

// ── bounded reads of pseudo-files ─────────────────────────────────────────────────────────────

/// Which read path `readBounded` uses. `.io` keeps `Io.File.readStreaming` (cancelable, correct for
/// an ordinary file that may actually block); `.procfs` reads the fd directly through the Linux
/// implementation so ESRCH and friends are classified instead of reaching
/// `std.posix.unexpectedErrno` (`platform_linux.readChunkRaw`). Only Linux ever selects `.procfs`.
pub const ReadMode = enum { io, procfs };

pub fn readBounded(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize, comptime mode: ReadMode) ProcReadError!BoundedRead {
    var f = Io.Dir.cwd().openFile(io, path, .{}) catch |e| switch (e) {
        // A pid that exited before the open, or another user's process whose files the kernel
        // hides from us. Only these mean "gone or not ours"; fd exhaustion and the rest do not.
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => return error.Absent,
        else => return error.ReadFailed,
    };
    defer f.close(io);

    // Every early return below is paired with an explicit `out.deinit(gpa)`: an `errdefer` would
    // fire on the error returns, but not on the `error.Absent` ones that are ORDINARY.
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
            .procfs => impl.readChunkRaw(path, f, &chunk) catch |e| switch (e) {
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
        // allocator failure is a different class from a read failure.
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
                .procfs => impl.readChunkRaw(path, f, &probe) catch 0,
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

/// Whether `path` names anything (a symlink is not followed). `FileNotFound` and `NotDir` (a path
/// component is not a directory, so the path names nothing) mean absent; any other failure
/// (`AccessDenied`, an I/O error) is returned, because the answer is unknown, not "no".
pub fn pathExists(io: Io, path: []const u8) Io.Dir.StatFileError!bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return false,
        else => return e,
    };
    return true;
}

/// `pathExists` for a caller that cannot return an error: a failure other than absence answers true,
/// so the read that follows reports the real error instead of the file being treated as not there.
pub fn fileExists(io: Io, path: []const u8) bool {
    return pathExists(io, path) catch true;
}

/// Reads a whole file at an absolute `path` in a growing loop, never trusting `stat`'s size (a
/// Linux pseudo-file reports 0). `null` means the file could not be read; an ALLOCATOR failure is
/// returned, never folded into that null.
pub fn readWholeFileBounded(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) error{OutOfMemory}!?BoundedRead {
    return readBounded(gpa, io, path, max_bytes, .io) catch |e| switch (e) {
        error.Absent, error.ReadFailed => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

pub fn readWholeFile(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) error{OutOfMemory}!?[]u8 {
    const r = (try readWholeFileBounded(gpa, io, path, max_bytes)) orelse return null;
    return r.bytes;
}

/// Builds the Linux-to-Windows `WSLENV` value (the `/w` flag on every key) that crosses `keys` into
/// the spawned Windows process's environment. A caller-supplied `WSLENV` key is refused by
/// `runWindowsExe` before this is ever called -- composing it here, rather than accepting a
/// caller's own value, is what keeps every crossing env var explicit and visible in `env_passed`
/// (the WSLENV incident this exists to prevent: finding-20260726233657, a silently dropped `/u`-only
/// flag on the wrong direction). Pure string work, so it lives here and not in an implementation.
pub fn composeWslenv(gpa: Allocator, keys: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (keys, 0..) |k, i| {
        if (i != 0) try out.append(gpa, ':');
        try out.appendSlice(gpa, k);
        try out.appendSlice(gpa, "/w");
    }
    return out.toOwnedSlice(gpa);
}

// ── the interface, one line per primitive ─────────────────────────────────────────────────────
//
// Every primitive is declared with its full type, so a signature or error set that differs between
// the two implementations is a compile error here and not a divergence a caller finds on the other
// platform. A caller matches on a named error set and never on an inferred one.

const ChildId = std.process.Child.Id;

// This process.
pub const selfPid: fn () Pid = impl.selfPid;
pub const selfUid: fn () Uid = impl.selfUid;
/// The path of the running executable, caller-owned. Always known: Linux names `/proc/self/exe`
/// itself (its target goes stale once the file is replaced), Windows asks the loader.
pub const selfExePath: fn (Allocator, Io) SelfExePathError![]u8 = impl.selfExePath;
/// Holds the running image's file open from here on (Windows; Linux needs nothing). Call it first thing
/// in `main`, before an install can have replaced the image's name.
pub const pinSelfImage: fn () void = impl.pinSelfImage;
/// A fresh read-only handle on the file THIS BUILD is running from, which is not necessarily the file now
/// at `selfExePath`: an install renames or replaces the name a running server started from. Linux opens
/// `/proc/self/exe`, Windows reopens the handle `pinSelfImage` kept. The caller closes it.
pub const openSelfImage: fn (Io) OpenSelfImageError!Io.File = impl.openSelfImage;
/// This process's environment as one NUL-separated `KEY=VALUE` block, caller-owned; null when it
/// could not be read.
pub const environBlock: fn (Allocator, Io) error{OutOfMemory}!?BoundedRead = impl.environBlock;

/// Puts the user's default Windows environment into `map` before a caller's `env` is layered on top
/// (native Windows: `CreateEnvironmentBlock`; a WSL host: nothing, interop supplies it).
pub const seedUserEnvironment: fn (*std.process.Environ.Map) error{ OutOfMemory, UserEnvironmentUnavailable }!void = impl.seedUserEnvironment;

/// The names `homeDir` consults, in order (`HOME` on Linux; `HOME` then `USERPROFILE` on Windows).
pub const home_env_vars: []const []const u8 = &impl.home_env_vars;

const isHomePath: fn ([]const u8) bool = impl.isHomePath;

/// The user's home directory, resolved once from `env`: the first of `home_env_vars` that is set to
/// an ABSOLUTE path (on Windows a drive-letter or UNC path: a rooted `/c/Users/u` has no drive). Null when none is -- unset, empty and relative values all count as unset, so a
/// caller can never be handed a path it would have to resolve against the cwd. The result borrows
/// from `env`.
pub fn homeDir(env: *const std.process.Environ.Map) ?[]const u8 {
    for (home_env_vars) |name| {
        const v = env.get(name) orelse continue;
        if (isHomePath(v)) return v;
    }
    return null;
}

/// What a tool says when `homeDir` found nothing: names every variable that was consulted.
pub const no_home_detail = switch (builtin.target.os.tag) {
    .windows => "no absolute home directory: neither HOME nor USERPROFILE is set to an absolute path",
    else => "no absolute home directory: HOME is not set to an absolute path",
};

// The process table.
pub const identity: fn (Allocator, Io, Pid) error{OutOfMemory}!?Identity = impl.identity;
pub const statFields: fn (Allocator, Io, Pid) error{OutOfMemory}!?StatFields = impl.statFields;
pub const startTime: fn (Allocator, Io, Pid) error{OutOfMemory}!?u64 = impl.startTime;
pub const listProcesses: fn (Allocator, Io) ListProcessesError![]ProcessInfo = impl.listProcesses;
pub const selfAndAncestors: fn (Allocator, Io) error{OutOfMemory}![]Pid = impl.selfAndAncestors;

// Process handles: the pidfd role.
pub const openHandle: fn (Pid, HandleUse) OpenError!Handle = impl.openHandle;
pub const closeHandle: fn (Handle) void = impl.closeHandle;
/// Waits until a handle in `handles` is ready (its process exited, or a watcher has events) or
/// `timeout` passes; sets `ready[i]` for each ready one and returns how many (0: timed out).
pub const waitHandles: fn (Io, []const Handle, []bool, Io.Timeout) WaitError!usize = impl.waitHandles;
/// Delivers `signal` to the process a handle names; null when delivered, else why not.
pub const signal: fn (Handle, Signal) ?SignalError = impl.signal;
/// Like `signal`, to the handle's whole process group: the process group on Linux, the Job Object the
/// process leads on Windows (the process alone when it leads none).
pub const signalGroup: fn (Handle, Signal) ?SignalError = impl.signalGroup;

// A child this process spawned.
pub const childPid: fn (ChildId) Pid = impl.childPid;
pub const openChildHandle: fn (ChildId) OpenError!Handle = impl.openChildHandle;
pub const closeChildHandle: fn (Handle) void = impl.closeChildHandle;
const formGroup: fn (ChildId) Pid = impl.formGroup;
/// SIGKILL to the whole group the leader leads. Windows: `TerminateJobObject`.
pub const killGroup: fn (GroupLeader) void = impl.killGroup;
/// The pids alive in the group the leader leads -- exactly the group's, never a same-named
/// stranger's -- caller-owned. Null when the platform cannot list a group (Linux: the Windows job of
/// an `exe_run` child is out of sight, so the caller falls back to `tasklist.exe` by image name).
pub const groupMembers: fn (Allocator, GroupLeader) error{OutOfMemory}!?[]Pid = impl.groupMembers;
/// The polite stop for a leader's group: SIGTERM, then SIGCONT so a stopped member can act on it.
/// Windows has no polite stop: the group is terminated.
pub const terminateGroup: fn (GroupLeader) void = impl.terminateGroup;
/// Queues a no-op APC on the calling thread so the alertable wait that opens `std.Io.Batch.cancel` on
/// Windows returns at once instead of sleeping until a pending read completes ("Platforms"). Call it
/// only when the batch has a pending operation (the APC is otherwise left queued). A no-op on Linux.
pub const wakeBatchCancel: fn () void = impl.wakeBatchCancel;
/// Whether any process is left in the leader's group (Windows: the job has an active process).
pub const groupAlive: fn (GroupLeader) bool = impl.groupAlive;
/// SIGKILL to the group of this process's own child the caller has not yet reaped: signalled through a handle
/// to the leader, so a reused pid cannot redirect it (Windows: a child that leads no job is killed alone).
pub const killGroupOfChild: fn (GroupLeader) void = impl.killGroupOfChild;
/// Whether this process is itself a member of group `pgid`: a pid read back from a record, never a `GroupLeader`.
pub const ownGroupIs: fn (Pid) bool = impl.ownGroupIs;

// Sockets.
/// What `socketReadTimeout` found.
pub const SocketRead = union(enum) {
    /// This many bytes (never 0) were read into the buffer.
    data: usize,
    /// Nothing arrived within the timeout, and the peer is still there.
    timed_out,
    /// The peer closed the connection (a read of 0 bytes, a reset, a hangup or an abort).
    closed,
    /// The wait or the read failed for any other reason (never `Canceled`: that is the call's error).
    failed: SocketReadError,
};
/// Reads up to `buf.len` bytes from a connected stream socket, waiting at most `timeout`. `Canceled`
/// is the one error it returns, because an `Io` cancellation is one-shot and a caller that folded it
/// into a result would consume it.
pub const socketReadTimeout: fn (Io, *const Io.net.Socket, []u8, Io.Timeout) error{Canceled}!SocketRead = impl.socketReadTimeout;

// Files.
/// One positional read of an ordinary file: at most `buf.len` bytes at `offset`, 0 at end of file. Not
/// `Io.File.readPositional`: std hands an errno it does not know -- ENODATA from a DrvFs file being appended
/// to included -- to `std.posix.unexpectedErrno`, which prints a stack dump before the caller sees
/// `error.Unexpected`. The cost is the `Io` cancellation checkpoint (an `EINTR` retries): acceptable for a
/// bounded read of a regular file, which is all this is for.
pub const readPositional: fn (Io, Io.File, []u8, u64) ReadAtError!usize = impl.readPositional;
pub const syncDir: fn (Io, []const u8) void = impl.syncDir;
/// What a non-atomic `renameExchange` appends to `b` for the name it parks `a`'s file under (Windows).
pub const exchange_parked_suffix = ".exchange";
/// Makes `a` name `b`'s former file and `b` `a`'s. Linux: ONE atomic `renameat2(RENAME_EXCHANGE)`. Windows
/// has none: three renames through a hard link (`a` exists at every instant, `b` is absent for one
/// step, a crash there is finished by `recoverExchange`). `ExchangeUnsupported`, nothing changed, where
/// the filesystem offers neither.
pub const renameExchange: fn (Allocator, []const u8, []const u8) ExchangeError!void = impl.renameExchange;
/// Finishes an exchange of `a` and `b` that a crash interrupted, leaving both names present. A no-op
/// where `renameExchange` is atomic, and where nothing was interrupted. Call it before reading either name.
pub const recoverExchange: fn (Allocator, []const u8, []const u8) ExchangeError!void = impl.recoverExchange;
pub const rename: fn ([]const u8, []const u8, bool) RenameError!void = impl.rename;
/// Makes `new_abs` a second name for the file `existing_abs`; refused as `PathAlreadyExists` when `new_abs`
/// exists. The kernel call std 0.17.1 lacks on Windows (`Io.Dir.hardLink` answers OperationUnsupported).
pub const hardLink: fn ([]const u8, []const u8) HardLinkError!void = impl.hardLink;
pub const fsStats: fn (Allocator, []const u8) FsStatsError!FsStats = impl.fsStats;
pub const loadAverage: fn (Allocator, Io) HostReadError!?Load = impl.loadAverage;
pub const uptimeSeconds: fn (Allocator, Io) HostReadError!f64 = impl.uptimeSeconds;
pub const memInfo: fn (Allocator, Io) HostReadError!Meminfo = impl.memInfo;
/// A stable identity for the file a `Stat` describes, to notice a file replaced under one name.
pub const fileId: fn (Io.File.Stat) u64 = impl.fileId;

// Windows-exe interop.
pub const translateWindowsPath: fn (Allocator, Io, []const u8) TranslateError![]u8 = impl.translateWindowsPath;
/// The value of the variable that carries `keys` across the Linux/Windows boundary (`WSLENV`), or
/// null where no such variable exists (a native Windows host passes the environment directly).
pub const crossingEnv: fn (Allocator, []const []const u8) error{OutOfMemory}!?[]u8 = impl.crossingEnv;

/// A file-change watcher (inotify on Linux, `ReadDirectoryChangesW` on Windows). `add` returns -1 for
/// a watch that cannot be had, and that condition falls back to the caller's fixed-interval poll.
pub const Watcher = impl.Watcher;
pub const WatchKind = enum { appears, content };

// ── tests: one behaviour test per primitive, run on the host OS ────────────────────────────────
//
// Each pairs the arm that must succeed with the arm that must refuse, so a stub that always
// succeeds or always refuses fails one of them. The Windows implementation is proven by the same
// tests on a Windows host; on any other host it is only compiled (`zig build windows-check`).

const testing = std.testing;

fn sleepArgv() []const []const u8 {
    return if (builtin.target.os.tag == .windows) &.{ "ping", "-n", "30", "127.0.0.1" } else &.{ "sleep", "30" };
}

fn tmpPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir, name: []const u8) ![]u8 {
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    return Io.Dir.path.join(gpa, &.{ root, name });
}

/// How long a test waits for something it has caused to happen (a killed child's exit, a watch event, a
/// process appearing in the table). A deadline, not an expectation: the wait ends the moment the event does,
/// so the bound only matters on a host so loaded that the event is late, where a tight one is a flake.
const eventually_ms = 60_000;

fn eventually(io: Io) Io.Timeout {
    return msTimeout(eventually_ms).toDeadline(io);
}

fn expired(io: Io, deadline: Io.Timeout) bool {
    return timeoutMs(io, deadline) == 0;
}

/// The fd numbers a `sh` child spawned with `opts` (stdout replaced by a file in `tmp`) finds open in
/// `/proc/self/fd`, ascending. The glob holds a directory fd of its own while it expands, but has closed it by
/// the time the loop body runs, so `[ -e ]` (false for a dangling /proc link) drops it from the listing.
fn childFds(gpa: Allocator, io: Io, tmp: *testing.TmpDir, opts: std.process.SpawnOptions) ![]u8 {
    var out = try tmp.dir.createFile(io, "fds", .{});
    defer out.close(io);
    var o = opts;
    o.argv = &.{ "sh", "-c", "for f in /proc/self/fd/*; do [ -e \"$f\" ] && echo ${f##*/}; done; true" };
    o.stdout = .{ .file = out };
    var child = try spawn(io, o);
    const term = try child.wait(io);
    try testing.expect(term == .exited and term.exited == 0);
    return tmp.dir.readFileAlloc(io, "fds", gpa, .limited(4096));
}

/// The fds above 2 this process holds WITHOUT `FD_CLOEXEC`, as "N\n" lines ascending: what every child
/// inherits whatever the spawn does, such as the lock fd `flock(1)` keeps open across a locked
/// `zig build test`. The expected child listing is 0-2 plus these, not 0-2 alone.
fn inheritedFds(gpa: Allocator, io: Io) ![]u8 {
    var fds: std.ArrayList(std.posix.fd_t) = .empty;
    defer fds.deinit(gpa);
    {
        var dir = try Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const fd = std.fmt.parseInt(std.posix.fd_t, entry.name, 10) catch continue;
            if (fd > 2) try fds.append(gpa, fd);
        }
    }
    std.mem.sort(std.posix.fd_t, fds.items, {}, std.sort.asc(std.posix.fd_t));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (fds.items) |fd| {
        const flags = std.posix.system.fcntl(fd, std.posix.F.GETFD, @as(usize, 0));
        // The iteration's own directory fd is closed by now (EBADF), and CLOEXEC ones never reach a child.
        if (std.posix.errno(flags) != .SUCCESS or flags & std.posix.FD_CLOEXEC != 0) continue;
        try out.print(gpa, "{d}\n", .{fd});
    }
    return out.toOwnedSlice(gpa);
}

fn hasFd(listing: []const u8, fd: std.posix.fd_t) bool {
    var it = std.mem.tokenizeScalar(u8, listing, '\n');
    while (it.next()) |line| if ((std.fmt.parseInt(std.posix.fd_t, line, 10) catch continue) == fd) return true;
    return false;
}

test "spawn: an .ignore child sees exactly fds 0-2 plus what this process inherited (std's cached /dev/null is not), and a deliberately passed fd" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Warm up first: the leak only exists from the first `.ignore` spawn (and `run`'s stdin is one) on.
    var warm = try spawn(io, .{ .argv = &.{"true"}, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    _ = try warm.wait(io);
    const ran = try run(gpa, io, .{ .argv = &.{"true"} });
    gpa.free(ran.stdout);
    gpa.free(ran.stderr);

    const inherited = try inheritedFds(gpa, io);
    defer gpa.free(inherited);
    const want = try std.mem.concat(gpa, u8, &.{ "0\n1\n2\n", inherited });
    defer gpa.free(want);
    const bare = try childFds(gpa, io, &tmp, .{ .argv = &.{}, .stdin = .ignore, .stderr = .ignore });
    defer gpa.free(bare);
    try testing.expectEqualStrings(want, bare);

    // A deliberately passed fd arrives (so "exactly 0-2" is not just an empty listing).
    const extra = try tmp.dir.createFile(io, "extra", .{});
    defer extra.close(io);
    const passed = try childFds(gpa, io, &tmp, .{ .argv = &.{}, .stdin = .ignore, .stderr = .ignore, .inherit_files = &.{extra} });
    defer gpa.free(passed);
    try testing.expect(hasFd(passed, extra.handle));
    try testing.expect(hasFd(passed, 0) and hasFd(passed, 1) and hasFd(passed, 2));
    // ... and nothing else: 0-2, what this process inherited, and that one.
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, passed, '\n');
    while (it.next()) |_| n += 1;
    try testing.expectEqual(std.mem.count(u8, want, "\n") + 1, n);
}

test "spawn: control -- a parent fd whose CLOEXEC is cleared IS visible in the child, so the listing can see a leak" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const leaked = try tmp.dir.createFile(io, "leaked", .{});
    defer leaked.close(io);
    try testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.fcntl(leaked.handle, std.posix.F.SETFD, @as(usize, 0))));

    const listing = try childFds(gpa, io, &tmp, .{ .argv = &.{}, .stdin = .ignore, .stderr = .ignore });
    defer gpa.free(listing);
    try testing.expect(hasFd(listing, leaked.handle));
}

test {
    // The Windows implementation's own tests (its job registry is private to it).
    if (builtin.target.os.tag == .windows) _ = @import("platform_windows.zig");
}

test "fileExists: only FileNotFound and NotDir are absent; a file behind a directory that cannot be searched is not reported missing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (selfUid() == 0) return error.SkipZigTest; // root reads through a 000 directory
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "locked", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "locked/f", .data = "x" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    var path_buf: [Io.Dir.max_path_bytes + 16]u8 = undefined;
    const present = try std.fmt.bufPrint(&path_buf, "{s}/locked/f", .{buf[0..n]});
    try std.testing.expect(fileExists(io, present));
    var under_buf: [Io.Dir.max_path_bytes + 16]u8 = undefined;
    const under_file = try std.fmt.bufPrint(&under_buf, "{s}/child", .{present});
    try std.testing.expect(!fileExists(io, under_file)); // NotDir: `f` is a file, so nothing is below it
    try tmp.dir.setFilePermissions(io, "locked", @fromBackingInt(@intCast(0)), .{});
    defer tmp.dir.setFilePermissions(io, "locked", @fromBackingInt(@intCast(0o755)), .{}) catch {};
    try std.testing.expect(fileExists(io, present)); // AccessDenied: the read that follows reports it
    var missing_buf: [Io.Dir.max_path_bytes + 16]u8 = undefined;
    const missing = try std.fmt.bufPrint(&missing_buf, "{s}/no-such-file", .{buf[0..n]});
    try std.testing.expect(!fileExists(io, missing));
}

test "rename: noreplace refuses an existing target and changes nothing; without it the target is replaced" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "A" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b", .data = "B" });
    const a = try tmpPath(gpa, io, &tmp, "a");
    defer gpa.free(a);
    const b = try tmpPath(gpa, io, &tmp, "b");
    defer gpa.free(b);

    try testing.expectError(error.PathAlreadyExists, rename(a, b, true));
    const a_kept = try tmp.dir.readFileAlloc(io, "a", gpa, .limited(16));
    defer gpa.free(a_kept);
    const b_kept = try tmp.dir.readFileAlloc(io, "b", gpa, .limited(16));
    defer gpa.free(b_kept);
    try testing.expectEqualStrings("A", a_kept);
    try testing.expectEqualStrings("B", b_kept);

    try rename(a, b, false);
    const b_now = try tmp.dir.readFileAlloc(io, "b", gpa, .limited(16));
    defer gpa.free(b_now);
    try testing.expectEqualStrings("A", b_now);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "a", .{}));

    try testing.expectError(error.SourceNotFound, rename(a, b, true));
}

test "hardLink: two names for one file, and a name that exists or a source that does not is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "A" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "O" });
    const a = try tmpPath(gpa, io, &tmp, "a");
    defer gpa.free(a);
    const b = try tmpPath(gpa, io, &tmp, "b");
    defer gpa.free(b);
    const other = try tmpPath(gpa, io, &tmp, "other");
    defer gpa.free(other);
    const missing = try tmpPath(gpa, io, &tmp, "missing");
    defer gpa.free(missing);
    const unlinked = try tmpPath(gpa, io, &tmp, "unlinked");
    defer gpa.free(unlinked);

    hardLink(a, b) catch |e| switch (e) {
        // A `\\wsl.localhost` share has no hard links; the refusal is the contract, not a failure.
        error.HardLinksUnsupported => return error.SkipZigTest,
        else => return e,
    };
    const b_now = try tmp.dir.readFileAlloc(io, "b", gpa, .limited(16));
    defer gpa.free(b_now);
    try testing.expectEqualStrings("A", b_now);
    const sa = try tmp.dir.statFile(io, "a", .{});
    const sb = try tmp.dir.statFile(io, "b", .{});
    try testing.expectEqual(fileId(sa), fileId(sb));

    try testing.expectError(error.PathAlreadyExists, hardLink(a, other));
    try testing.expectError(error.SourceNotFound, hardLink(missing, unlinked));
}

test "renameExchange: swaps two files where supported, and is refused by name -- changing nothing -- where not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "A" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b", .data = "B" });
    const a = try tmpPath(gpa, io, &tmp, "a");
    defer gpa.free(a);
    const b = try tmpPath(gpa, io, &tmp, "b");
    defer gpa.free(b);

    const swapped = if (renameExchange(gpa, a, b)) |_| true else |e| switch (e) {
        error.ExchangeUnsupported => false,
        else => return e,
    };
    // Linux's exchange is atomic and Windows' is three renames through a hard link; a filesystem with
    // neither (a `\\wsl.localhost` share) refuses, and the files are then untouched (below).
    const a_now = try tmp.dir.readFileAlloc(io, "a", gpa, .limited(16));
    defer gpa.free(a_now);
    const b_now = try tmp.dir.readFileAlloc(io, "b", gpa, .limited(16));
    defer gpa.free(b_now);
    try testing.expectEqualStrings(if (swapped) "B" else "A", a_now);
    try testing.expectEqualStrings(if (swapped) "A" else "B", b_now);
}

test "renameExchange without an atomic exchange: a crash after each step leaves `a` and every file, and recoverExchange finishes it" {
    // The three-rename exchange is the Windows implementation; Linux's is one atomic call.
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var step: u8 = 1;
    while (step <= 3) : (step += 1) {
        const name_a = try std.fmt.allocPrint(gpa, "a{d}", .{step});
        defer gpa.free(name_a);
        const name_b = try std.fmt.allocPrint(gpa, "b{d}", .{step});
        defer gpa.free(name_b);
        try tmp.dir.writeFile(io, .{ .sub_path = name_a, .data = "A" });
        try tmp.dir.writeFile(io, .{ .sub_path = name_b, .data = "B" });
        const a = try tmpPath(gpa, io, &tmp, name_a);
        defer gpa.free(a);
        const b = try tmpPath(gpa, io, &tmp, name_b);
        defer gpa.free(b);
        const parked_name = try std.fmt.allocPrint(gpa, "{s}{s}", .{ name_b, exchange_parked_suffix });
        defer gpa.free(parked_name);

        impl.exchangeSteps(gpa, a, b, step) catch |e| switch (e) {
            error.ExchangeUnsupported => return error.SkipZigTest, // a share with no hard links
            else => return e,
        };
        // `a` exists after every step; step 2 is the one window in which `b` does not.
        const a_now = try tmp.dir.readFileAlloc(io, name_a, gpa, .limited(16));
        defer gpa.free(a_now);
        try testing.expectEqualStrings(if (step == 1) "A" else "B", a_now);
        if (step == 2) {
            try testing.expectError(error.FileNotFound, tmp.dir.access(io, name_b, .{}));
            // A second exchange now would not mean what its caller asked: refused, nothing changed.
            try testing.expectError(error.FileNotFound, renameExchange(gpa, a, b));
            const parked = try tmp.dir.readFileAlloc(io, parked_name, gpa, .limited(16));
            defer gpa.free(parked);
            try testing.expectEqualStrings("A", parked);
        }

        try recoverExchange(gpa, a, b);
        if (step == 1) {
            // Nothing was interrupted past step 1 (b is still there): the parked name is only a second name
            // of `a`'s file, so recovery deletes it -- it must not be taken for a parked build later, when
            // `b` is absent for another reason -- and leaves both files alone.
            try testing.expectError(error.FileNotFound, tmp.dir.access(io, parked_name, .{}));
            const a_kept = try tmp.dir.readFileAlloc(io, name_a, gpa, .limited(16));
            defer gpa.free(a_kept);
            try testing.expectEqualStrings("A", a_kept);
            try renameExchange(gpa, a, b);
        }
        const a_end = try tmp.dir.readFileAlloc(io, name_a, gpa, .limited(16));
        defer gpa.free(a_end);
        const b_end = try tmp.dir.readFileAlloc(io, name_b, gpa, .limited(16));
        defer gpa.free(b_end);
        try testing.expectEqualStrings("B", a_end);
        try testing.expectEqualStrings("A", b_end);
        if (step != 1) try testing.expectError(error.FileNotFound, tmp.dir.access(io, parked_name, .{}));
    }
}

test "recoverExchange: a stale parked file is not resurrected when b later goes missing for another reason" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "A" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b", .data = "B" });
    const a = try tmpPath(gpa, io, &tmp, "a");
    defer gpa.free(a);
    const b = try tmpPath(gpa, io, &tmp, "b");
    defer gpa.free(b);
    impl.exchangeSteps(gpa, a, b, 1) catch |e| switch (e) {
        error.ExchangeUnsupported => return error.SkipZigTest,
        else => return e,
    };
    // The next install's recovery runs while `b` exists: the leftover goes.
    try recoverExchange(gpa, a, b);
    // Later `b` is removed by something else; a second recovery finds nothing to roll forward.
    try tmp.dir.deleteFile(io, "b");
    try recoverExchange(gpa, a, b);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "b", .{}));
}

test "pinning by file id: the pinned handle names the running image's file after its name is moved aside and another file put there" {
    // Windows' mechanism (Linux reads /proc/self/exe, which follows the inode by construction). Runs on a
    // COPY of a system executable, running as a child, never on the test binary itself.
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const image = try tmpPath(gpa, io, &tmp, "image.exe");
    defer gpa.free(image);
    const aside = try tmpPath(gpa, io, &tmp, "image.aside");
    defer gpa.free(aside);
    try Io.Dir.copyFileAbsolute("C:\\Windows\\System32\\PING.EXE", image, io, .{});
    const original = (try tmp.dir.statFile(io, "image.exe", .{})).size;
    var child = try spawn(io, .{ .argv = &.{ image, "-n", "30", "127.0.0.1" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);

    const wide = try std.unicode.utf8ToUtf16LeAlloc(gpa, image);
    defer gpa.free(wide);
    const pinned = impl.openByFileId(wide) orelse return error.SkipZigTest; // a share that cannot open by id
    defer impl.closeHandle(pinned);
    rename(image, aside, true) catch return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "image.exe", .data = "decoy" });

    var f = try impl.reopen(pinned);
    defer f.close(io);
    try testing.expectEqual(original, (try f.stat(io)).size);
    // The name itself is the decoy: a path-based answer would have been wrong.
    try testing.expectEqual(@as(u64, 5), (try tmp.dir.statFile(io, "image.exe", .{})).size);
}

test "fsStats: a path that does not exist is FileNotFound, not an unexpected-errno dump" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing = try tmpPath(gpa, io, &tmp, "no-such-mount");
    defer gpa.free(missing);
    try testing.expectError(error.FileNotFound, fsStats(gpa, missing));
    if (builtin.os.tag != .linux) return;
    // The other named refusals (Linux errnos): a file used as a directory, an over-long name, a symlink loop.
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "x" });
    const below_file = try tmpPath(gpa, io, &tmp, "plain/below");
    defer gpa.free(below_file);
    try testing.expectError(error.NotDir, fsStats(gpa, below_file));
    const long = try gpa.alloc(u8, 300);
    defer gpa.free(long);
    @memset(long, 'n');
    const too_long = try tmpPath(gpa, io, &tmp, long);
    defer gpa.free(too_long);
    try testing.expectError(error.NameTooLong, fsStats(gpa, too_long));
    try tmp.dir.symLink(io, "loop-b", "loop-a", .{});
    try tmp.dir.symLink(io, "loop-a", "loop-b", .{});
    const loop = try tmpPath(gpa, io, &tmp, "loop-a");
    defer gpa.free(loop);
    try testing.expectError(error.SymLinkLoop, fsStats(gpa, loop));
}

test "rename and hardLink: an over-long name is NameTooLong, a loop or a missing parent is named" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "A" });
    const a = try tmpPath(gpa, io, &tmp, "a");
    defer gpa.free(a);
    const long = try gpa.alloc(u8, 300);
    defer gpa.free(long);
    @memset(long, 'n');
    const too_long = try tmpPath(gpa, io, &tmp, long);
    defer gpa.free(too_long);
    try testing.expectError(error.NameTooLong, rename(a, too_long, false));
    try testing.expectError(error.NameTooLong, hardLink(a, too_long));
    try testing.expectError(error.NameTooLong, renameExchange(gpa, a, too_long));
    const below_file = try tmpPath(gpa, io, &tmp, "a/below");
    defer gpa.free(below_file);
    try testing.expectError(error.NotDir, hardLink(a, below_file));
    try testing.expectError(error.NotDir, renameExchange(gpa, a, below_file));
}

test "readPositional: reads at an offset, 0 at the end, and ENODATA is Unavailable rather than std's unexpected-errno dump" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "0123456789" });
    var f = try tmp.dir.openFile(io, "f", .{});
    defer f.close(io);
    var buf: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), try readPositional(io, f, &buf, 4));
    try testing.expectEqualStrings("456", &buf);
    try testing.expectEqual(@as(usize, 0), try readPositional(io, f, &buf, 10));
    if (builtin.os.tag != .linux) return;
    // DrvFs answers a read that races a Windows-side append with ENODATA (61); std prints a stack dump
    // for it. It must reach the caller as a named, retryable error, once, and the next read is clean.
    impl.setPositionalFaultForTest(.NODATA, 1);
    try testing.expectError(error.Unavailable, readPositional(io, f, &buf, 4));
    try testing.expectEqual(@as(usize, 3), try readPositional(io, f, &buf, 4));
    impl.setPositionalFaultForTest(.IO, 1);
    try testing.expectError(error.ReadFailed, readPositional(io, f, &buf, 4));
}

test "swapFromCommit: counters that cross saturate to zero instead of underflowing" {
    // Swap is the commit limit beyond RAM. Free swap larger than total swap (the two are read at
    // different instants, and the page file can be smaller than RAM) must read as none used.
    const crossed = swapFromCommit(10, 5, 8, 1);
    try testing.expectEqual(@as(u64, 2), crossed.total);
    try testing.expectEqual(@as(u64, 0), crossed.used);
    // A commit limit below physical memory has no swap at all.
    const none = swapFromCommit(4, 4, 8, 2);
    try testing.expectEqual(@as(u64, 0), none.total);
    try testing.expectEqual(@as(u64, 5), swapFromCommit(100, 90, 60, 55).used);
}

test "SignalError: each Linux errno maps to one platform-neutral word" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const sig = impl.signalError;
    try testing.expectEqual(@as(?SignalError, null), sig(.SUCCESS));
    try testing.expectEqual(@as(?SignalError, .gone), sig(.SRCH));
    try testing.expectEqual(@as(?SignalError, .access_denied), sig(.PERM));
    try testing.expectEqual(@as(?SignalError, .access_denied), sig(.ACCES));
    try testing.expectEqual(@as(?SignalError, .invalid), sig(.INVAL));
    try testing.expectEqual(@as(?SignalError, .other), sig(.IO));
}

test "fsStats / memInfo / uptimeSeconds / loadAverage: real values that agree with each other" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(gpa, io, &tmp, ".");
    defer gpa.free(dir);

    const fs = try fsStats(gpa, dir);
    try testing.expect(fs.total > 0);
    try testing.expect(fs.free <= fs.total);
    try testing.expect(fs.available <= fs.total);

    const mi = try memInfo(gpa, io);
    try testing.expect(mi.mem_total > 0);
    try testing.expect(mi.mem_available <= mi.mem_total);
    try testing.expect(mi.swap_used <= mi.swap_total);

    try testing.expect((try uptimeSeconds(gpa, io)) > 0);

    // Windows has no load average: its absence is the contract, not a failure.
    const load = try loadAverage(gpa, io);
    if (builtin.target.os.tag == .windows) {
        try testing.expect(load == null);
    } else {
        try testing.expect(load != null);
        try testing.expect(load.?.one >= 0);
    }
}

test "homeDir: the first absolute variable wins; unset, empty and relative values are skipped" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const abs_a = if (builtin.os.tag == .windows) "C:\\Users\\a" else "/home/a";
    const abs_b = if (builtin.os.tag == .windows) "C:\\Users\\b" else "/home/b";

    try std.testing.expect(homeDir(&env) == null);
    try env.put("HOME", "");
    try std.testing.expect(homeDir(&env) == null);
    try env.put("HOME", "relative/home");
    try std.testing.expect(homeDir(&env) == null);
    try env.put("HOME", abs_a);
    try std.testing.expectEqualStrings(abs_a, homeDir(&env).?);

    if (builtin.os.tag == .windows) {
        // USERPROFILE is the fallback, never an override of an absolute HOME.
        try env.put("USERPROFILE", abs_b);
        try std.testing.expectEqualStrings(abs_a, homeDir(&env).?);
        // A rooted path with no drive (what a POSIX-flavoured shell exports) is not a home.
        try env.put("HOME", "/c/Users/a");
        try std.testing.expectEqualStrings(abs_b, homeDir(&env).?);
        try env.put("HOME", "\\Users\\a");
        try std.testing.expectEqualStrings(abs_b, homeDir(&env).?);
        try env.put("HOME", "//server/share/a");
        try std.testing.expectEqualStrings("//server/share/a", homeDir(&env).?);
        // No share, or a device namespace: not a home.
        try env.put("HOME", "\\\\server");
        try std.testing.expectEqualStrings(abs_b, homeDir(&env).?);
        try env.put("HOME", "\\\\?\\C:\\Users\\a");
        try std.testing.expectEqualStrings(abs_b, homeDir(&env).?);
        _ = env.swapRemove("HOME");
        try std.testing.expectEqualStrings(abs_b, homeDir(&env).?);
        try env.put("USERPROFILE", "Users\\b");
        try std.testing.expect(homeDir(&env) == null);
    } else {
        // USERPROFILE means nothing on Linux.
        _ = env.swapRemove("HOME");
        try env.put("USERPROFILE", abs_b);
        try std.testing.expect(homeDir(&env) == null);
    }
}

test "environBlock: carries PATH as a NUL-separated KEY=VALUE entry and no entry without a key" {
    const gpa = testing.allocator;
    const io = testing.io;
    const blk = (try environBlock(gpa, io)) orelse return error.TestUnexpectedResult;
    defer gpa.free(blk.bytes);
    var found_path = false;
    var it = std.mem.splitScalar(u8, blk.bytes, 0);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        try testing.expect(entry[0] != '=');
        try testing.expect(std.mem.findScalar(u8, entry, '=') != null);
        if (entry.len >= 5 and std.ascii.eqlIgnoreCase(entry[0..5], "PATH=")) found_path = true;
    }
    try testing.expect(found_path);
}

test "fileId: one file has one id; two files have two" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f1", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "f2", .data = "2" });
    const s1 = try tmp.dir.statFile(io, "f1", .{});
    const s1_again = try tmp.dir.statFile(io, "f1", .{});
    const s2 = try tmp.dir.statFile(io, "f2", .{});
    try testing.expectEqual(fileId(s1), fileId(s1_again));
    try testing.expect(fileId(s1) != fileId(s2));
}

test "socketReadTimeout: nothing to read is timed_out, data is data, a closed peer is closed" {
    const io = testing.io;
    var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var peer = try server.accept(io);
    var buf: [16]u8 = undefined;
    const short: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(150), .clock = .awake } };
    const long: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

    const t0 = Io.Timestamp.now(io, .awake);
    try testing.expect((try socketReadTimeout(io, &client.socket, &buf, short)) == .timed_out);
    const waited = t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(waited >= 100); // never early; how late is the host's business

    var wbuf: [16]u8 = undefined;
    var w = peer.writer(io, &wbuf);
    try w.interface.writeAll("hi");
    try w.interface.flush();
    const n = switch (try socketReadTimeout(io, &client.socket, &buf, long)) {
        .data => |n| n,
        else => return error.NoData,
    };
    try testing.expectEqualStrings("hi", buf[0..n]);

    peer.close(io);
    try testing.expect((try socketReadTimeout(io, &client.socket, &buf, long)) == .closed);
}

test "process table: this process is listed with its stable start time; a pid that names nothing is absent" {
    const gpa = testing.allocator;
    const io = testing.io;
    const me = selfPid();
    const t1 = (try startTime(gpa, io, me)) orelse return error.TestUnexpectedResult;
    const t2 = (try startTime(gpa, io, me)).?;
    try testing.expectEqual(t1, t2);
    try testing.expect((try startTime(gpa, io, 0x7ffffff0)) == null);
    try testing.expect((try identity(gpa, io, 0x7ffffff0)) == null);

    const id = (try identity(gpa, io, me)).?;
    try testing.expect(id.ppid != me);
    const sf = (try statFields(gpa, io, me)).?;
    try testing.expectEqual(t1, sf.start_time);
    try testing.expect(sf.rss_kb.? > 0);

    const ancestors = try selfAndAncestors(gpa, io);
    defer gpa.free(ancestors);
    try testing.expectEqual(me, ancestors[0]);

    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    var seen = false;
    for (procs) |p| if (p.pid == me) {
        seen = true;
        try testing.expect(p.start_time != null and p.start_time.? == t1);
    };
    try testing.expect(seen);
}

test "waitHandles: 65 handles on one child are all ready after a kill, which Windows waits on by probing past its 64-object call" {
    const io = testing.io;
    var child = try spawn(io, .{ .argv = sleepArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    const h = try openHandle(childPid(child.id.?), .signal);
    defer closeHandle(h);
    var hs: [65]Handle = @splat(h);
    var ready: [65]bool = @splat(true);

    try testing.expectEqual(@as(usize, 0), try waitHandles(io, &hs, &ready, msTimeout(50)));
    for (ready) |r| try testing.expect(!r);

    try testing.expect(signal(h, .kill) == null);
    try testing.expectEqual(@as(usize, 65), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));
    for (ready) |r| try testing.expect(r);
}

test "waitHandles: more than max_wait_handles is SystemResources on both platforms, without waiting" {
    const io = testing.io;
    var child = try spawn(io, .{ .argv = sleepArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    const h = try openHandle(childPid(child.id.?), .wait);
    defer closeHandle(h);
    var hs: [max_wait_handles + 1]Handle = @splat(h);
    var ready: [max_wait_handles + 1]bool = @splat(false);
    try testing.expectError(error.SystemResources, waitHandles(io, &hs, &ready, .none));
    // The limit itself is fine: the same child, 256 handles, nothing ready yet.
    try testing.expectEqual(@as(usize, 0), try waitHandles(io, hs[0..max_wait_handles], ready[0..max_wait_handles], msTimeout(50)));
}

test "process handle: a live child is not ready, a signal makes it ready, and a signal after it is reaped reports SRCH" {
    const io = testing.io;
    var child = try spawn(io, .{ .argv = sleepArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io); // a no-op once `wait` has reaped it
    const h = try openHandle(childPid(child.id.?), .signal);
    defer closeHandle(h);
    var hs = [1]Handle{h};
    var ready = [1]bool{true};

    try testing.expectEqual(@as(usize, 0), try waitHandles(io, &hs, &ready, msTimeout(50)));
    try testing.expect(!ready[0]);

    try testing.expect(signal(h, .kill) == null);
    try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));
    try testing.expect(ready[0]);

    _ = try child.wait(io);
    try testing.expectEqual(SignalError.gone, signal(h, .term).?);
}

/// A command whose child spawns a grandchild and waits: the process the group kill must reach.
fn grandchildArgv() []const []const u8 {
    return if (builtin.target.os.tag == .windows)
        &.{ "cmd.exe", "/c", "ping", "-n", "30", "127.0.0.1" }
    else
        &.{ "/bin/sh", "-c", "sleep 30; :" };
}

fn findChildOf(gpa: Allocator, io: Io, parent: Pid) !Pid {
    const deadline = eventually(io);
    while (!expired(io, deadline)) {
        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        for (procs) |p| if (p.ppid == parent) return p.pid;
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.TestUnexpectedResult;
}

test "GroupLeader.fromPid refuses the pids whose group a caller may never end" {
    try testing.expect(GroupLeader.fromPid(0) == null); // kill(-0) is the caller's own group
    try testing.expect(GroupLeader.fromPid(1) == null);
    try testing.expect(GroupLeader.fromPid(-1) == null); // kill(-(-1)) is every process the caller may signal
    try testing.expectEqual(@as(Pid, 4242), GroupLeader.fromPid(4242).?.pid());
}

test "process group: killing the leader's group reaches its grandchild and not a bystander, however the group is named; a pid that leads nothing has no group" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testing.expect(!groupAlive(GroupLeader.fromPid(0x7ffffff0).?));

    var bystander = try spawnGroupLeader(io, .{ .argv = sleepArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer bystander.child.kill(io);
    const by_pid = bystander.leader.pid();

    // Every way a caller reaches a group: the leader (`killGroup`), a handle to the leader (`signalGroup`), and the
    // leader of a child not yet reaped (`killGroupOfChild`).
    for ([_]enum { by_leader, by_handle, of_child }{ .by_leader, .by_handle, .of_child }) |way| {
        var spawned = try spawnGroupLeader(io, .{ .argv = grandchildArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        defer spawned.child.kill(io);
        const leader = spawned.leader;
        const gc_pid = try findChildOf(gpa, io, leader.pid());
        const gc = try openHandle(gc_pid, .signal);
        defer closeHandle(gc);
        try testing.expect(groupAlive(leader));

        switch (way) {
            .by_leader => killGroup(leader),
            .by_handle => {
                const lh = try openChildHandle(spawned.child.id.?);
                defer closeChildHandle(lh);
                try testing.expect(signalGroup(lh, .kill) == null);
            },
            .of_child => killGroupOfChild(leader),
        }

        var hs = [1]Handle{gc};
        var ready = [1]bool{false};
        try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));
        _ = try spawned.child.wait(io);
        const gone_by = eventually(io);
        while (groupAlive(leader) and !expired(io, gone_by)) try Io.sleep(io, .fromMilliseconds(20), .awake);
        try testing.expect(!groupAlive(leader));
    }

    // The bystander shares nothing with the groups killed above.
    var hs = [1]Handle{try openHandle(by_pid, .wait)};
    defer closeHandle(hs[0]);
    var ready = [1]bool{true};
    try testing.expectEqual(@as(usize, 0), try waitHandles(io, &hs, &ready, msTimeout(50)));
    try testing.expect(groupAlive(bystander.leader));
    terminateGroup(bystander.leader);
    try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));
}

test "a child started with plain spawn leads no group: asking for its pid or a handle forms nothing" {
    const io = testing.io;
    var child = try spawn(io, .{ .argv = sleepArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    const pid = childPid(child.id.?);
    const h = try openChildHandle(child.id.?);
    defer closeChildHandle(h);
    if (builtin.os.tag == .windows) {
        // No job was formed by either call, so the pid names no group and no group is alive.
        try testing.expect(!groupAlive(GroupLeader.fromPid(pid).?));
        try testing.expect(!ownGroupIs(pid));
    }
    var hs = [1]Handle{h};
    var ready = [1]bool{true};
    try testing.expectEqual(@as(usize, 0), try waitHandles(io, &hs, &ready, msTimeout(50)));
}

test "groupMembers: a group lists its own processes and not a same-image stranger; Linux says it cannot list" {
    const gpa = testing.allocator;
    const io = testing.io;
    if (builtin.os.tag != .windows) {
        try testing.expect((try groupMembers(gpa, GroupLeader.fromPid(2).?)) == null);
        return;
    }
    // Two children of the same image: only the one spawned as a group leader is formed into a job.
    var stranger = try spawn(io, .{ .argv = sleepArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer stranger.kill(io);
    var spawned = try spawnGroupLeader(io, .{ .argv = sleepArgv(), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer spawned.child.kill(io);
    const leader = spawned.leader;

    // A pid that leads no job is "cannot say" (null), never an empty list.
    try testing.expect((try groupMembers(gpa, GroupLeader.fromPid(0x7ffffff0).?)) == null);

    const live = (try groupMembers(gpa, leader)).?;
    defer gpa.free(live);
    // Exactly the group's one process: the stranger, same image, is alive and not in the list.
    try testing.expectEqual(@as(usize, 1), live.len);
    try testing.expectEqual(leader.pid(), live[0]);

    killGroup(leader);
    const deadline = eventually(io);
    while (true) {
        const now = (try groupMembers(gpa, leader)).?;
        defer gpa.free(now);
        if (now.len == 0) break;
        if (expired(io, deadline)) return error.TestUnexpectedResult;
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
}

test "process table: a child's argv and cwd are read from its own memory; a process that cannot be opened reads as empty and null" {
    const gpa = testing.allocator;
    const io = testing.io;
    var wdir = try WatchDir.init(gpa, io);
    defer wdir.deinit(gpa, io);
    var child = try spawn(io, .{ .argv = sleepArgv(), .cwd = .{ .path = wdir.root }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    const pid = childPid(child.id.?);

    const deadline = eventually(io);
    while (!expired(io, deadline)) {
        const procs = try listProcesses(gpa, io);
        defer freeProcesses(gpa, procs);
        for (procs) |p| if (p.pid == pid) {
            // A child still starting up has not published its parameters yet: look again.
            if (p.argv.len == 0) break;
            try testing.expectEqual(sleepArgv().len, p.argv.len);
            for (sleepArgv()[1..], p.argv[1..]) |want, got| try testing.expectEqualStrings(want, got);
            try testing.expectEqualStrings(sleepArgv()[0], baseName(p.argv[0]));
            try testing.expect(p.cwd != null);
            try testing.expect(std.ascii.eqlIgnoreCase(wdir.root, p.cwd.?));
            return checkUnreadable(gpa, io);
        };
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.TestUnexpectedResult;
}

/// The refusal arm: Windows' System process (pid 4) cannot be opened for memory reads, so it is
/// listed with no command line and no directory rather than dropped or given invented ones.
fn checkUnreadable(gpa: Allocator, io: Io) !void {
    if (builtin.target.os.tag != .windows) return;
    const procs = try listProcesses(gpa, io);
    defer freeProcesses(gpa, procs);
    for (procs) |p| if (p.pid == 4) {
        try testing.expectEqual(@as(usize, 0), p.argv.len);
        try testing.expect(p.cwd == null);
        return;
    };
    return error.TestUnexpectedResult;
}

test "openHandle: a pid that names nothing is NoSuchProcess; pid 0 is InvalidPid or NoSuchProcess, never a handle" {
    try testing.expectError(error.NoSuchProcess, openHandle(0x7ffffff0, .wait));
    if (openHandle(0, .wait)) |h| {
        closeHandle(h);
        return error.TestUnexpectedResult;
    } else |e| try testing.expect(e == error.InvalidPid or e == error.NoSuchProcess);
}

fn dupeRealPath(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    const z = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(z);
    return gpa.dupe(u8, z);
}

/// A scratch directory on a local disk. Windows: under `%TEMP%`, because the test tree may sit on a
/// `\\wsl.localhost` share, which carries no change notification (a `Watcher` refuses it by design)
/// and cannot be a process's working directory. Elsewhere: `testing.tmpDir`.
const WatchDir = struct {
    dir: Io.Dir,
    root: []u8,
    base: ?Io.Dir = null,
    sub: []u8 = &.{},
    tmp: ?testing.TmpDir = null,

    fn init(gpa: Allocator, io: Io) !WatchDir {
        if (builtin.target.os.tag != .windows) {
            var t = testing.tmpDir(.{});
            errdefer t.cleanup();
            return .{ .dir = t.dir, .root = try dupeRealPath(gpa, io, t.dir), .tmp = t };
        }
        const blk = (try environBlock(gpa, io)) orelse return error.SkipZigTest;
        defer gpa.free(blk.bytes);
        var temp: ?[]const u8 = null;
        var it = std.mem.splitScalar(u8, blk.bytes, 0);
        while (it.next()) |entry| if (entry.len > 5 and std.ascii.eqlIgnoreCase(entry[0..5], "TEMP=")) {
            temp = entry[5..];
        };
        var rnd: [6]u8 = undefined;
        io.random(&rnd);
        const sub = try std.fmt.allocPrint(gpa, "workbench-platform-test-{x}", .{rnd});
        errdefer gpa.free(sub);
        var base = try Io.Dir.openDirAbsolute(io, temp orelse return error.SkipZigTest, .{});
        errdefer base.close(io);
        const dir = try base.createDirPathOpen(io, sub, .{});
        return .{ .dir = dir, .root = try Io.Dir.path.join(gpa, &.{ temp.?, sub }), .base = base, .sub = sub };
    }

    fn deinit(self: *WatchDir, gpa: Allocator, io: Io) void {
        if (self.tmp) |*t| {
            t.cleanup();
        } else {
            self.dir.close(io);
            self.base.?.deleteTree(io, self.sub) catch {};
            self.base.?.close(io);
            gpa.free(self.sub);
        }
        gpa.free(self.root);
    }
};

test "Watcher: drain propagates an allocation failure instead of dropping the event" {
    const gpa = testing.allocator;
    const io = testing.io;
    var wdir = try WatchDir.init(gpa, io);
    defer wdir.deinit(gpa, io);
    const target = try Io.Dir.path.join(gpa, &.{ wdir.root, "x.txt" });
    defer gpa.free(target);

    var w: Watcher = .{};
    defer w.deinit();
    const wd = w.add(gpa, target, .appears);
    try testing.expect(wd >= 0);
    const h = w.handle() orelse return error.TestUnexpectedResult;
    try wdir.dir.writeFile(io, .{ .sub_path = "x.txt", .data = "1" });
    var hs = [1]Handle{h};
    var ready = [1]bool{true};
    try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));

    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var fired: std.ArrayList(i32) = .empty;
    defer fired.deinit(gpa);
    try testing.expectError(error.OutOfMemory, w.drain(&fired, failing.allocator()));
}

test "Watcher: a watch reports a created entry through its waitable handle, a second watch on the directory shares the descriptor, and a directory that does not exist is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var wdir = try WatchDir.init(gpa, io);
    defer wdir.deinit(gpa, io);
    const target = try Io.Dir.path.join(gpa, &.{ wdir.root, "x.txt" });
    defer gpa.free(target);
    const other = try Io.Dir.path.join(gpa, &.{ wdir.root, "y.txt" });
    defer gpa.free(other);
    const missing = try Io.Dir.path.join(gpa, &.{ wdir.root, "no-such-dir", "z.txt" });
    defer gpa.free(missing);

    var w: Watcher = .{};
    defer w.deinit();
    try testing.expect(w.handle() == null); // lazily created: no watch, no instance
    try testing.expectEqual(@as(i32, -1), w.add(gpa, missing, .appears));
    const wd = w.add(gpa, target, .appears);
    try testing.expect(wd >= 0);
    try testing.expectEqual(wd, w.add(gpa, other, .content)); // same directory, one watch
    const h = w.handle() orelse return error.TestUnexpectedResult;

    var fired: std.ArrayList(i32) = .empty;
    defer fired.deinit(gpa);
    try w.drain(&fired, gpa);
    try testing.expectEqual(@as(usize, 0), fired.items.len); // nothing happened yet
    var hs = [1]Handle{h};
    var ready = [1]bool{true};
    try testing.expectEqual(@as(usize, 0), try waitHandles(io, &hs, &ready, msTimeout(50)));
    try testing.expect(!ready[0]);

    try wdir.dir.writeFile(io, .{ .sub_path = "x.txt", .data = "1" });
    try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));
    try w.drain(&fired, gpa);
    try testing.expect(fired.items.len >= 1);
    try testing.expectEqual(wd, fired.items[0]);

    // Drained and re-armed: the handle is quiet again, and the next change wakes it again.
    try testing.expectEqual(@as(usize, 0), try waitHandles(io, &hs, &ready, msTimeout(50)));
    try wdir.dir.writeFile(io, .{ .sub_path = "y.txt", .data = "2" });
    try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));
}

test "Watcher: stopping or widening one watch while another watch's completion has already set the shared event leaves both working" {
    const gpa = testing.allocator;
    const io = testing.io;
    var wdir = try WatchDir.init(gpa, io);
    defer wdir.deinit(gpa, io);
    try wdir.dir.createDirPath(io, "sub");
    const a = try Io.Dir.path.join(gpa, &.{ wdir.root, "a.txt" });
    defer gpa.free(a);
    const b = try Io.Dir.path.join(gpa, &.{ wdir.root, "sub", "b.txt" });
    defer gpa.free(b);

    var w: Watcher = .{};
    defer w.deinit();
    const wa = w.add(gpa, a, .appears);
    const wb = w.add(gpa, b, .appears);
    try testing.expect(wa >= 0 and wb >= 0 and wa != wb);
    const h = w.handle() orelse return error.TestUnexpectedResult;

    // This is a smoke test of the path, not a reproduction: on a local NTFS volume a cancelled
    // request completes synchronously, so it also passes on the pre-fix `stop()`. The race needs a
    // redirector or network share, where the cancel completes asynchronously.
    // B fires: the shared event is now set, which is what made the old stop() return before A's
    // cancelled request had completed.
    try wdir.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "1" });
    var hs = [1]Handle{h};
    var ready = [1]bool{true};
    try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));

    // Widening A's filter stops and re-arms A while the event is set and B's completion is undrained.
    try testing.expectEqual(wa, w.add(gpa, a, .content));

    var fired: std.ArrayList(i32) = .empty;
    defer fired.deinit(gpa);
    try w.drain(&fired, gpa);
    try testing.expect(std.mem.indexOfScalar(i32, fired.items, wb) != null);
    try testing.expect(std.mem.indexOfScalar(i32, fired.items, wa) == null);

    // A, re-armed with the wider filter, still reports; B was re-armed by the drain and reports again.
    fired.clearRetainingCapacity();
    try wdir.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "1" });
    try wdir.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "22" });
    try testing.expectEqual(@as(usize, 1), try waitHandles(io, &hs, &ready, msTimeout(eventually_ms)));
    // A's and B's completions land independently: drain until A has reported, not after a fixed nap.
    const reported_by = eventually(io);
    while (std.mem.indexOfScalar(i32, fired.items, wa) == null) {
        try w.drain(&fired, gpa);
        if (std.mem.indexOfScalar(i32, fired.items, wa) != null) break;
        if (expired(io, reported_by)) break;
        _ = try waitHandles(io, &hs, &ready, msTimeout(100));
    }
    try testing.expect(std.mem.indexOfScalar(i32, fired.items, wa) != null);
    // Leave with the event set and both requests pending: deinit must wait for both completions.
    try wdir.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "333" });
}
