// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Windows implementation of `platform.zig`: a process `HANDLE` plays the pidfd's role
//! (`WaitForMultipleObjects` for readiness, `TerminateProcess` for every signal), the Toolhelp
//! snapshot is the process table, `MoveFileExW` is the rename. The contract of each primitive is
//! stated once, in `platform.zig` and docs/server.md "Platforms"; the comments here carry only what
//! is specific to Windows.
//!
//! `std.os.windows.kernel32` does not carry the process and snapshot calls (0.16, and still none of
//! them in 0.17.1), so each one this file needs is declared here against `kernel32` directly. These
//! externs are this layer's chosen boundary, not a stopgap: the cross-built executables import each
//! one from KERNEL32.dll (`zig objdump --imports`, 0.17.1).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const windows = std.os.windows;
const P = @import("platform.zig");

const Pid = P.Pid;
const GroupLeader = P.GroupLeader;
const Identity = P.Identity;
const StatFields = P.StatFields;
const ProcessInfo = P.ProcessInfo;
const BoundedRead = P.BoundedRead;
const Signal = P.Signal;
const OpenError = P.OpenError;

pub const Handle = windows.HANDLE;

/// Windows has no spawn option that starts a child as a group leader, so the spawn passes nothing. The
/// group is a Job Object formed right AFTER the spawn, by `formGroup` (`platform.spawnGroupLeader`; see
/// "a child this process spawned").
pub const own_group: ?std.posix.pid_t = null;

const max_kernel_wait = 64;

// `jobProcessIds` reads a job's id list as pointer-sized words and `readPebStrings` reads the 64-bit PEB:
// both assume this layout, so a 32-bit build is refused here and not read wrongly.
comptime {
    std.debug.assert(@sizeOf(usize) == 8);
}

const DWORD = u32;
const BOOL = i32;

const PROCESS_TERMINATE: DWORD = 0x0001;
const PROCESS_VM_READ: DWORD = 0x0010;
const PROCESS_QUERY_INFORMATION: DWORD = 0x0400;
const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;
const SYNCHRONIZE: DWORD = 0x00100000;
const JOB_OBJECT_TERMINATE: DWORD = 0x0008;
const JOB_OBJECT_QUERY: DWORD = 0x0004;
const JobObjectBasicAccountingInformation: c_int = 1;

const WAIT_OBJECT_0: DWORD = 0;
const WAIT_TIMEOUT: DWORD = 258;
const WAIT_FAILED: DWORD = 0xFFFFFFFF;
const INFINITE: DWORD = 0xFFFFFFFF;

const TH32CS_SNAPPROCESS: DWORD = 0x00000002;
const MOVEFILE_REPLACE_EXISTING: DWORD = 0x1;
const MOVEFILE_WRITE_THROUGH: DWORD = 0x8;

const ERROR_FILE_NOT_FOUND: DWORD = 2;
const ERROR_PATH_NOT_FOUND: DWORD = 3;
const ERROR_ACCESS_DENIED: DWORD = 5;
const ERROR_SHARING_VIOLATION: DWORD = 32;
const ERROR_MORE_DATA: DWORD = 234;
const ERROR_NOT_SAME_DEVICE: DWORD = 17;
const ERROR_WRITE_PROTECT: DWORD = 19;
const ERROR_INVALID_FUNCTION: DWORD = 1;
const ERROR_NOT_SUPPORTED: DWORD = 50;
const ERROR_FILE_EXISTS: DWORD = 80;
const ERROR_INVALID_PARAMETER: DWORD = 87;
const ERROR_DIR_NOT_EMPTY: DWORD = 145;
const ERROR_ALREADY_EXISTS: DWORD = 183;
const ERROR_TOO_MANY_LINKS: DWORD = 1142;
const ERROR_BAD_NETPATH: DWORD = 53;
const ERROR_BUFFER_OVERFLOW: DWORD = 111;
const ERROR_DISK_FULL: DWORD = 112;
const ERROR_INVALID_NAME: DWORD = 123;
const ERROR_FILENAME_EXCED_RANGE: DWORD = 206;
const ERROR_DIRECTORY: DWORD = 267;

const FileTime = extern struct { low: DWORD, high: DWORD };

/// `AFD_POLL_INFO` with one handle. `events`: RECEIVE, RECEIVE_EXPEDITED, DISCONNECT, ABORT, LOCAL_CLOSE,
/// CONNECT_FAIL -- the last four make a read return (0 or an error) rather than wait.
const AfdPollInfo = extern struct {
    timeout: i64,
    handle_count: u32,
    exclusive: u32,
    handle: extern struct { handle: Handle, events: u32, status: i32 },
};
const AFD_POLL_RECEIVE: u32 = 0x1 | 0x2;
/// DISCONNECT, ABORT, LOCAL_CLOSE, CONNECT_FAIL: the peer is gone.
const AFD_POLL_CLOSED: u32 = 0x8 | 0x10 | 0x20 | 0x100;
const AFD_POLL_READABLE: u32 = AFD_POLL_RECEIVE | AFD_POLL_CLOSED;

const ProcessEntry = extern struct {
    dwSize: DWORD,
    cntUsage: DWORD,
    th32ProcessID: DWORD,
    th32DefaultHeapID: usize,
    th32ModuleID: DWORD,
    cntThreads: DWORD,
    th32ParentProcessID: DWORD,
    pcPriClassBase: i32,
    dwFlags: DWORD,
    szExeFile: [260]u16,
};

const ProcessMemoryCounters = extern struct {
    cb: DWORD,
    PageFaultCount: DWORD,
    PeakWorkingSetSize: usize,
    WorkingSetSize: usize,
    QuotaPeakPagedPoolUsage: usize,
    QuotaPagedPoolUsage: usize,
    QuotaPeakNonPagedPoolUsage: usize,
    QuotaNonPagedPoolUsage: usize,
    PagefileUsage: usize,
    PeakPagefileUsage: usize,
};

const JobBasicAccounting = extern struct {
    TotalUserTime: i64,
    TotalKernelTime: i64,
    ThisPeriodTotalUserTime: i64,
    ThisPeriodTotalKernelTime: i64,
    TotalPageFaultCount: DWORD,
    TotalProcesses: DWORD,
    ActiveProcesses: DWORD,
    TotalTerminatedProcesses: DWORD,
};

const MemoryStatusEx = extern struct {
    dwLength: DWORD,
    dwMemoryLoad: DWORD,
    ullTotalPhys: u64,
    ullAvailPhys: u64,
    ullTotalPageFile: u64,
    ullAvailPageFile: u64,
    ullTotalVirtual: u64,
    ullAvailVirtual: u64,
    ullAvailExtendedVirtual: u64,
};

extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
extern "kernel32" fn OpenProcess(access: DWORD, inherit: BOOL, pid: DWORD) callconv(.winapi) ?Handle;
extern "kernel32" fn CloseHandle(h: Handle) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(h: Handle, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn WaitForMultipleObjects(n: DWORD, hs: [*]const Handle, wait_all: BOOL, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn TerminateProcess(h: Handle, exit_code: c_uint) callconv(.winapi) BOOL;
extern "kernel32" fn GetProcessId(h: Handle) callconv(.winapi) DWORD;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
extern "kernel32" fn GetProcessTimes(h: Handle, creation: *FileTime, exit: *FileTime, kernel: *FileTime, user: *FileTime) callconv(.winapi) BOOL;
extern "kernel32" fn CreateToolhelp32Snapshot(flags: DWORD, pid: DWORD) callconv(.winapi) Handle;
extern "kernel32" fn Process32FirstW(snapshot: Handle, entry: *ProcessEntry) callconv(.winapi) BOOL;
extern "kernel32" fn Process32NextW(snapshot: Handle, entry: *ProcessEntry) callconv(.winapi) BOOL;
extern "kernel32" fn QueryFullProcessImageNameW(h: Handle, flags: DWORD, name: [*]u16, size: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn K32GetProcessMemoryInfo(h: Handle, counters: *ProcessMemoryCounters, cb: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CreateHardLinkW(new: [*:0]const u16, existing: [*:0]const u16, attrs: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GetDiskFreeSpaceExW(dir: [*:0]const u16, available: *u64, total: *u64, free: *u64) callconv(.winapi) BOOL;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn GlobalMemoryStatusEx(status: *MemoryStatusEx) callconv(.winapi) BOOL;
extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]u16;
extern "kernel32" fn FreeEnvironmentStringsW(block: [*]u16) callconv(.winapi) BOOL;
extern "kernel32" fn ReadProcessMemory(h: Handle, base: ?*const anyopaque, buf: *anyopaque, size: usize, read: ?*usize) callconv(.winapi) BOOL;
extern "kernel32" fn CreateJobObjectW(attrs: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn OpenJobObjectW(access: DWORD, inherit: BOOL, name: [*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn AssignProcessToJobObject(job: Handle, process: Handle) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateJobObject(job: Handle, exit_code: c_uint) callconv(.winapi) BOOL;
extern "kernel32" fn QueryInformationJobObject(job: Handle, class: c_int, info: *anyopaque, len: DWORD, returned: ?*DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn IsProcessInJob(process: Handle, job: ?Handle, result: *BOOL) callconv(.winapi) BOOL;

// ── this process ─────────────────────────────────────────────────────────────────────────────────

/// The variables that name the user's home directory, in the order they are tried: `HOME` when a
/// POSIX-flavoured shell set it, else the native `USERPROFILE`.
pub const home_env_vars = [_][]const u8{ "HOME", "USERPROFILE" };

/// Whether `path` names a home directory on its own: `X:\...` or `X:/...`, or a `\\server\share`
/// UNC path. A rooted path with no drive (`\Users\u`, or the `/c/Users/u` a POSIX-flavoured shell
/// exports) is "absolute" to `std` but resolves against the current drive, so it is not.
pub fn isHomePath(path: []const u8) bool {
    const sep = struct {
        fn is(c: u8) bool {
            return c == '\\' or c == '/';
        }
    }.is;
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and sep(path[2])) return true;
    // `\\server\share[\...]`: both parts named. `\\x` has no share, and `\\?\` / `\\.\` are device
    // namespaces, not a home.
    if (path.len < 5 or !sep(path[0]) or !sep(path[1])) return false;
    const rest = path[2..];
    var it = std.mem.tokenizeAny(u8, rest, "\\/");
    const server = it.next() orelse return false;
    const share = it.next() orelse return false;
    if (std.mem.eql(u8, server, "?") or std.mem.eql(u8, server, ".")) return false;
    return share.len > 0 and !sep(rest[0]);
}

pub fn selfPid() Pid {
    return @intCast(GetCurrentProcessId());
}

/// Windows has no uid. Every process reads as uid 0 here, so the "another uid's process" refusal
/// never fires; `OpenProcess` access rights are what bound a caller (an `AccessDenied` open is
/// reported as that refusal by `proc`).
pub fn selfUid() P.Uid {
    return 0;
}

/// The running executable's path (a plain, freeable slice).
pub fn selfExePath(gpa: Allocator, io: Io) P.SelfExePathError![]u8 {
    const z = std.process.executablePathAlloc(io, gpa) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unexpected,
    };
    defer gpa.free(z);
    return gpa.dupe(u8, z);
}

var self_image: std.atomic.Value(usize) = .init(0);
var pin_attempted: std.atomic.Value(bool) = .init(false);

/// Opens `path`'s file BY FILE ID, share-all (read, write, delete), and returns the handle; null when the
/// file cannot be opened that way. The handle names the FILE, so it keeps naming it after every name it
/// had is replaced or renamed. By id, not by name: a handle opened through a link name makes that link
/// impossible to replace (`MoveFileExW` over it answers `ERROR_ACCESS_DENIED`, measured).
pub fn openByFileId(path: []const u16) ?Handle {
    var wide: [max_wide + 1]u16 = undefined;
    if (path.len > max_wide) return null;
    @memcpy(wide[0..path.len], path);
    wide[path.len] = 0;
    const named = CreateFileW(wide[0..path.len :0].ptr, GENERIC_READ, FILE_SHARE_ALL, null, OPEN_EXISTING, 0, null);
    if (named == windows.INVALID_HANDLE_VALUE) return null;
    defer _ = CloseHandle(named);
    var id: FileIdInfo = undefined;
    if (GetFileInformationByHandleEx(named, FileIdInfoClass, &id, @sizeOf(FileIdInfo)) == 0) return null;
    var desc: FileIdDescriptor = .{ .size = @sizeOf(FileIdDescriptor), .kind = ExtendedFileIdType, .id = id.file_id };
    const h = OpenFileById(named, &desc, GENERIC_READ, FILE_SHARE_ALL, null, 0);
    if (h == windows.INVALID_HANDLE_VALUE) return null;
    return h;
}

/// A fresh read-only handle on the file `pinned` names (`ReOpenFile`: its own file position). The caller closes it.
pub fn reopen(pinned: Handle) error{AccessDenied}!Io.File {
    const h = ReOpenFile(pinned, GENERIC_READ, FILE_SHARE_ALL, 0);
    if (h == windows.INVALID_HANDLE_VALUE) return error.AccessDenied;
    return .{ .handle = h, .flags = .{ .nonblocking = false } };
}

/// Keeps the running image's file open for the life of the process (`openByFileId`). Call it first thing
/// in `main`, before an install can have replaced the image's name: the mapped section's own name goes
/// stale once its link is replaced (measured), so no path names this build afterwards. It tries ONCE.
/// An image on a filesystem that cannot be opened by file id (a `\\wsl.localhost` or SMB share) stays
/// unpinned, and `openSelfImage` then says `FileNotFound` -- the running build is reported unknown, and
/// is never re-pinned later, when whatever has the name may be another build.
pub fn pinSelfImage() void {
    if (pin_attempted.swap(true, .acq_rel)) return;
    var path: [max_wide + 1]u16 = undefined;
    const n = GetModuleFileNameW(null, &path, max_wide);
    if (n == 0 or n >= max_wide) return;
    const h = openByFileId(path[0..n]) orelse return;
    self_image.store(@intFromPtr(h), .release);
}

/// A fresh read-only handle on the file the running image was loaded from, from the handle
/// `pinSelfImage` kept. It never pins: a first call after an install would pin the wrong file. The
/// caller closes it.
pub fn openSelfImage(io: Io) P.OpenSelfImageError!Io.File {
    _ = io;
    const pinned = self_image.load(.acquire);
    if (pinned == 0) return error.FileNotFound;
    return reopen(@ptrFromInt(pinned));
}

/// The environment as a NUL-separated `KEY=VALUE` block. The per-drive working-directory entries
/// (`=C:=C:\...`, keys that begin with `=`) are not variables and are left out.
pub fn environBlock(gpa: Allocator, io: Io) error{OutOfMemory}!?BoundedRead {
    _ = io;
    const blk = GetEnvironmentStringsW() orelse return null;
    defer _ = FreeEnvironmentStringsW(blk);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (blk[i] != 0) {
        const start = i;
        while (blk[i] != 0) i += 1;
        const entry = blk[start..i];
        i += 1;
        if (entry[0] == '=') continue;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(gpa, entry) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer gpa.free(utf8);
        try out.appendSlice(gpa, utf8);
        try out.append(gpa, 0);
    }
    return .{ .bytes = try out.toOwnedSlice(gpa), .truncated = false };
}

// ── the process table ────────────────────────────────────────────────────────────────────────────

fn isInvalid(h: Handle) bool {
    return h == windows.INVALID_HANDLE_VALUE;
}

fn filetimeToU64(ft: FileTime) u64 {
    return (@as(u64, ft.high) << 32) | ft.low;
}

/// The process creation time, 100 ns ticks since 1601: unrepeatable for one pid on one boot, which
/// is all a pid-reuse guard needs.
fn creationTime(h: Handle) ?u64 {
    var c: FileTime = undefined;
    var e: FileTime = undefined;
    var k: FileTime = undefined;
    var u: FileTime = undefined;
    if (GetProcessTimes(h, &c, &e, &k, &u) == 0) return null;
    return filetimeToU64(c);
}

fn openQuery(pid: Pid, extra: DWORD) ?Handle {
    if (pid <= 0) return null;
    return OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE | extra, 0, @intCast(pid));
}

fn findEntry(pid: Pid) ?ProcessEntry {
    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (isInvalid(snap)) return null;
    defer _ = CloseHandle(snap);
    var e: ProcessEntry = undefined;
    e.dwSize = @sizeOf(ProcessEntry);
    if (Process32FirstW(snap, &e) == 0) return null;
    while (true) {
        if (e.th32ProcessID == pid) return e;
        e.dwSize = @sizeOf(ProcessEntry);
        if (Process32NextW(snap, &e) == 0) return null;
    }
}

pub fn identity(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?Identity {
    _ = gpa;
    _ = io;
    const e = findEntry(pid) orelse return null;
    return .{ .ppid = @intCast(e.th32ParentProcessID), .uid = 0 };
}

/// The working set in kilobytes. It needs `PROCESS_VM_READ`, which a protected or elevated process refuses
/// while still granting the limited rights every other read here uses, so it has its own open: its failure
/// costs the resident size and nothing else.
fn workingSetKb(pid: Pid) ?u64 {
    const h = openQuery(pid, PROCESS_VM_READ) orelse return null;
    defer _ = CloseHandle(h);
    var mem: ProcessMemoryCounters = undefined;
    mem.cb = @sizeOf(ProcessMemoryCounters);
    if (K32GetProcessMemoryInfo(h, &mem, @sizeOf(ProcessMemoryCounters)) == 0) return null;
    return mem.WorkingSetSize / 1024;
}

const LiveStats = struct { start_time: u64, rss_kb: ?u64 };

/// What the process behind `h` (opened with the limited rights, `openQuery(pid, 0)`) reports while it is
/// alive. Null once it has exited (an exited process whose handle is still held elsewhere keeps its times;
/// "no such process" is the exited reading, as on Linux where `/proc/<pid>` is gone) or when its creation
/// time cannot be read.
fn liveStats(pid: Pid, h: Handle) ?LiveStats {
    if (WaitForSingleObject(h, 0) != WAIT_TIMEOUT) return null;
    const start = creationTime(h) orelse return null;
    return .{ .start_time = start, .rss_kb = workingSetKb(pid) };
}

pub fn startTime(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?u64 {
    _ = gpa;
    _ = io;
    const h = openQuery(pid, 0) orelse return null;
    defer _ = CloseHandle(h);
    if (WaitForSingleObject(h, 0) != WAIT_TIMEOUT) return null;
    return creationTime(h);
}

/// `state` is `R` for every live process: Windows reports nothing finer. A process that refuses
/// `PROCESS_VM_READ` (a protected one) still has its state and start time; its resident size is null, never
/// an invented one.
pub fn statFields(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?StatFields {
    _ = gpa;
    _ = io;
    const h = openQuery(pid, 0) orelse return null;
    defer _ = CloseHandle(h);
    const live = liveStats(pid, h) orelse return null;
    return .{ .state = 'R', .start_time = live.start_time, .rss_kb = live.rss_kb };
}

pub fn selfAndAncestors(gpa: Allocator, io: Io) error{OutOfMemory}![]Pid {
    var out: std.ArrayList(Pid) = .empty;
    errdefer out.deinit(gpa);
    var pid = selfPid();
    try out.append(gpa, pid);
    // Windows does not reparent an orphan: a recorded parent pid may since have been reused, so a
    // pid already listed ends the walk (the cap bounds a pathological chain the same way).
    while (out.items.len < 256) {
        const id = (try identity(gpa, io, pid)) orelse break;
        if (id.ppid == 0 or id.ppid == pid) break;
        if (std.mem.findScalar(Pid, out.items, id.ppid) != null) break;
        pid = id.ppid;
        try out.append(gpa, pid);
    }
    return out.toOwnedSlice(gpa);
}

fn imagePath(gpa: Allocator, h: Handle) error{OutOfMemory}!?[]u8 {
    var buf: [32768]u16 = undefined;
    var len: DWORD = buf.len;
    if (QueryFullProcessImageNameW(h, 0, &buf, &len) == 0) return null;
    const utf8 = std.unicode.utf16LeToUtf8Alloc(gpa, buf[0..len]) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return utf8;
}

/// One Toolhelp snapshot. A process the caller may not open still appears, with `exe`, `start_time`,
/// `rss_kb` and `state` null. `argv` and `cwd` are read from the target's own memory (`readPebStrings`);
/// where that is refused they are empty and null -- the platform saying "unreadable", the same reading
/// a Linux process of another user gives. `comm` and `name()` are the snapshot's image basename.
pub fn listProcesses(gpa: Allocator, io: Io) P.ListProcessesError![]ProcessInfo {
    _ = io;
    var out: std.ArrayList(ProcessInfo) = .empty;
    errdefer {
        for (out.items) |p| p.deinit(gpa);
        out.deinit(gpa);
    }

    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (isInvalid(snap)) return error.Unexpected;
    defer _ = CloseHandle(snap);
    var e: ProcessEntry = undefined;
    e.dwSize = @sizeOf(ProcessEntry);
    if (Process32FirstW(snap, &e) == 0) return out.toOwnedSlice(gpa);
    while (true) {
        try appendEntry(gpa, &out, &e);
        e.dwSize = @sizeOf(ProcessEntry);
        if (Process32NextW(snap, &e) == 0) break;
    }
    return out.toOwnedSlice(gpa);
}

pub const PebStrings = struct { argv: [][]u8, cwd: ?[]u8 };

fn readRemote(h: Handle, addr: usize, comptime T: type, out: *T) bool {
    return ReadProcessMemory(h, @ptrFromInt(addr), out, @sizeOf(T), null) != 0;
}

/// The wide text a remote `UNICODE_STRING` names, or null when it cannot be read whole.
fn readRemoteString(gpa: Allocator, h: Handle, us: windows.UNICODE_STRING) error{OutOfMemory}!?[]u16 {
    if (us.Length == 0) return try gpa.alloc(u16, 0);
    const buf_addr = @intFromPtr(us.Buffer orelse return null);
    const wide = try gpa.alloc(u16, us.Length / 2);
    errdefer gpa.free(wide);
    var got: usize = 0;
    if (ReadProcessMemory(h, @ptrFromInt(buf_addr), wide.ptr, wide.len * 2, &got) == 0 or got != wide.len * 2) {
        gpa.free(wide);
        return null;
    }
    return wide;
}

/// A process's command line (split into `argv`) and current directory, read from its own memory:
/// `NtQueryInformationProcess(ProcessBasicInformation)` gives the PEB, whose `ProcessParameters`
/// carry both strings, and `ReadProcessMemory` fetches them. It opens the process with
/// `PROCESS_QUERY_INFORMATION | PROCESS_VM_READ`, which a process of another user, a protected or
/// system process, and an elevated process (from a non-elevated caller) refuse: that, a process that
/// exits mid-read, and a 32-bit (WOW64) process -- whose parameters sit behind a 32-bit PEB this
/// reader does not walk -- give empty `argv` and null `cwd`. An allocator failure is the one error.
///
/// `argv` is the command line split by `std.process.Args.Iterator.Windows` (the post-2008 C runtime
/// rules; `CommandLineToArgvW` keeps the pre-2008 ones). `argv[0]` is the text the parent put there,
/// not necessarily a path. `cwd` has its trailing separator trimmed, except for a drive root (`C:\`).
/// Public only so `proc`'s allocation-failure test can sweep it directly.
pub fn readPebStrings(gpa: Allocator, pid: Pid) error{OutOfMemory}!PebStrings {
    const none: PebStrings = .{ .argv = &.{}, .cwd = null };
    if (pid <= 4) return none; // Idle and System have no user-mode PEB
    const h = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, 0, @intCast(pid)) orelse return none;
    defer _ = CloseHandle(h);

    var wow: usize = 0;
    if (windows.ntdll.NtQueryInformationProcess(h, .Wow64Information, &wow, @sizeOf(usize), null) != .SUCCESS or wow != 0) return none;
    var pbi: windows.PROCESS.BASIC_INFORMATION = undefined;
    if (windows.ntdll.NtQueryInformationProcess(h, .BasicInformation, &pbi, @sizeOf(@TypeOf(pbi)), null) != .SUCCESS) return none;

    var params_ptr: usize = 0;
    if (!readRemote(h, @intFromPtr(pbi.PebBaseAddress) + @offsetOf(windows.PEB, "ProcessParameters"), usize, &params_ptr) or params_ptr == 0) return none;
    var cur: windows.CURDIR = undefined;
    var cmd: windows.UNICODE_STRING = undefined;
    if (!readRemote(h, params_ptr + @offsetOf(windows.RTL_USER_PROCESS_PARAMETERS, "CurrentDirectory"), windows.CURDIR, &cur)) return none;
    if (!readRemote(h, params_ptr + @offsetOf(windows.RTL_USER_PROCESS_PARAMETERS, "CommandLine"), windows.UNICODE_STRING, &cmd)) return none;

    const cwd_w = (try readRemoteString(gpa, h, cur.DosPath)) orelse return none;
    defer gpa.free(cwd_w);
    const cmd_w = (try readRemoteString(gpa, h, cmd)) orelse return none;
    defer gpa.free(cmd_w);

    var trimmed: []const u16 = cwd_w;
    if (trimmed.len > 3 and trimmed[trimmed.len - 1] == '\\') trimmed = trimmed[0 .. trimmed.len - 1];
    const cwd = std.unicode.utf16LeToUtf8Alloc(gpa, trimmed) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    errdefer if (cwd) |c| gpa.free(c);

    var argv: std.ArrayList([]u8) = .empty;
    errdefer {
        for (argv.items) |a| gpa.free(a);
        argv.deinit(gpa);
    }
    var it = try std.process.Args.Iterator.Windows.init(gpa, cmd_w);
    defer it.deinit();
    while (it.next()) |arg| {
        const copy = try gpa.dupe(u8, arg);
        errdefer gpa.free(copy);
        try argv.append(gpa, copy);
    }
    return .{ .argv = try argv.toOwnedSlice(gpa), .cwd = cwd };
}

fn appendEntry(gpa: Allocator, out: *std.ArrayList(ProcessInfo), e: *const ProcessEntry) error{OutOfMemory}!void {
    const pid: Pid = @intCast(e.th32ProcessID);
    const name_len = std.mem.findScalar(u16, &e.szExeFile, 0) orelse e.szExeFile.len;
    const comm = std.unicode.utf16LeToUtf8Alloc(gpa, e.szExeFile[0..name_len]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return, // an unconvertible name: skipped, never listed nameless
    };
    errdefer gpa.free(comm);

    var exe: ?[]u8 = null;
    errdefer if (exe) |x| gpa.free(x);
    var start_time: ?u64 = null;
    var rss_kb: ?u64 = null;
    var state: ?u8 = null;
    if (openQuery(pid, 0)) |h| {
        defer _ = CloseHandle(h);
        exe = try imagePath(gpa, h);
        if (liveStats(pid, h)) |live| {
            start_time = live.start_time;
            rss_kb = live.rss_kb;
            state = 'R';
        }
    }

    const peb = try readPebStrings(gpa, pid);
    errdefer {
        for (peb.argv) |a| gpa.free(a);
        gpa.free(peb.argv);
        if (peb.cwd) |c| gpa.free(c);
    }

    try out.append(gpa, .{
        .pid = pid,
        .ppid = @intCast(e.th32ParentProcessID),
        .uid = 0,
        .comm = comm,
        .exe = exe,
        .argv = peb.argv,
        .cwd = peb.cwd,
        .start_time = start_time,
        .rss_kb = rss_kb,
        .state = state,
    });
}

// ── process handles ──────────────────────────────────────────────────────────────────────────────

/// A handle with the rights `use` needs: `.wait` asks only for `SYNCHRONIZE` and
/// `PROCESS_QUERY_LIMITED_INFORMATION`, which an elevated process still grants a non-elevated caller
/// (Linux's pidfd_open needs no rights, so a wait on a process of any user works there); `.signal` adds
/// `PROCESS_TERMINATE`. `AccessDenied` is a process this user may not terminate, asked for with `.signal`;
/// `NoSuchProcess` is Windows' `ERROR_INVALID_PARAMETER` for a pid that names nothing.
pub fn openHandle(pid: Pid, use: P.HandleUse) OpenError!Handle {
    if (pid <= 0) return error.InvalidPid;
    const access = SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | switch (use) {
        .wait => 0,
        .signal => PROCESS_TERMINATE,
    };
    return OpenProcess(access, 0, @intCast(pid)) orelse switch (GetLastError()) {
        ERROR_INVALID_PARAMETER => error.NoSuchProcess,
        ERROR_ACCESS_DENIED => error.AccessDenied,
        else => error.Unexpected,
    };
}

pub fn closeHandle(h: Handle) void {
    _ = CloseHandle(h);
}

/// Marks each handle whose process has exited. Up to 64 wait in one kernel call (the most
/// `WaitForMultipleObjects` takes); a larger set, up to `P.max_wait_handles`, is probed every 10 ms.
pub fn waitHandles(io: Io, handles: []const Handle, ready: []bool, timeout: Io.Timeout) P.WaitError!usize {
    std.debug.assert(handles.len == ready.len);
    if (handles.len > P.max_wait_handles) return error.SystemResources;
    const deadline = timeout.toDeadline(io);
    while (true) {
        const ms = P.timeoutMs(io, deadline);
        if (handles.len > 0 and handles.len <= max_kernel_wait) {
            const wait_ms: DWORD = if (ms < 0) INFINITE else @intCast(ms);
            const r = WaitForMultipleObjects(@intCast(handles.len), handles.ptr, 0, wait_ms);
            if (r == WAIT_FAILED) return error.Unexpected;
            return probe(handles, ready);
        }
        const n = probe(handles, ready);
        if (n > 0 or ms == 0) return n;
        const nap: i64 = if (ms < 0) 10 else @min(@as(i64, ms), 10);
        Io.sleep(io, .fromMilliseconds(nap), .awake) catch {};
    }
}

fn probe(handles: []const Handle, ready: []bool) usize {
    var n: usize = 0;
    for (handles, ready) |h, *r| {
        r.* = WaitForSingleObject(h, 0) == WAIT_OBJECT_0;
        if (r.*) n += 1;
    }
    return n;
}

/// Every signal terminates (`TerminateProcess`, exit code 1): Windows has no way to ask an arbitrary
/// process to stop politely. `TerminateProcess` on an already-exited process fails with access
/// denied, so exit is checked first and reported as `.gone`.
pub fn signal(h: Handle, s: Signal) ?P.SignalError {
    _ = s;
    if (WaitForSingleObject(h, 0) == WAIT_OBJECT_0) return .gone;
    if (TerminateProcess(h, 1) != 0) return null;
    return switch (GetLastError()) {
        ERROR_ACCESS_DENIED => .access_denied,
        ERROR_INVALID_PARAMETER => .invalid,
        else => .other,
    };
}

/// The whole job the handle's process leads when one exists (`TerminateJobObject`, found by the leader's
/// pid in this process's registry or, from another process, by the job's name); otherwise the leader
/// alone. A leader that has already exited is `.gone`, as on Linux: the handle's pid no longer names a
/// group leader, and its descendants are reached through `killGroup` while the registry still knows the
/// job.
pub fn signalGroup(h: Handle, s: Signal) ?P.SignalError {
    if (WaitForSingleObject(h, 0) == WAIT_OBJECT_0) return .gone;
    const pid: Pid = @intCast(GetProcessId(h));
    if (withJob(pid, h, bool, {}, terminateJob)) |ok| {
        if (ok) return null;
        return switch (GetLastError()) {
            ERROR_ACCESS_DENIED => .access_denied,
            else => .other,
        };
    }
    return signal(h, s);
}

// ── a child this process spawned ─────────────────────────────────────────────────────────────────

/// `std.process.Child.id` is already the process handle on Windows; this is its pid. Pure: the child's
/// group is formed by `formGroup` (`platform.spawnGroupLeader`), never by asking for its pid or a
/// handle, so a plain `proc.spawn` child leads nothing.
pub fn childPid(id: std.process.Child.Id) Pid {
    return @intCast(GetProcessId(id));
}

/// The group `spawnGroupLeader` forms right after the spawn: a Job Object is created and the child
/// assigned to it, so `killGroup`, `terminateGroup`, `groupAlive` and `ownGroupIs` mean the same here as
/// `kill(-pgid)` does on Linux -- the leader and every process it spawns from then on, however deep.
/// Returns the leader's pid whether or not a job could be formed.
///
/// **The race.** `std.process.spawn` does not start the child suspended, so the child runs from the
/// moment `CreateProcess` returns until `AssignProcessToJobObject` lands. A grandchild it spawns inside
/// that window is outside the job and a group kill does not reach it. The window is one kernel call
/// after the spawn returns (tens of microseconds); a child needs its own image loaded and initialised
/// before it can spawn anything, which takes milliseconds, and the group-kill test below
/// (`cmd.exe /c ping`) puts the grandchild in the job on every run. The race is real, not closed: a
/// child that forks in its very first instructions can escape.
///
/// A job that cannot be formed (the registry is full of live groups, or the child already sits in a job
/// that does not allow nesting, which is every job on Windows 7) leaves the child leading nothing: group
/// operations then reach the leader alone, as on every Windows build before this one.
pub fn formGroup(id: std.process.Child.Id) Pid {
    ensureJob(id);
    return @intCast(GetProcessId(id));
}

/// The child's own handle, as is: opening it forms nothing.
pub fn openChildHandle(id: std.process.Child.Id) OpenError!Handle {
    return id;
}

/// The child's own handle is owned by `std.process.Child` and closed by its `wait`/`kill`. The job
/// handle is not this handle: it lives in the registry (below) for the group's whole life, because
/// `groupAlive` and `killGroup` are asked by pid AFTER the leader is reaped, when no handle to it
/// remains.
pub fn closeChildHandle(h: Handle) void {
    _ = h;
}

// The job registry: (pid, creation time) of the group leader -> its Job Object handle. A Job Object
// lives while any handle to it or any member process exists, so holding the handle here is what lets a
// group be asked about after its leader is gone. No `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`: closing a
// handle never kills anything, which keeps a detached run alive past the server that started it, as a
// Linux group is.
//
// Windows reuses a pid as soon as every handle to its process is closed, so a pid alone does not name
// one group. An entry is therefore keyed by the leader's pid AND creation time (as the job's name is),
// and a lookup that can see the process now holding the pid (a handle the caller has, else one opened
// by pid) accepts only the entry of that very process, confirmed by `IsProcessInJob`. A lookup whose
// pid whose holder owns no entry (the leader is reaped, the pid free or taken by a stranger) is a
// group whose leader is gone and reaches the newest entry for the pid, never the stranger. (A new child
// of ours that takes the pid has its own newer entry, so an older group of that pid is then unreachable
// by pid.)
// Entries whose job has emptied (the leader is a member, so empty means the leader is gone too) are
// dropped each time a group is formed, so a long-running server holds no entry for a finished child.

const max_jobs = 64;
const JobEntry = struct { pid: Pid, start: ?u64, job: Handle, seq: u64 };
var jobs: [max_jobs]?JobEntry = @splat(null);
var jobs_seq: u64 = 0;
var jobs_lock: std.atomic.Mutex = .unlocked;

fn lockJobs() void {
    while (!jobs_lock.tryLock()) std.Thread.yield() catch {};
}

fn unlockJobs() void {
    jobs_lock.unlock();
}

fn activeProcesses(job: Handle) ?DWORD {
    var info: JobBasicAccounting = undefined;
    if (QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &info, @sizeOf(JobBasicAccounting), null) == 0) return null;
    return info.ActiveProcesses;
}

const JobObjectBasicProcessIdList: c_int = 3;

/// The pids in `job` right now (`JobObjectBasicProcessIdList`), caller-owned; null when the query
/// fails, which is "cannot say", never "empty". The list is a header of two counts and then one
/// pointer-sized id each. A buffer too small fails with `ERROR_MORE_DATA`, and one that succeeds can
/// still hold fewer ids than were assigned (a process joined between sizing and reading), so either
/// repeats the call with room for the larger count.
fn jobProcessIds(gpa: Allocator, job: Handle) error{OutOfMemory}!?[]Pid {
    const max_ids: usize = 1 << 20;
    var cap: usize = 64;
    while (true) {
        const words = try gpa.alloc(usize, 1 + cap); // [assigned: DWORD, in_list: DWORD] is one word, then ids
        defer gpa.free(words);
        if (QueryInformationJobObject(job, JobObjectBasicProcessIdList, words.ptr, @intCast(words.len * @sizeOf(usize)), null) == 0) {
            if (GetLastError() != ERROR_MORE_DATA or cap >= max_ids) return null;
            cap *= 2;
            continue;
        }
        const header: *const [2]DWORD = @ptrCast(words.ptr);
        if (header[0] > header[1] and cap < max_ids) {
            cap = @min(max_ids, @max(cap * 2, @as(usize, header[0]) + 16));
            continue;
        }
        const n = @min(header[1], cap);
        const out = try gpa.alloc(Pid, n);
        for (out, words[1..][0..n]) |*o, w| o.* = @intCast(w);
        return out;
    }
}

fn processInJob(process: Handle, job: Handle) bool {
    var inside: BOOL = 0;
    return IsProcessInJob(process, job, &inside) != 0 and inside != 0;
}

/// Whether the entry is the group `process` leads: the same creation time (when both are known) and
/// `process` is in the entry's job.
fn entryIsGroupOf(e: JobEntry, process: Handle) bool {
    if (e.start) |s| if (creationTime(process)) |t| if (s != t) return false;
    return processInJob(process, e.job);
}

/// The job of the group whose leader `pid` names. `live` is a handle to the process now holding `pid`
/// when the caller has one; without it, one is opened by pid. With a live process only its own entry
/// qualifies; with none, the newest entry for the pid. Caller holds the lock.
fn findJob(pid: Pid, live: ?Handle) ?Handle {
    var opened: ?Handle = null;
    defer if (opened) |o| {
        _ = CloseHandle(o);
    };
    var process = live;
    if (process == null) {
        opened = openQuery(pid, 0);
        process = opened;
    }
    var best: ?JobEntry = null;
    for (jobs) |slot| if (slot) |e| {
        if (e.pid != pid) continue;
        if (process) |p| {
            if (!entryIsGroupOf(e, p)) continue;
        }
        if (best == null or e.seq > best.?.seq) best = e;
    };
    // A pid looked up with no handle from the caller, whose current holder owns no entry, names a
    // group whose leader is gone and whose pid was reused (by anyone) since: every entry here holds only
    // our own descendants, so the newest entry for the pid is that group. A holder that is our own newer
    // child has its own, newer entry, matched above.
    if (best == null and live == null) {
        for (jobs) |slot| if (slot) |e| {
            if (e.pid == pid and (best == null or e.seq > best.?.seq)) best = e;
        };
    }
    return if (best) |e| e.job else null;
}

fn freeJobSlot() ?usize {
    for (jobs, 0..) |slot, i| if (slot == null) return i;
    return null;
}

fn pruneEmptyJobs() void {
    for (&jobs) |*slot| if (slot.*) |e| {
        if ((activeProcesses(e.job) orelse 1) == 0) {
            _ = CloseHandle(e.job);
            slot.* = null;
        }
    };
}

/// The job's name, unique to one process for the whole boot: pid AND creation time, so a reused pid
/// never names an earlier process's job. It is what lets another process (the server cancelling a run
/// the shim started) reach the group; null when the creation time could not be read (the job is then
/// reachable only from this process's registry).
fn jobName(buf: *[96]u16, process: Handle) ?[:0]const u16 {
    var text: [80]u8 = undefined;
    const t = creationTime(process) orelse return null;
    const s = std.fmt.bufPrint(&text, "workbench-job-{d}-{x}", .{ GetProcessId(process), t }) catch return null;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], s) catch return null;
    buf[n] = 0;
    return buf[0..n :0];
}

fn ensureJob(id: Handle) void {
    const pid: Pid = @intCast(GetProcessId(id));
    lockJobs();
    defer unlockJobs();
    if (findJob(pid, id) != null) return; // already this child's group
    pruneEmptyJobs();
    const slot = freeJobSlot() orelse return;
    var name_buf: [96]u16 = undefined;
    const name = jobName(&name_buf, id);
    const job = CreateJobObjectW(null, if (name) |n| n.ptr else null) orelse return;
    // A named job that already existed is not ours: its name carries this process's pid and creation
    // time, so only a process that computed the name in advance could have made it. `CreateJobObjectW`
    // then returns a handle to THAT job (`ERROR_ALREADY_EXISTS`); adopting it would put the child in
    // a job someone else can terminate, so the child leads no group instead. `GetLastError` is read
    // before any other call can overwrite it.
    if (name != null and GetLastError() == ERROR_ALREADY_EXISTS) {
        _ = CloseHandle(job);
        return;
    }
    if (AssignProcessToJobObject(job, id) == 0) {
        _ = CloseHandle(job);
        return;
    }
    jobs_seq += 1;
    jobs[slot] = .{ .pid = pid, .start = creationTime(id), .job = job, .seq = jobs_seq };
}

/// Runs `f` on the job the leader `pid` leads: from this process's registry, else (the leader is a
/// live process another process started) the named job its pid and creation time spell. `live` is a
/// handle to the leader when the caller has one (see `findJob`). Null when there is none. The registry
/// lock is held across `f`, so a handle cannot be closed under it.
fn withJob(pid: Pid, live: ?Handle, comptime T: type, ctx: anytype, comptime f: fn (@TypeOf(ctx), Handle) T) ?T {
    lockJobs();
    if (findJob(pid, live)) |j| {
        defer unlockJobs();
        return f(ctx, j);
    }
    unlockJobs();
    var opened: ?Handle = null;
    defer if (opened) |o| {
        _ = CloseHandle(o);
    };
    const ph = live orelse blk: {
        opened = openQuery(pid, 0) orelse return null;
        break :blk opened.?;
    };
    if (WaitForSingleObject(ph, 0) != WAIT_TIMEOUT) return null;
    var name_buf: [96]u16 = undefined;
    const name = jobName(&name_buf, ph) orelse return null;
    const j = OpenJobObjectW(JOB_OBJECT_TERMINATE | JOB_OBJECT_QUERY, 0, name.ptr) orelse return null;
    defer _ = CloseHandle(j);
    return f(ctx, j);
}

fn terminateJob(_: void, job: Handle) bool {
    return TerminateJobObject(job, 1) != 0;
}

fn jobHasProcesses(_: void, job: Handle) bool {
    return (activeProcesses(job) orelse 0) > 0;
}

fn selfInJob(_: void, job: Handle) bool {
    return processInJob(windows.GetCurrentProcess(), job);
}

/// The processes still alive in the group the leader `pgid` leads, and no others: a same-named process
/// that was never in the job is not listed. A job that is seen and holds nothing is an empty list.
/// Null means "cannot say" and the caller must not read it as empty: the query failed, or the leader
/// leads no job (none could be formed, the name collided, or the emptied job was dropped from the
/// registry by a later group's formation and the leader is reaped). Askable after the leader is
/// reaped, like `groupAlive`.
pub fn groupMembers(gpa: Allocator, leader: GroupLeader) error{OutOfMemory}!?[]Pid {
    const Ctx = struct {
        gpa: Allocator,
        fn f(self: @This(), job: Handle) ?[]Pid {
            return jobProcessIds(self.gpa, job) catch null;
        }
    };
    return withJob(leader.pid(), null, ?[]Pid, Ctx{ .gpa = gpa }, Ctx.f) orelse null;
}

/// Terminates every process in the group the leader `pgid` leads. The leader may already be reaped
/// (its pid then names whatever was issued it since), so a pid with no job is never killed by pid:
/// that would be a stranger. `killGroupOfChild` is the form that falls back to the leader.
pub fn killGroup(leader: GroupLeader) void {
    _ = withJob(leader.pid(), null, bool, {}, terminateJob);
}

fn noopApc(_: ?*anyopaque, _: *windows.IO_STATUS_BLOCK, _: windows.ULONG) callconv(.winapi) void {}

/// `std.Io.Batch.cancel` opens with an alertable sleep with no timeout (Threaded.zig `batchCancel`,
/// `waitForApcOrAlert`) that only an APC ends, and a pending pipe read posts its APC only when data
/// arrives or every writer closes. An APC queued to this thread first is delivered by that very sleep, so
/// the cancel proceeds at once. Call only with a pending operation in the batch.
pub fn wakeBatchCancel() void {
    _ = windows.ntdll.NtQueueApcThread(windows.GetCurrentThread(), &noopApc, null, null, null);
}

/// Windows has no polite stop for a process, so the group is terminated: `killGroup`.
pub fn terminateGroup(leader: GroupLeader) void {
    killGroup(leader);
}

/// Whether the job still has an active process. True while the leader runs, as on Linux; the callers
/// ask after the leader is reaped, to learn whether anything it spawned is left.
pub fn groupAlive(leader: GroupLeader) bool {
    return withJob(leader.pid(), null, bool, {}, jobHasProcesses) orelse false;
}

/// `killGroup` for a child the caller has not reaped, so its pid still names it: a child that leads
/// no job (none could be formed) is killed alone.
pub fn killGroupOfChild(leader: GroupLeader) void {
    if (withJob(leader.pid(), null, bool, {}, terminateJob) != null) return;
    const h = openHandle(leader.pid(), .signal) catch return;
    defer closeHandle(h);
    _ = signal(h, .kill);
}

/// Whether this process is itself a member of the group the leader `pgid` leads.
pub fn ownGroupIs(pgid: Pid) bool {
    return withJob(pgid, null, bool, {}, selfInJob) orelse false;
}

// ── sockets ──────────────────────────────────────────────────────────────────────────────────────

/// std's `Socket.receiveTimeout` is a timed batch operation, and its Windows backend answers every
/// timed `net_receive` with `ConcurrencyUnavailable` (Threaded.zig: "TODO integrate with overlapped
/// I/O"): the read never starts, so a timed read through std never delivers. `SO_RCVTIMEO` is not
/// involved, and neither are Winsock calls: std's socket is a bare `\Device\Afd` endpoint that
/// `ws2_32` rejects (`WSAENOTSOCK`, measured). The bound is therefore the AFD poll std itself
/// would issue, `IOCTL_AFD_POLL` with the kernel's own timeout, followed by a stream `net_read`
/// that finds the data already there.
pub fn socketReadTimeout(io: Io, socket: *const Io.net.Socket, buf: []u8, timeout: Io.Timeout) error{Canceled}!P.SocketRead {
    const ms = P.timeoutMs(io, timeout.toDeadline(io));
    const event = CreateEventW(null, 0, 0, null) orelse return .{ .failed = error.SystemResources };
    defer _ = CloseHandle(event);
    var info = AfdPollInfo{
        // Negative is relative, in 100 ns; the maximum is "never".
        .timeout = if (ms < 0) std.math.maxInt(i64) else -@as(i64, ms) * 10_000,
        .handle_count = 1,
        .exclusive = 0,
        .handle = .{ .handle = socket.handle, .events = AFD_POLL_READABLE, .status = 0 },
    };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const rc = windows.ntdll.NtDeviceIoControlFile(socket.handle, event, null, null, &iosb, windows.IOCTL.AFD.POLL, &info, @sizeOf(AfdPollInfo), &info, @sizeOf(AfdPollInfo));
    if (rc == .PENDING) {
        // The kernel completes the poll at its own timeout, so this wait is bounded by `ms`.
        if (WaitForSingleObject(event, INFINITE) != WAIT_OBJECT_0) return .{ .failed = error.Unexpected };
    } else if (rc != .SUCCESS) return .{ .failed = error.Unexpected };
    // The kernel's own timeout completes the poll with STATUS_TIMEOUT or with no handle ready.
    if (iosb.u.Status == .TIMEOUT) return .timed_out;
    if (iosb.u.Status != .SUCCESS) return .{ .failed = error.Unexpected };
    if (info.handle_count == 0 or info.handle.events == 0) return .timed_out;
    // Data first: a peer that sent and then closed reports both, and the data is still to be read.
    if (info.handle.events & AFD_POLL_RECEIVE == 0) return .closed;
    // The data is already there, so this read returns at once. (`Socket.receive` is the datagram
    // call and answers a stream socket `INVALID_PARAMETER`; `net_read` is the stream one.)
    var bufs = [1][]u8{buf};
    const res = io.operate(.{ .net_read = .{ .socket_handle = socket.handle, .data = &bufs } }) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
    };
    const got = res.net_read catch |e| switch (e) {
        error.ConnectionResetByPeer => return .closed,
        error.SystemResources => return .{ .failed = error.SystemResources },
        error.SocketUnconnected => return .{ .failed = error.SocketUnconnected },
        else => return .{ .failed = error.Unexpected },
    };
    if (got.data_len == 0) return .closed;
    return .{ .data = got.data_len };
}

// ── files ────────────────────────────────────────────────────────────────────────────────────────

pub fn readPositional(io: Io, file: Io.File, buf: []u8, offset: u64) P.ReadAtError!usize {
    return file.readPositional(io, &.{buf}, offset) catch |e| switch (e) {
        error.Canceled => error.Canceled,
        else => error.ReadFailed,
    };
}

/// A directory cannot be opened for a flush through `Io.Dir` on Windows; `rename` below writes
/// through instead (`MOVEFILE_WRITE_THROUGH`), which is what makes the rename durable.
pub fn syncDir(io: Io, dir_path: []const u8) void {
    _ = io;
    _ = dir_path;
}

/// The name an exchange parks `a`'s file under while `b`'s file takes `a`'s name.
fn exchangeTempPath(gpa: Allocator, b: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(gpa, u8, &.{ b, P.exchange_parked_suffix });
}

/// Windows has no atomic exchange of two paths (NTFS has no `RENAME_EXCHANGE`), and it cannot replace
/// or delete the file of a running image, only rename it or unlink one of several names. So the
/// exchange is the strongest sequence those allow, three renames:
///
///   1. `a` is hard-linked to `b ++ ".exchange"` (`a`'s file now has two names);
///   2. `b` is renamed over `a` -- allowed even when `a`'s file is a running image, because that file
///      keeps its other name; `b`'s file is allowed to be one too (a running image can be renamed);
///   3. `b ++ ".exchange"` is renamed to `b`.
///
/// What is atomic: each step. What is not: the whole. `a` exists at every instant, so a name every
/// caller starts a program through never vanishes, and no file is ever lost; but between steps 2 and
/// 3 `b` is ABSENT and its former content is held under `b ++ ".exchange"`. A crash there is finished
/// by `recoverExchange`. `ExchangeUnsupported` when the filesystem has no hard links (a
/// `\\wsl.localhost` share, FAT): nothing was changed.
pub fn renameExchange(gpa: Allocator, a: []const u8, b: []const u8) P.ExchangeError!void {
    return exchangeSteps(gpa, a, b, 3);
}

/// `renameExchange` stopped after `last_step` (1 to 3): the file system exactly as a crash after that
/// step leaves it. Production passes 3.
pub fn exchangeSteps(gpa: Allocator, a: []const u8, b: []const u8, last_step: u8) P.ExchangeError!void {
    const tmp = try exchangeTempPath(gpa, b);
    defer gpa.free(tmp);
    // `b` missing is the state an earlier exchange crashed in (`recoverExchange` finishes it); a
    // second exchange on top would lose nothing but would not mean what the caller asked.
    if (!pathExists(b)) return error.FileNotFound;
    // Left by a crash after step 1: a second name of `a`'s file, so removing it loses nothing.
    deleteName(tmp);
    hardLink(a, tmp) catch |e| return switch (e) {
        error.HardLinksUnsupported => error.ExchangeUnsupported,
        error.SourceNotFound => error.FileNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.NameTooLong => error.NameTooLong,
        error.NotDir => error.NotDir,
        else => error.Unexpected,
    };
    if (last_step == 1) return;
    rename(b, a, false) catch |e| {
        deleteName(tmp);
        return switch (e) {
            error.SourceNotFound => error.FileNotFound,
            error.AccessDenied, error.PermissionDenied => error.AccessDenied,
            error.NameTooLong => error.NameTooLong,
            error.NotDir => error.NotDir,
            else => error.Unexpected,
        };
    };
    if (last_step == 2) return;
    rename(tmp, b, true) catch return error.Unexpected;
}

/// Finishes an exchange of `a` and `b` that a crash left between steps 2 and 3: `b` absent and its
/// content parked at `b ++ ".exchange"`, which is renamed to `b`. When `b` exists the parked name is only
/// an extra name for `a`'s file (a crash after step 1, or one finished since), and is deleted, so an old
/// leftover is never taken for a parked build later when `b` is absent for another reason. Nothing to do
/// when no parked file exists. A parked file that cannot be moved or deleted is `ExchangeNotRecovered`,
/// which the caller reports with the parked name.
pub fn recoverExchange(gpa: Allocator, a: []const u8, b: []const u8) P.ExchangeError!void {
    _ = a;
    const tmp = try exchangeTempPath(gpa, b);
    defer gpa.free(tmp);
    rename(tmp, b, true) catch |e| switch (e) {
        error.SourceNotFound => {},
        error.PathAlreadyExists => {
            deleteName(tmp);
            if (pathExists(tmp)) return error.ExchangeNotRecovered;
        },
        else => return error.ExchangeNotRecovered,
    };
}

const max_wide = 32767;

const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFFFFFF;
extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) DWORD;
extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, size: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn ReOpenFile(original: Handle, access: DWORD, share: DWORD, flags: DWORD) callconv(.winapi) Handle;
const GENERIC_READ: DWORD = 0x80000000;
const FileIdInfoClass: c_int = 18;
const ExtendedFileIdType: DWORD = 2;
const FileIdInfo = extern struct { volume_serial: u64, file_id: [16]u8 };
const FileIdDescriptor = extern struct { size: DWORD, kind: DWORD, id: [16]u8 };
extern "kernel32" fn GetFileInformationByHandleEx(h: Handle, class: c_int, info: *anyopaque, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn OpenFileById(hint: Handle, desc: *const FileIdDescriptor, access: DWORD, share: DWORD, attrs: ?*anyopaque, flags: DWORD) callconv(.winapi) Handle;
extern "kernel32" fn DeleteFileW(name: [*:0]const u16) callconv(.winapi) BOOL;

/// `path` as the NUL-terminated UTF-16 a kernel32 call takes, in `buf`; null when it has no such form: more
/// than `max_wide` bytes (a path that long cannot name anything and would overrun `buf`) or not valid
/// UTF-8. The one conversion every path-taking call here goes through.
fn widePathZ(buf: *[max_wide + 1]u16, path: []const u8) ?[:0]const u16 {
    if (path.len > max_wide) return null;
    const n = std.unicode.utf8ToUtf16Le(buf[0..max_wide], path) catch return null;
    buf[n] = 0;
    return buf[0..n :0];
}

fn pathExists(path: []const u8) bool {
    var buf: [max_wide + 1]u16 = undefined;
    const wide = widePathZ(&buf, path) orelse return false;
    return GetFileAttributesW(wide.ptr) != INVALID_FILE_ATTRIBUTES;
}

/// Unlinks one name; a failure (an absent name, the last name of a running image) is not reported.
fn deleteName(path: []const u8) void {
    var buf: [max_wide + 1]u16 = undefined;
    const wide = widePathZ(&buf, path) orelse return;
    _ = DeleteFileW(wide.ptr);
}

/// `MoveFileExW`. Without `MOVEFILE_REPLACE_EXISTING` it fails when `to_abs` exists, which is the
/// atomic no-replace the caller asked for (`noreplace`); with it, an existing FILE is replaced.
pub fn rename(from_abs: []const u8, to_abs: []const u8, noreplace: bool) P.RenameError!void {
    if (from_abs.len > max_wide or to_abs.len > max_wide) return error.NameTooLong;
    var from_buf: [max_wide + 1]u16 = undefined;
    var to_buf: [max_wide + 1]u16 = undefined;
    const from = widePathZ(&from_buf, from_abs) orelse return error.Unexpected;
    const to = widePathZ(&to_buf, to_abs) orelse return error.Unexpected;
    const flags: DWORD = MOVEFILE_WRITE_THROUGH | (if (noreplace) @as(DWORD, 0) else MOVEFILE_REPLACE_EXISTING);
    if (MoveFileExW(from.ptr, to.ptr, flags) != 0) return;
    return switch (GetLastError()) {
        ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => error.SourceNotFound,
        ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS => error.PathAlreadyExists,
        ERROR_NOT_SAME_DEVICE => error.RenameAcrossMountPoints,
        ERROR_DIR_NOT_EMPTY => error.DirNotEmpty,
        ERROR_ACCESS_DENIED => error.AccessDenied,
        ERROR_SHARING_VIOLATION => error.FileBusy,
        ERROR_WRITE_PROTECT => error.ReadOnlyFileSystem,
        ERROR_FILENAME_EXCED_RANGE => error.NameTooLong,
        ERROR_DISK_FULL => error.NoSpaceLeft,
        ERROR_DIRECTORY => error.NotDir,
        else => error.Unexpected,
    };
}

/// `CreateHardLinkW`. A filesystem with no hard links (a `\\wsl.localhost` share answers
/// `ERROR_INVALID_FUNCTION`, FAT `ERROR_NOT_SUPPORTED`) is refused as `HardLinksUnsupported`.
pub fn hardLink(existing_abs: []const u8, new_abs: []const u8) P.HardLinkError!void {
    if (existing_abs.len > max_wide or new_abs.len > max_wide) return error.NameTooLong;
    var old_buf: [max_wide + 1]u16 = undefined;
    var new_buf: [max_wide + 1]u16 = undefined;
    const old = widePathZ(&old_buf, existing_abs) orelse return error.Unexpected;
    const new = widePathZ(&new_buf, new_abs) orelse return error.Unexpected;
    if (CreateHardLinkW(new.ptr, old.ptr, null) != 0) return;
    return switch (GetLastError()) {
        ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => error.SourceNotFound,
        ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS => error.PathAlreadyExists,
        ERROR_NOT_SAME_DEVICE => error.LinkAcrossMountPoints,
        ERROR_ACCESS_DENIED => error.AccessDenied,
        ERROR_WRITE_PROTECT => error.ReadOnlyFileSystem,
        ERROR_INVALID_FUNCTION, ERROR_NOT_SUPPORTED, ERROR_TOO_MANY_LINKS => error.HardLinksUnsupported,
        ERROR_FILENAME_EXCED_RANGE => error.NameTooLong,
        ERROR_DISK_FULL => error.NoSpaceLeft,
        ERROR_DIRECTORY => error.NotDir,
        else => error.Unexpected,
    };
}

pub fn fsStats(gpa: Allocator, path: []const u8) P.FsStatsError!P.FsStats {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return error.InvalidUtf8,
    };
    defer gpa.free(wide);
    var available: u64 = undefined;
    var total: u64 = undefined;
    var free: u64 = undefined;
    if (GetDiskFreeSpaceExW(wide.ptr, &available, &total, &free) == 0) return switch (GetLastError()) {
        ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND, ERROR_INVALID_NAME, ERROR_BAD_NETPATH => error.FileNotFound,
        ERROR_ACCESS_DENIED => error.AccessDenied,
        ERROR_DIRECTORY => error.NotDir,
        ERROR_FILENAME_EXCED_RANGE, ERROR_BUFFER_OVERFLOW => error.NameTooLong,
        else => error.Unexpected,
    };
    return .{ .total = total, .free = free, .available = available };
}

pub fn fileId(st: Io.File.Stat) u64 {
    const v: i64 = @intCast(st.inode);
    return @bitCast(v);
}

// ── host status ──────────────────────────────────────────────────────────────────────────────────

/// Windows has no load average; the caller reports it absent.
pub fn loadAverage(gpa: Allocator, io: Io) P.HostReadError!?P.Load {
    _ = gpa;
    _ = io;
    return null;
}

pub fn uptimeSeconds(gpa: Allocator, io: Io) P.HostReadError!f64 {
    _ = gpa;
    _ = io;
    return @as(f64, @floatFromInt(GetTickCount64())) / 1000.0;
}

/// Swap is the page file beyond physical memory (`ullTotalPageFile` is the commit limit, which
/// includes RAM).
pub fn memInfo(gpa: Allocator, io: Io) P.HostReadError!P.Meminfo {
    _ = gpa;
    _ = io;
    var st: MemoryStatusEx = undefined;
    st.dwLength = @sizeOf(MemoryStatusEx);
    if (GlobalMemoryStatusEx(&st) == 0) return error.ReadFailed;
    const swap = P.swapFromCommit(st.ullTotalPageFile, st.ullAvailPageFile, st.ullTotalPhys, st.ullAvailPhys);
    return .{
        .mem_total = st.ullTotalPhys,
        .mem_available = st.ullAvailPhys,
        .swap_total = swap.total,
        .swap_used = swap.used,
    };
}

// ── Windows-exe interop ──────────────────────────────────────────────────────────────────────────

/// A native Windows host's paths are already Windows paths. Never fails with
/// `error.PathTranslationFailed`, but names it: the error set is part of the one interface
/// (`platform.zig`), and `exe_run` handles that error by name on every platform.
pub fn translateWindowsPath(gpa: Allocator, io: Io, abs_path: []const u8) P.TranslateError![]u8 {
    _ = io;
    return gpa.dupe(u8, abs_path);
}

extern "advapi32" fn OpenProcessToken(process: Handle, access: DWORD, token: *Handle) callconv(.winapi) BOOL;
extern "userenv" fn CreateEnvironmentBlock(block: *?*anyopaque, token: ?Handle, inherit: BOOL) callconv(.winapi) BOOL;
extern "userenv" fn DestroyEnvironmentBlock(block: *anyopaque) callconv(.winapi) BOOL;

const TOKEN_QUERY: DWORD = 0x0008;
const TOKEN_DUPLICATE: DWORD = 0x0002;

/// Fills `map` with this user's DEFAULT environment block (`CreateEnvironmentBlock` for the process
/// token, `bInherit` false): SystemRoot, windir, Path, TEMP, USERPROFILE, ... -- what a freshly
/// logged-on user's program starts with, and what WSL interop supplies on a WSL host. NOT this
/// process's own environment, which can carry a parent's tokens. Keys are matched case-insensitively
/// by the map, so a caller's `put` afterwards overrides. A failure to read the block is an error:
/// a child silently started without SystemRoot is the failure this exists to prevent.
pub fn seedUserEnvironment(map: *std.process.Environ.Map) error{ OutOfMemory, UserEnvironmentUnavailable }!void {
    var token: Handle = undefined;
    if (OpenProcessToken(windows.GetCurrentProcess(), TOKEN_QUERY | TOKEN_DUPLICATE, &token) == 0) return error.UserEnvironmentUnavailable;
    defer _ = CloseHandle(token);
    var block: ?*anyopaque = null;
    if (CreateEnvironmentBlock(&block, token, 0) == 0 or block == null) return error.UserEnvironmentUnavailable;
    defer _ = DestroyEnvironmentBlock(block.?);
    try map.putWindowsBlock(.{ .ptr = @ptrCast(@alignCast(block.?)) });
}

/// A native Windows host passes the environment to its child directly; no variable carries it.
pub fn crossingEnv(gpa: Allocator, keys: []const []const u8) error{OutOfMemory}!?[]u8 {
    _ = gpa;
    _ = keys;
    return null;
}

// ── file watching ────────────────────────────────────────────────────────────────────────────────

const FILE_LIST_DIRECTORY: DWORD = 0x0001;
const FILE_SHARE_ALL: DWORD = 0x7; // read | write | delete: watching never blocks anyone else
const OPEN_EXISTING: DWORD = 3;
const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x02000000;
const FILE_FLAG_OVERLAPPED: DWORD = 0x40000000;
const FILE_NOTIFY_CHANGE_FILE_NAME: DWORD = 0x1;
const FILE_NOTIFY_CHANGE_DIR_NAME: DWORD = 0x2;
const FILE_NOTIFY_CHANGE_SIZE: DWORD = 0x8;
const FILE_NOTIFY_CHANGE_LAST_WRITE: DWORD = 0x10;
const ERROR_IO_INCOMPLETE: DWORD = 996;

const Overlapped = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: DWORD = 0,
    OffsetHigh: DWORD = 0,
    hEvent: ?Handle = null,
};

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, attrs: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn ReadDirectoryChangesW(dir: Handle, buf: *anyopaque, len: DWORD, subtree: BOOL, filter: DWORD, returned: ?*DWORD, ov: *Overlapped, completion: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn ResetEvent(h: Handle) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
extern "kernel32" fn CancelIoEx(h: Handle, ov: ?*Overlapped) callconv(.winapi) BOOL;
extern "kernel32" fn GetOverlappedResult(h: Handle, ov: *Overlapped, transferred: *DWORD, wait: BOOL) callconv(.winapi) BOOL;

const max_watches = 32;

/// One watched directory: the handle, the pending `ReadDirectoryChangesW` and the buffer it writes
/// into. Heap-allocated, never moved: the kernel holds the `Overlapped` and the buffer's addresses
/// until the request completes or is cancelled.
const Watch = struct {
    dir: Handle,
    ov: Overlapped,
    filter: DWORD,
    /// The request is outstanding. False after a failed re-arm or an error completion: the watch then
    /// reports nothing more, as an inotify watch does once its directory is deleted.
    armed: bool,
    path: []u8,
    buf: [2048]u8 align(4),

    fn arm(self: *Watch, event: Handle) bool {
        self.ov = .{ .hEvent = event };
        self.armed = ReadDirectoryChangesW(self.dir, &self.buf, self.buf.len, 0, self.filter, null, &self.ov, null) != 0;
        return self.armed;
    }

    /// Cancels the outstanding request and waits until the kernel has completed it and let go of `ov`
    /// and `buf`. `GetOverlappedResult(bWait = TRUE)` is not that wait: it waits on `ov.hEvent`, which
    /// here is the event ALL watches share, so another watch's completion that already set it returns
    /// at once with this request still pending (a redirector or network share completes a cancel
    /// asynchronously), and the caller would free memory the kernel is about to write. A per-watch
    /// event would fix that but `handle()` must be one event for `waitHandles`. So the request's own
    /// state is polled: `GetOverlappedResult(bWait = FALSE)` answers `ERROR_IO_INCOMPLETE` exactly
    /// while `ov.Internal` is still `STATUS_PENDING`, and any other answer (success, or the cancelled
    /// or failed status) is the completion.
    fn stop(self: *Watch) void {
        if (!self.armed) return;
        _ = CancelIoEx(self.dir, &self.ov);
        var n: DWORD = 0;
        while (GetOverlappedResult(self.dir, &self.ov, &n, 0) == 0 and GetLastError() == ERROR_IO_INCOMPLETE) Sleep(1);
        self.armed = false;
    }
};

/// The ONE watcher a `wait` call uses for all of its file conditions: a `ReadDirectoryChangesW` per
/// watched directory, all completing into one manual-reset event that `handle()` returns, so
/// `waitHandles` waits on the watcher exactly as it waits on the Linux inotify fd.
///
/// Semantics match the Linux `Watcher`: `add` watches `path`'s PARENT directory (so a file that does
/// not exist yet can wake the wait), two conditions in one directory share one watch (the same
/// descriptor comes back, with the wider filter), the instance is created lazily on the first watch,
/// and `drain` reports each changed directory's descriptor without inspecting names -- the caller
/// re-verifies real state after every drain. Two Windows differences, both safe under that rule:
/// `.appears` also wakes on a delete or rename-away (the filter cannot tell create from delete), and
/// the directory is watched non-recursively.
///
/// A change between a request's completion and `drain` re-arming it is not queued by the kernel, so
/// `drain` re-arms BEFORE the caller's re-check: anything lost in that gap predates the re-check and
/// is seen by it. A kernel buffer overflow (a completion carrying zero bytes) is reported like any
/// change. `add` refuses (-1), and the condition polls, for a directory that cannot be opened, past
/// `max_watches` directories, and for a directory on a filesystem that carries no change notification:
/// a `\\wsl.localhost\...` share answers `ReadDirectoryChangesW` with `ERROR_INVALID_FUNCTION`, the
/// Windows twin of the Linux refusal of a `/mnt/` path.
pub const Watcher = struct {
    event: ?Handle = null,
    init_failed: bool = false,
    gpa: ?Allocator = null,
    watches: [max_watches]?*Watch = @splat(null),

    pub fn deinit(self: *Watcher) void {
        const gpa = self.gpa orelse return;
        for (&self.watches) |*slot| if (slot.*) |w| {
            w.stop();
            _ = CloseHandle(w.dir);
            gpa.free(w.path);
            gpa.destroy(w);
            slot.* = null;
        };
        if (self.event) |e| _ = CloseHandle(e);
        self.event = null;
    }

    /// The event to wait on, or null while no watch has been added.
    pub fn handle(self: *const Watcher) ?Handle {
        return self.event;
    }

    pub fn add(self: *Watcher, gpa: Allocator, path: []const u8, kind: P.WatchKind) i32 {
        const dir = Io.Dir.path.dirnameWindows(path) orelse return -1;
        const filter: DWORD = switch (kind) {
            .appears => FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME,
            .content => FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE,
        };
        if (self.event == null) {
            if (self.init_failed) return -1;
            self.event = CreateEventW(null, 1, 0, null) orelse {
                self.init_failed = true;
                return -1;
            };
            self.gpa = gpa;
        }
        const event = self.event.?;

        var free_slot: ?usize = null;
        for (self.watches, 0..) |slot, i| {
            const w = slot orelse {
                if (free_slot == null) free_slot = i;
                continue;
            };
            if (!std.ascii.eqlIgnoreCase(w.path, dir)) continue;
            if (w.filter | filter == w.filter) return @intCast(i);
            w.stop();
            w.filter |= filter;
            return if (w.arm(event)) @intCast(i) else -1;
        }
        const idx = free_slot orelse return -1;

        const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, dir) catch return -1;
        defer gpa.free(wide);
        const dh = CreateFileW(wide.ptr, FILE_LIST_DIRECTORY, FILE_SHARE_ALL, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, null);
        if (isInvalid(dh)) return -1;
        const w = gpa.create(Watch) catch {
            _ = CloseHandle(dh);
            return -1;
        };
        w.* = .{ .dir = dh, .ov = .{}, .filter = filter, .armed = false, .path = gpa.dupe(u8, dir) catch {
            _ = CloseHandle(dh);
            gpa.destroy(w);
            return -1;
        }, .buf = undefined };
        if (!w.arm(event)) {
            _ = CloseHandle(dh);
            gpa.free(w.path);
            gpa.destroy(w);
            return -1;
        }
        self.watches[idx] = w;
        return @intCast(idx);
    }

    /// Clears the event, then reports and re-arms every directory whose request has completed.
    pub fn drain(self: *Watcher, fired: *std.ArrayList(i32), gpa: Allocator) Allocator.Error!void {
        const event = self.event orelse return;
        // Reset BEFORE looking: a completion after the reset re-signals the event, so none is lost.
        _ = ResetEvent(event);
        for (self.watches, 0..) |slot, i| {
            const w = slot orelse continue;
            if (!w.armed) continue;
            var n: DWORD = 0;
            if (GetOverlappedResult(w.dir, &w.ov, &n, 0) == 0) {
                if (GetLastError() == ERROR_IO_INCOMPLETE) continue; // nothing yet
                // The request failed (the directory is gone): report it once, then stop. Reported before
                // `armed` clears, so an allocation failure here leaves it to be reported by the next drain.
                try fired.append(gpa, @intCast(i));
                w.armed = false;
                continue;
            }
            try fired.append(gpa, @intCast(i));
            _ = w.arm(event);
        }
    }
};

test "job registry: a stale entry carrying another process's job is not used for a live handle that is not in it" {
    const io = std.testing.io;
    const argv: []const []const u8 = &.{ "ping", "-n", "30", "127.0.0.1" };
    var a = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer a.kill(io);
    var b = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer b.kill(io);
    _ = formGroup(a.id.?);
    const b_pid = formGroup(b.id.?);

    // The stale entry a reused pid would meet: B's pid, A's creation time and A's (live) job. Looked up
    // by pid alone it is the newest entry for B's pid, which is the bug being guarded.
    var a_job: ?Handle = null;
    lockJobs();
    for (jobs) |slot| if (slot) |e| {
        if (e.pid == @as(Pid, @intCast(GetProcessId(a.id.?)))) a_job = e.job;
    };
    const forged = freeJobSlot() orelse return error.SkipZigTest;
    jobs_seq += 1;
    jobs[forged] = .{ .pid = b_pid, .start = creationTime(a.id.?), .job = a_job.?, .seq = jobs_seq };
    unlockJobs();
    defer {
        lockJobs();
        jobs[forged] = null; // the handle belongs to A's own entry
        unlockJobs();
    }

    try std.testing.expect(signalGroup(b.id.?, .kill) == null);
    try std.testing.expectEqual(WAIT_OBJECT_0, WaitForSingleObject(b.id.?, 60_000));
    try std.testing.expectEqual(WAIT_TIMEOUT, WaitForSingleObject(a.id.?, 100)); // A's group was not touched
    // By pid alone, B's process is gone-or-exited and its own entry (not the stale one) is its group.
    try std.testing.expect(!groupAlive(@fromBackingInt(@intCast(b_pid))));
    try std.testing.expect(groupAlive(@fromBackingInt(@intCast(@as(Pid, @intCast(GetProcessId(a.id.?)))))));
}

test "job registry: a by-pid lookup after the leader's pid was reused reaches the group, never the stranger" {
    const io = std.testing.io;
    const argv: []const []const u8 = &.{ "ping", "-n", "30", "127.0.0.1" };
    var a = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer a.kill(io);
    var c = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer c.kill(io);
    _ = formGroup(a.id.?);
    const c_pid: Pid = @intCast(GetProcessId(c.id.?)); // C leads no job: the stranger now holding the pid
    const c_leader: GroupLeader = @fromBackingInt(@intCast(c_pid));

    var a_job: ?Handle = null;
    lockJobs();
    for (jobs) |slot| if (slot) |e| {
        if (e.pid == @as(Pid, @intCast(GetProcessId(a.id.?)))) a_job = e.job;
    };
    const forged = freeJobSlot() orelse return error.SkipZigTest;
    jobs_seq += 1;
    // The entry of a past group (A's live job stands for it) whose leader's pid C now holds.
    jobs[forged] = .{ .pid = c_pid, .start = creationTime(a.id.?), .job = a_job.?, .seq = jobs_seq };
    unlockJobs();
    defer {
        lockJobs();
        jobs[forged] = null;
        unlockJobs();
    }

    try std.testing.expect(groupAlive(c_leader)); // the old group, found though the pid names C
    killGroup(c_leader);
    try std.testing.expectEqual(WAIT_OBJECT_0, WaitForSingleObject(a.id.?, 60_000));
    try std.testing.expectEqual(WAIT_TIMEOUT, WaitForSingleObject(c.id.?, 100)); // the stranger lives
    // With no entry at all, killGroup does nothing to the stranger.
    lockJobs();
    jobs[forged] = null;
    unlockJobs();
    killGroup(c_leader);
    try std.testing.expectEqual(WAIT_TIMEOUT, WaitForSingleObject(c.id.?, 100));
}

test "widePathZ: a path past the wide limit has no wide form, and no path-taking call panics on it" {
    const gpa = std.testing.allocator;
    const long = try gpa.alloc(u8, max_wide + 100);
    defer gpa.free(long);
    @memset(long, 'a');
    var buf: [max_wide + 1]u16 = undefined;
    try std.testing.expect(widePathZ(&buf, long) == null);
    try std.testing.expect(widePathZ(&buf, long[0..max_wide]) != null);
    try std.testing.expect(widePathZ(&buf, "bad\xffutf8") == null);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("C:\\x"), widePathZ(&buf, "C:\\x").?);
    // Each of these converted the path with an unguarded `utf8ToUtf16Le` into a `max_wide` buffer: a panic.
    try std.testing.expect(!pathExists(long));
    deleteName(long);
    try std.testing.expectError(error.NameTooLong, rename(long, "C:\\x", true));
    try std.testing.expectError(error.NameTooLong, hardLink("C:\\x", long));
    try std.testing.expectError(error.FileNotFound, renameExchange(gpa, long, long));
}

