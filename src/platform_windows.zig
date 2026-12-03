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
const Identity = P.Identity;
const StatFields = P.StatFields;
const ProcessInfo = P.ProcessInfo;
const BoundedRead = P.BoundedRead;
const Signal = P.Signal;
const OpenError = P.OpenError;

pub const Handle = windows.HANDLE;

/// The members mirror the `std.posix.E` names a caller of `signal` distinguishes. `SRCH` is the one
/// with meaning: the process had already exited.
pub const E = enum { SUCCESS, SRCH, ACCES, INVAL, UNKNOWN };

/// Windows has no spawn-time process group (a Job Object would be the nearest thing and is not used).
pub const own_group: ?std.posix.pid_t = null;

const max_kernel_wait = 64;

const DWORD = u32;
const BOOL = i32;

const PROCESS_TERMINATE: DWORD = 0x0001;
const PROCESS_VM_READ: DWORD = 0x0010;
const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;
const SYNCHRONIZE: DWORD = 0x00100000;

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
const ERROR_NOT_SAME_DEVICE: DWORD = 17;
const ERROR_WRITE_PROTECT: DWORD = 19;
const ERROR_FILE_EXISTS: DWORD = 80;
const ERROR_INVALID_PARAMETER: DWORD = 87;
const ERROR_DIR_NOT_EMPTY: DWORD = 145;
const ERROR_ALREADY_EXISTS: DWORD = 183;

const FileTime = extern struct { low: DWORD, high: DWORD };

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
extern "kernel32" fn GetDiskFreeSpaceExW(dir: [*:0]const u16, available: *u64, total: *u64, free: *u64) callconv(.winapi) BOOL;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn GlobalMemoryStatusEx(status: *MemoryStatusEx) callconv(.winapi) BOOL;
extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]u16;
extern "kernel32" fn FreeEnvironmentStringsW(block: [*]u16) callconv(.winapi) BOOL;