/// A live process other than this one that grants the limited rights and refuses `PROCESS_VM_READ`
/// (a protected one: `csrss.exe`, `smss.exe`), or null on a host with none.
fn vmReadRefuser(gpa: Allocator, io: Io) !?Pid {
    const procs = try listProcesses(gpa, io);
    defer P.freeProcesses(gpa, procs);
    for (procs) |p| {
        if (p.pid <= 4 or p.pid == selfPid()) continue;
        const limited = openQuery(p.pid, 0) orelse continue;
        _ = CloseHandle(limited);
        const vm = openQuery(p.pid, PROCESS_VM_READ) orelse return p.pid;
        _ = CloseHandle(vm);
    }
    return null;
}

test "a process that refuses VM_READ still has its exe, start time and state, and rss is the only unknown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const pid = (try vmReadRefuser(gpa, io)) orelse return error.SkipZigTest;
    const procs = try listProcesses(gpa, io);
    defer P.freeProcesses(gpa, procs);
    for (procs) |p| {
        if (p.pid != pid) continue;
        try std.testing.expect(p.exe != null);
        try std.testing.expect(p.start_time != null);
        try std.testing.expect(p.state != null);
        try std.testing.expect(p.rss_kb == null);
    }
    const st = (try statFields(gpa, io, pid)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 'R'), st.state);
    try std.testing.expect(st.rss_kb == null);
    try std.testing.expect((try startTime(gpa, io, pid)).? == st.start_time);
}

test "openHandle: .wait asks no terminate right, so a process this user may not terminate can still be waited on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const procs = try listProcesses(gpa, io);
    defer P.freeProcesses(gpa, procs);
    var tried = false;
    for (procs) |p| {
        if (p.pid <= 4 or p.pid == selfPid()) continue;
        if (openHandle(p.pid, .signal)) |h| {
            closeHandle(h);
            continue;
        } else |e| if (e != error.AccessDenied) continue;
        // `.signal` was refused for lack of PROCESS_TERMINATE: the wait must not be.
        const w = openHandle(p.pid, .wait) catch |e| switch (e) {
            error.AccessDenied => continue, // refuses even the limited rights
            else => return e,
        };
        defer closeHandle(w);
        var hs = [1]Handle{w};
        var ready = [1]bool{true};
        try std.testing.expectEqual(@as(usize, 0), try waitHandles(io, &hs, &ready, P.msTimeout(0)));
        try std.testing.expect(!ready[0]);
        tried = true;
        break;
    }
    if (!tried) return error.SkipZigTest;
}