// ── this process ─────────────────────────────────────────────────────────────────────────────────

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
pub fn selfExePath(gpa: Allocator, io: Io) ![]u8 {
    const z = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(z);
    return gpa.dupe(u8, z);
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

pub fn startTime(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?u64 {
    _ = gpa;
    _ = io;
    const h = openQuery(pid, 0) orelse return null;
    defer _ = CloseHandle(h);
    // An exited process whose handle is still held elsewhere keeps its times; "no such process" is
    // the exited reading, as on Linux where `/proc/<pid>` is gone.
    if (WaitForSingleObject(h, 0) != WAIT_TIMEOUT) return null;
    return creationTime(h);
}

/// `state` is `R` for every live process: Windows reports nothing finer. A process whose memory
/// counters cannot be read (a protected one) is reported as unreadable, never with an invented
/// resident size.
pub fn statFields(gpa: Allocator, io: Io, pid: Pid) error{OutOfMemory}!?StatFields {
    _ = gpa;
    _ = io;
    const h = openQuery(pid, PROCESS_VM_READ) orelse return null;
    defer _ = CloseHandle(h);
    if (WaitForSingleObject(h, 0) != WAIT_TIMEOUT) return null;
    const start = creationTime(h) orelse return null;
    var mem: ProcessMemoryCounters = undefined;
    mem.cb = @sizeOf(ProcessMemoryCounters);
    if (K32GetProcessMemoryInfo(h, &mem, @sizeOf(ProcessMemoryCounters)) == 0) return null;
    return .{ .state = 'R', .start_time = start, .rss_kb = mem.WorkingSetSize / 1024 };
}

pub fn selfAndAncestors(gpa: Allocator, io: Io) ![]Pid {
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

fn imagePath(gpa: Allocator, h: Handle) !?[]u8 {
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
/// `rss_kb` and `state` null; `argv` is always empty (a command line lives in the target's own
/// memory) and `cwd` always null. `comm` and `name()` are the snapshot's image basename.
pub fn listProcesses(gpa: Allocator, io: Io) ![]ProcessInfo {
    _ = io;
    var out: std.ArrayList(ProcessInfo) = .empty;
    errdefer {
        for (out.items) |p| {
            gpa.free(p.comm);
            if (p.exe) |e| gpa.free(e);
        }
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

fn appendEntry(gpa: Allocator, out: *std.ArrayList(ProcessInfo), e: *const ProcessEntry) !void {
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
    if (openQuery(pid, PROCESS_VM_READ)) |h| {
        defer _ = CloseHandle(h);
        exe = try imagePath(gpa, h);
        if (WaitForSingleObject(h, 0) == WAIT_TIMEOUT) {
            start_time = creationTime(h);
            state = if (start_time != null) 'R' else null;
            var mem: ProcessMemoryCounters = undefined;
            mem.cb = @sizeOf(ProcessMemoryCounters);
            if (K32GetProcessMemoryInfo(h, &mem, @sizeOf(ProcessMemoryCounters)) != 0) rss_kb = mem.WorkingSetSize / 1024;
        }
    }

    try out.append(gpa, .{
        .pid = pid,
        .ppid = @intCast(e.th32ParentProcessID),
        .uid = 0,
        .comm = comm,
        .exe = exe,
        .argv = &.{},
        .cwd = null,
        .start_time = start_time,
        .rss_kb = rss_kb,
        .state = state,
    });
}

// ── process handles ──────────────────────────────────────────────────────────────────────────────

/// A handle with the rights `signal`, `waitHandles` and the identity reads need. `AccessDenied` is a
/// process this user may not terminate; `NoSuchProcess` is Windows' `ERROR_INVALID_PARAMETER` for a
/// pid that names nothing.
pub fn openHandle(pid: Pid) OpenError!Handle {
    if (pid <= 0) return error.InvalidPid;
    const access = SYNCHRONIZE | PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION;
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
pub fn waitHandles(io: Io, handles: []const Handle, ready: []bool, timeout: Io.Timeout) error{ SystemResources, Unexpected }!usize {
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
/// denied, so exit is checked first and reported as `SRCH`.
pub fn signal(h: Handle, s: Signal) ?E {
    _ = s;
    if (WaitForSingleObject(h, 0) == WAIT_OBJECT_0) return .SRCH;
    if (TerminateProcess(h, 1) != 0) return null;
    return switch (GetLastError()) {
        ERROR_ACCESS_DENIED => .ACCES,
        ERROR_INVALID_PARAMETER => .INVAL,
        else => .UNKNOWN,
    };
}

/// The leader only, and only while the caller still holds it unreaped (a recorded pid names
/// whatever was issued it since): a Windows child leads no process group (`own_group` is null), so there is no
/// group to reach and its descendants are not terminated with it.
pub fn signalGroup(h: Handle, s: Signal) ?E {
    return signal(h, s);
}

// ── a child this process spawned ─────────────────────────────────────────────────────────────────

/// `std.process.Child.id` is already the process handle on Windows.
pub fn childPid(id: std.process.Child.Id) Pid {
    return @intCast(GetProcessId(id));
}

pub fn openChildHandle(id: std.process.Child.Id) OpenError!Handle {
    return id;
}

/// The child's own handle is owned by `std.process.Child` and closed by its `wait`/`kill`.
pub fn closeChildHandle(h: Handle) void {
    _ = h;
}

pub fn killGroup(pgid: Pid) void {
    const h = openHandle(pgid) catch return;
    defer closeHandle(h);
    _ = signal(h, .kill);
}

pub fn terminateGroup(pgid: Pid) void {
    killGroup(pgid);
}

/// Always false: a Windows child leads no group, and every caller asks only after it has reaped the
/// leader. Opening the recorded pid instead would name whatever process was issued that pid since.
pub fn groupAlive(pgid: Pid) bool {
    _ = pgid;
    return false;
}

pub fn killGroupOfChild(pid: Pid) void {
    killGroup(pid);
}

pub fn ownGroupIs(pgid: Pid) bool {
    _ = pgid;
    return false;
}

// ── sockets ──────────────────────────────────────────────────────────────────────────────────────

pub fn socketReadTimeout(io: Io, socket: *const Io.net.Socket, buf: []u8, timeout: Io.Timeout) ?usize {
    const msg = socket.receiveTimeout(io, buf, timeout) catch return null;
    if (msg.data.len == 0) return null;
    return msg.data.len;
}

// ── files ────────────────────────────────────────────────────────────────────────────────────────

/// A directory cannot be opened for a flush through `Io.Dir` on Windows; `rename` below writes
/// through instead (`MOVEFILE_WRITE_THROUGH`), which is what makes the rename durable.
pub fn syncDir(io: Io, dir_path: []const u8) void {
    _ = io;
    _ = dir_path;
}

/// Windows has no atomic exchange of two paths; the caller reports `exchange_unsupported` and
/// nothing is changed.
pub fn renameExchange(gpa: Allocator, a: []const u8, b: []const u8) P.ExchangeError!void {
    _ = gpa;
    _ = a;
    _ = b;
    return error.ExchangeUnsupported;
}

const max_wide = 32767;

/// `MoveFileExW`. Without `MOVEFILE_REPLACE_EXISTING` it fails when `to_abs` exists, which is the
/// atomic no-replace the caller asked for (`noreplace`); with it, an existing FILE is replaced.
pub fn rename(from_abs: []const u8, to_abs: []const u8, noreplace: bool) P.RenameError!void {
    if (from_abs.len > max_wide or to_abs.len > max_wide) return error.NameTooLong;
    var from_buf: [max_wide + 1]u16 = undefined;
    var to_buf: [max_wide + 1]u16 = undefined;
    const fl = std.unicode.utf8ToUtf16Le(from_buf[0..max_wide], from_abs) catch return error.Unexpected;
    from_buf[fl] = 0;
    const tl = std.unicode.utf8ToUtf16Le(to_buf[0..max_wide], to_abs) catch return error.Unexpected;
    to_buf[tl] = 0;
    const flags: DWORD = MOVEFILE_WRITE_THROUGH | (if (noreplace) @as(DWORD, 0) else MOVEFILE_REPLACE_EXISTING);
    if (MoveFileExW(from_buf[0..fl :0].ptr, to_buf[0..tl :0].ptr, flags) != 0) return;
    return switch (GetLastError()) {
        ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => error.SourceNotFound,
        ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS => error.PathAlreadyExists,
        ERROR_NOT_SAME_DEVICE => error.RenameAcrossMountPoints,
        ERROR_DIR_NOT_EMPTY => error.DirNotEmpty,
        ERROR_ACCESS_DENIED => error.AccessDenied,
        ERROR_WRITE_PROTECT => error.ReadOnlyFileSystem,
        else => error.Unexpected,
    };
}

pub fn fsStats(gpa: Allocator, path: []const u8) !P.FsStats {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(gpa, path);
    defer gpa.free(wide);
    var available: u64 = undefined;
    var total: u64 = undefined;
    var free: u64 = undefined;
    if (GetDiskFreeSpaceExW(wide.ptr, &available, &total, &free) == 0) return error.Unexpected;
    return .{ .total = total, .free = free, .available = available };
}

/// There are no FIFOs to make: the test that wants one skips.
pub fn mkfifo(abs_path: []const u8) !void {
    _ = abs_path;
    return error.SkipZigTest;
}

pub fn fileId(st: Io.File.Stat) u64 {
    const v: i64 = @intCast(st.inode);
    return @bitCast(v);
}

// ── host status ──────────────────────────────────────────────────────────────────────────────────

/// Windows has no load average; the caller reports it absent.
pub fn loadAverage(gpa: Allocator, io: Io) !?P.Load {
    _ = gpa;
    _ = io;
    return null;
}

pub fn uptimeSeconds(gpa: Allocator, io: Io) !f64 {
    _ = gpa;
    _ = io;
    return @as(f64, @floatFromInt(GetTickCount64())) / 1000.0;
}

/// Swap is the page file beyond physical memory (`ullTotalPageFile` is the commit limit, which
/// includes RAM).
pub fn memInfo(gpa: Allocator, io: Io) !P.Meminfo {
    _ = gpa;
    _ = io;
    var st: MemoryStatusEx = undefined;
    st.dwLength = @sizeOf(MemoryStatusEx);
    if (GlobalMemoryStatusEx(&st) == 0) return error.ReadFailed;
    return .{
        .mem_total = st.ullTotalPhys,
        .mem_available = st.ullAvailPhys,
        .swap_total = st.ullTotalPageFile -| st.ullTotalPhys,
        .swap_free = st.ullAvailPageFile -| st.ullAvailPhys,
    };
}

// ── Windows-exe interop ──────────────────────────────────────────────────────────────────────────

/// A native Windows host's paths are already Windows paths. Never fails with
/// `error.PathTranslationFailed`, but names it: the error set is part of the one interface
/// (`platform.zig`), and `exe_run` handles that error by name on every platform.
pub fn translateWindowsPath(gpa: Allocator, io: Io, abs_path: []const u8) (Allocator.Error || error{PathTranslationFailed})![]u8 {
    _ = io;
    return gpa.dupe(u8, abs_path);
}

/// A native Windows host passes the environment to its child directly; no variable carries it.
pub fn crossingEnv(gpa: Allocator, keys: []const []const u8) !?[]u8 {
    _ = gpa;
    _ = keys;
    return null;
}

// ── file watching ────────────────────────────────────────────────────────────────────────────────

/// There is no watcher: every `add` is refused, which sends the condition to the caller's
/// fixed-interval poll -- the same path a Linux condition takes when inotify is unavailable.
pub const Watcher = struct {
    pub fn deinit(self: *Watcher) void {
        _ = self;
    }

    pub fn handle(self: *const Watcher) ?Handle {
        _ = self;
        return null;
    }

    pub fn add(self: *Watcher, gpa: Allocator, path: []const u8, kind: P.WatchKind) i32 {
        _ = self;
        _ = gpa;
        _ = path;
        _ = kind;
        return -1;
    }

    pub fn drain(self: *Watcher, fired: *std.ArrayList(i32), gpa: Allocator) void {
        _ = self;
        _ = fired;
        _ = gpa;
    }
};
