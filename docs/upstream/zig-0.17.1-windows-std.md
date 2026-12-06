# Zig 0.17.1 `std` bugs on Windows: upstream status and ready-to-file reports

Eight defects found while porting a program to Windows on Zig 0.17.1. Upstream search was read-only (Codeberg API plus the archived GitHub issue search) on 2026-12-03, and master was `a4d7425e56` (`0.18.0-dev`) at that time. Entries 6 to 8 were found and searched on 2026-12-05 (Codeberg API only); their call sites were read in the 0.17.1 source and not compared with master.

| # | Bug | Upstream |
|---|-----|----------|
| 1 | `Dir.createFileAtomic` spins forever in a delete-pending directory | not found, file it |
| 2 | `Dir.hardLink` returns `error.OperationUnsupported` on Windows | not found, file it |
| 3 | `Socket.receiveTimeout` returns `error.ConcurrencyUnavailable` on Windows | already reported: [#36047](https://codeberg.org/ziglang/zig/issues/36047) (open) |
| 4 | `process.spawn` passes `bInheritHandles = TRUE` with no handle list | partially: [#30727](https://codeberg.org/ziglang/zig/issues/30727) (open); comment or new issue |
| 5 | `Io.Batch.cancel` blocks until the peer writes or exits when a pipe read is pending | not found, file it (related: [#36897](https://codeberg.org/ziglang/zig/issues/36897), PR [#36196](https://codeberg.org/ziglang/zig/pulls/36196)) |
| 6 | `File.Permissions.readOnly` / `setReadOnly` do not compile on Windows | not found, file it |
| 7 | `Dir.setFilePermissions` panics (`TODO`) on Windows | not found, file it |
| 8 | `File.Stat.permissions` is always `.default_file` on Windows | not found, file it |

## How to report

- Tracker: <https://codeberg.org/ziglang/zig/issues/new> (Codeberg account required; the old GitHub issue tracker is archived).
- Template `.forgejo/ISSUE_TEMPLATE/bug.yml` asks for two fields: "Zig Version" (output of `zig version`; "Only bugs against latest development version are tracked") and "Steps to Reproduce, Observed Behavior, and Expected Behavior". It also asks to search first and to pick a title that would have surfaced in that search.
- Before filing, rebuild each repro with a current master build from <https://ziglang.org/download/#release-master> and use that `zig version` in the report. The call sites below were checked in master source at `a4d7425e56` and are unchanged, but the repros were only run on 0.17.1.
- Labels (`bug`, `lib/std`, `os/windows`) are applied by maintainers; the template sets `bug` automatically.
- Each repro is one file using only `std`. Cross-build from any host, run on Windows.

Common environment for all runs below:

```
zig version: 0.17.1
target: x86_64-windows-gnu (cross-built from Linux)
OS: Microsoft Windows [Version 10.0.26300.9974]  (cmd /c ver)
build: zig build-exe -target x86_64-windows-gnu <file>.zig   (Debug)
run:   .\<file>.exe  from a directory on an NTFS C: volume
```

## 1. `createFileAtomic` spins forever when the directory is delete-pending

Upstream: not found. Searched Codeberg issues (all states) for: `createFileAtomic`, `atomicFileInit`, `DELETE_PENDING`, `STATUS_DELETE_PENDING`, `delete pending`, `FileBusy windows`, `deleted directory`, `spins forever`, `infinite loop windows`; GitHub archive: `createFileAtomic windows`, `DELETE_PENDING`. Nearest, none the same:

- [#31231](https://codeberg.org/ziglang/zig/issues/31231) closed: createFileAtomic unexpected errno 95 (Linux, different error).
- [#35359](https://codeberg.org/ziglang/zig/issues/35359) open: flaky `renamePreserve` on Windows (delete-pending related race, different path).
- [#36631](https://codeberg.org/ziglang/zig/pull/36631) open PR: FAT32 rename behaviour (mentions DELETE_PENDING, different path).
- GitHub archive [#19233](https://github.com/ziglang/zig/issues/19233) closed and [#15465](https://github.com/ziglang/zig/issues/15465) open: `deleteTree` looping on delete-pending (old `std.fs`, different code, same family of problem).

Suggested title: `std.Io.Dir.createFileAtomic loops forever on Windows when the directory is delete-pending`

Description. `atomicFileInit` (`lib/std/Io/Threaded.zig`:4965-4990) retries `dir.createFile` in an unbounded `while (true)` and treats `error.FileBusy` like a random-name collision (`:4982`, `error.FileBusy => continue`). On Windows, `NtCreateFile` into a directory whose deletion is pending (it was deleted while a handle to it is still open) returns `STATUS_DELETE_PENDING`; the Windows create path retries that a bounded `max_windows_kernel_bug_retries = 13` times and then returns `error.FileBusy` (`:4685-4692`). `atomicFileInit` then loops again, and every iteration repeats the whole bounded-retry sleep sequence, so the call never returns while the handle stays open. `Dir.CreateFileAtomicError` documents that `FileNotFound` is returned when "the path associated with the open directory handle has been deleted", which is what Linux does (`ENOENT`).

Repro `repro1_createfileatomic_spin.zig` (a watchdog thread terminates the hang):

```zig
const std = @import("std");
const Io = std.Io;
const windows = std.os.windows;

extern "kernel32" fn RemoveDirectoryW(path: [*:0]const u16) callconv(.winapi) windows.BOOL;

fn watchdog(io: Io) void {
    io.sleep(.fromSeconds(5), .awake) catch {};
    std.debug.print("BUG: createFileAtomic still spinning after 5 s\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = Io.Dir.cwd();

    cwd.deleteDir(io, "victim_dir") catch {};
    try cwd.createDir(io, "victim_dir", .default_dir);

    // Hold a handle to the directory open (as another process might).
    var dir = try cwd.openDir(io, "victim_dir", .{});
    defer dir.close(io);

    // Delete it with classic (non-POSIX) semantics while the handle is open.
    // The directory is now in the DELETE_PENDING state until `dir` is closed.
    if (RemoveDirectoryW(std.unicode.utf8ToUtf16LeStringLiteral("victim_dir")).toBool() == false) {
        std.debug.print("RemoveDirectoryW failed: {t}\n", .{windows.GetLastError()});
        return error.SetupFailed;
    }

    _ = try std.Thread.spawn(.{}, watchdog, .{io});

    std.debug.print("calling createFileAtomic on a delete-pending directory...\n", .{});
    if (dir.createFileAtomic(io, "out.txt", .{})) |f| {
        var file = f;
        file.deinit(io);
        std.debug.print("unexpectedly succeeded\n", .{});
    } else |err| {
        std.debug.print("OK: returned error.{t}\n", .{err});
    }
}
```

Build and run:

```
zig build-exe -target x86_64-windows-gnu repro1_createfileatomic_spin.zig
.\repro1_createfileatomic_spin.exe
```

Observed (exit code 2 from the watchdog; without it, the call never returns):

```
calling createFileAtomic on a delete-pending directory...
BUG: createFileAtomic still spinning after 5 s
exit code: 2
```

Expected: `createFileAtomic` returns an error (`error.FileNotFound`, per its doc comment) promptly.

Suggested fix: the loop must be bounded for `FileBusy`. Only `PathAlreadyExists` (random-name collision) is a legitimate "try another name" case. For example, retry a small fixed number of times on `FileBusy` and then return `error.FileNotFound` (the directory itself is gone) rather than `continue`, or have the Windows create path report `STATUS_DELETE_PENDING` on the parent directory as `FileNotFound` instead of `FileBusy`.

## 2. `Dir.hardLink` is unsupported on Windows

Upstream: not found. Searched Codeberg: `hardLink`, `hardLink windows`, `hard link Windows`, `dirHardLink`, `CreateHardLink`, `FileLinkInformation`, `OperationUnsupported windows`; GitHub archive: `hardLink windows`. Only unrelated hits (the `std.tar` hard-link entries PRs [#37051](https://codeberg.org/ziglang/zig/pulls/37051) / [#37049](https://codeberg.org/ziglang/zig/pulls/37049) concern archive extraction and would benefit from this but do not cover it).

Suggested title: `std.Io.Dir.hardLink / File.hardLink always return OperationUnsupported on Windows`

Description. `dirHardLink` (`lib/std/Io/Threaded.zig`:9921-9929) begins with `if (is_windows) return error.OperationUnsupported;`. NTFS (and ReFS) support hard links through `CreateHardLinkW` or `NtSetInformationFile` with `FileLinkInformation`, so the error is wrong on the common case; `error.OperationUnsupported` is documented as "Either the OS or the filesystem does not support hard links". `File.hardLink` is affected equally through the same vtable.

Repro `repro2_hardlink.zig`, which also calls `CreateHardLinkW` directly as the control:

```zig
const std = @import("std");
const Io = std.Io;
const windows = std.os.windows;

extern "kernel32" fn CreateHardLinkW(new: [*:0]const u16, existing: [*:0]const u16, sa: ?*anyopaque) callconv(.winapi) windows.BOOL;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = Io.Dir.cwd();
    const w = std.unicode.utf8ToUtf16LeStringLiteral;

    cwd.deleteFile(io, "hl_src.txt") catch {};
    cwd.deleteFile(io, "hl_std.txt") catch {};
    cwd.deleteFile(io, "hl_win32.txt") catch {};
    try cwd.writeFile(io, .{ .sub_path = "hl_src.txt", .data = "hello" });

    if (cwd.hardLink("hl_src.txt", cwd, "hl_std.txt", io, .{})) {
        std.debug.print("std Dir.hardLink: OK\n", .{});
    } else |err| {
        std.debug.print("std Dir.hardLink: error.{t}\n", .{err});
    }

    if (CreateHardLinkW(w("hl_win32.txt"), w("hl_src.txt"), null).toBool()) {
        std.debug.print("CreateHardLinkW:  OK (same filesystem, same process)\n", .{});
    } else {
        std.debug.print("CreateHardLinkW:  failed {t}\n", .{windows.GetLastError()});
    }

    cwd.deleteFile(io, "hl_src.txt") catch {};
    cwd.deleteFile(io, "hl_std.txt") catch {};
    cwd.deleteFile(io, "hl_win32.txt") catch {};
}
```

Build and run:

```
zig build-exe -target x86_64-windows-gnu repro2_hardlink.zig
.\repro2_hardlink.exe
```

Observed:

```
std Dir.hardLink: error.OperationUnsupported
CreateHardLinkW:  OK (same filesystem, same process)
```

Expected: both lines report OK.

Suggested fix: implement the Windows path with `NtSetInformationFile(FileLinkInformation)` (`FILE_LINK_INFORMATION`: `ReplaceIfExists = FALSE`, `RootDirectory = new_dir.handle`, `FileName = new_sub_path`) on a handle opened on the existing file with `FILE_WRITE_ATTRIBUTES | SYNCHRONIZE`, following the structure of the existing `FileRenameInformation` code (`os/windows.zig` `RENAME_INFORMATION`). Map `OBJECT_NAME_COLLISION` to `PathAlreadyExists`, `NOT_SAME_DEVICE` to `CrossDevice`, `INVALID_DEVICE_REQUEST` / `NOT_SUPPORTED` (for example FAT, SMB without link support) to `OperationUnsupported`, and `TOO_MANY_LINKS` to `LinkQuotaExceeded`.

## 3. `receiveTimeout` unusable on Windows

Upstream: already reported, [#36047](https://codeberg.org/ziglang/zig/issues/36047) "Socket.receiveTimeout returns error.ConcurrencyUnavailable on Windows with threaded Io" (open, labels `enhancement`, `lib/std`, `os/windows`, filed against 0.17.0-dev.1245; a UDP `receiveTimeout` repro and the same root-cause analysis). Searched: `net_receive`, `receiveTimeout`, `ConcurrencyUnavailable windows`, `overlapped`, `operateTimeout`, `awaitConcurrent windows`. Related, not duplicates: [#36897](https://codeberg.org/ziglang/zig/issues/36897) and PR [#36196](https://codeberg.org/ziglang/zig/pulls/36196) (`operateTimeout` should cancel the `Batch`), [#35603](https://codeberg.org/ziglang/zig/issues/35603) (overlapped handles on Windows).

Do not open a new issue. Optional comment (confirms it persists on 0.17.1 and adds scope):

```
Still reproduces on 0.17.1 (x86_64-windows-gnu, Windows 10.0.26300): a UDP socket bound to loopback,
`socket.receiveTimeout(io, &buf, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } })`
returns error.ConcurrencyUnavailable instead of error.Timeout.

The same `if (concurrency) return error.ConcurrencyUnavailable;` + "TODO integrate with overlapped I/O"
pattern is in batchDrainSubmittedWindows for net_receive (Threaded.zig:3321-3322), net_send, net_read
and net_write (:3328-3347), so every Io.net operation with a timeout (Io.operateTimeout /
Batch.awaitConcurrent, which pass concurrency = true) fails the same way on Windows, not only receive.
Note that Batch.awaitConcurrent on Windows already waits with NtDelayExecution and a deadline, so
only the submission side (starting the socket operation without blocking the thread) is missing.
```

Verification on 0.17.1 (`repro3_receive_timeout.zig`, only needed if a repro is requested):

```zig
const std = @import("std");
const Io = std.Io;
const net = std.Io.net;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const addr: net.IpAddress = .{ .ip4 = .loopback(0) };
    const socket = try addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer socket.close(io);

    var buf: [64]u8 = undefined;
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } };
    if (socket.receiveTimeout(io, &buf, timeout)) |_| {
        std.debug.print("unexpected: received a message\n", .{});
    } else |err| {
        std.debug.print("receiveTimeout: error.{t} (expected error.Timeout)\n", .{err});
    }
}
```

```
receiveTimeout: error.ConcurrencyUnavailable (expected error.Timeout)
```

Expected: `error.Timeout` after about 200 ms.

## 4. `process.spawn` inherits every inheritable parent handle, even with stdio `.ignore`

Upstream: partially. [#30727](https://codeberg.org/ziglang/zig/issues/30727) "`std.process.Child` and handles" (open, `enhancement`, `lib/std`) proposes an explicit handle list for spawn and names the Windows `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` mechanism, but is a general API proposal written before 0.17's `SpawnOptions.inherit_dirs` / `inherit_files`; it does not report the concrete leak below. Searched: `HANDLE_LIST`, `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`, `STARTUPINFOEX`, `bInheritHandles`, `handle inheritance`, `inherit handles`, `inheritable handles`, `child process inherits`, `process spawn windows inherit`, `CreateProcessW`, `pipe handle leak`. Also related: [#32142](https://codeberg.org/ziglang/zig/issues/32142) closed (spawn stdout/stderr capture question).

The claim was verified in std source: `windowsCreateProcess` (`lib/std/Io/Threaded.zig`:16851-16870) calls `CreateProcessW` with `bInheritHandles = .TRUE` (`:16867`), and the `STARTUPINFOW` (`:16186`) is the non-Ex form, so no `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` can be supplied. `STARTF_USESTDHANDLES` only controls which handles become the child's standard handles; it does not stop the child from also receiving every other inheritable handle in the parent's table. This includes the parent's own original stdio handles (inheritable when the parent was started with piped stdio), which stay open in the child even when stdin/stdout/stderr are `.ignore`d. std itself creates its own handles non-inheritable and toggles `inherit_dirs` / `inherit_files` under `process_spawn_mutex`, so the leak is specifically of handles inheritable by other means (the parent's inherited stdio, handles from other libraries or from `CreatePipe` with inheritance, handles of a concurrent non-std spawner).

Suggested approach: file as a comment on #30727 (it is the same request, now with a concrete consequence) rather than a new issue; if a new issue is preferred, title it `std.process.spawn on Windows inherits all inheritable parent handles (no PROC_THREAD_ATTRIBUTE_HANDLE_LIST)`.

Repro `repro4_handle_leak.zig`, with the program re-executing itself in three roles. A harness spawns a `parent` with `stdout = .pipe`, and the parent spawns a `sleeper` with all three stdio streams `.ignore` and exits immediately. The harness reads the pipe to EOF. EOF only arrives when the last holder of the parent's stdout handle closes, which should be the parent exiting, but the sleeper inherited it. The `control` mode clears the inherit flag on the parent's stdout handle before spawning, which shows the handle inheritance is the cause:

```zig
// Roles (the program re-executes itself):
//   (no args)  harness: spawns "parent" with stdout = .pipe, reads that pipe to EOF, prints the time
//   "control"  same as harness, but "parent" first clears the inherit flag on its stdout handle
//   parent     spawns "sleeper" with stdin/stdout/stderr all .ignore, then exits at once
//   sleeper    sleeps 6 s
const std = @import("std");
const Io = std.Io;
const windows = std.os.windows;

extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetHandleInformation(h: windows.HANDLE, mask: u32, flags: u32) callconv(.winapi) windows.BOOL;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    const self_exe = args.next().?;
    const role = args.next() orelse "harness";

    if (std.mem.eql(u8, role, "sleeper")) {
        try io.sleep(.fromSeconds(6), .awake);
        return;
    }
    if (std.mem.startsWith(u8, role, "parent")) {
        if (std.mem.eql(u8, role, "parent-control")) {
            const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
            const HANDLE_FLAG_INHERIT = 1;
            _ = SetHandleInformation(GetStdHandle(STD_OUTPUT_HANDLE).?, HANDLE_FLAG_INHERIT, 0);
        }
        _ = try std.process.spawn(io, .{
            .argv = &.{ self_exe, "sleeper" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        return; // exits immediately; the sleeper is deliberately not waited for
    }

    // harness: stdout is a pipe created by std; the child's end of it is an inheritable handle.
    var child = try std.process.spawn(io, .{
        .argv = &.{ self_exe, if (std.mem.eql(u8, role, "control")) "parent-control" else "parent" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    const start = Io.Clock.awake.now(io);

    // Read until EOF: EOF arrives only when *every* holder of the child's end is gone.
    // The parent itself exits within a few tens of ms.
    var b: [16]u8 = undefined;
    _ = child.stdout.?.readStreaming(io, &.{&b}) catch {};
    const ms = start.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    _ = try child.wait(io);
    std.debug.print("{s}: pipe EOF after {d} ms (sleeper runs 6000 ms)\n", .{ role, ms });
    if (ms > 3000) std.debug.print("BUG: the sleeper, spawned with all stdio .ignore, kept the parent's stdout pipe open\n", .{});
}
```

Build and run:

```
zig build-exe -target x86_64-windows-gnu repro4_handle_leak.zig
.\repro4_handle_leak.exe
.\repro4_handle_leak.exe control
```

Observed:

```
harness: pipe EOF after 6011 ms (sleeper runs 6000 ms)
BUG: the sleeper, spawned with all stdio .ignore, kept the parent's stdout pipe open
control: pipe EOF after 9 ms (sleeper runs 6000 ms)
```

Expected: EOF arrives within tens of milliseconds in the default mode, as in `control`, since the sleeper was given `.ignore` for every standard stream and nothing else was asked to be inherited.

Suggested fix: use `STARTUPINFOEXW` with `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` (`InitializeProcThreadAttributeList` / `UpdateProcThreadAttribute`, `EXTENDED_STARTUPINFO_PRESENT` in the creation flags) listing exactly the child's three standard handles plus `inherit_dirs` / `inherit_files` / progress pipe. Note that every handle in the list must be inheritable, which the existing code already arranges. That makes the per-handle flag toggling for `inherit_dirs` / `inherit_files` and the `process_spawn_mutex` unnecessary for correctness and matches the explicit-list design already proposed in #30727. (Windows Vista and later; on failure with the list, `ERROR_INVALID_PARAMETER` can occur if a listed handle is not inheritable.)

## 5. `Batch.cancel` blocks until the peer writes or exits (pending pipe reads, Windows)

Upstream: not found. Searched Codeberg (all states): `batchCancel`, `waitForApcOrAlert`, `Batch.cancel`, `cancel hangs`, `MultiReader`, `cancel pipe windows`, `NtCancelIoFileEx`, `cancelDiscard`, `Batch cancel blocks`; GitHub archive: `MultiReader`, `batch cancel windows`. Related but not the same:

- [#36897](https://codeberg.org/ziglang/zig/issues/36897) open and PR [#36196](https://codeberg.org/ziglang/zig/pulls/36196) open: `operateTimeout` should always `cancel` its `Batch`. If that lands, every timed operation on Windows ends in `Batch.cancel`, so this bug would then affect them too.
- [#31476](https://codeberg.org/ziglang/zig/issues/31476) closed: `cancelDiscard` hangs on Windows with TCP (a different path, sockets; fixed).

Suggested title: `std.Io.Threaded: Batch.cancel on Windows blocks until a pending pipe read completes (MultiReader.deinit stalls)`

Description. `batchCancel` (`lib/std/Io/Threaded.zig`:3031-3048) starts with `if (b.pending.head == .none) return; waitForApcOrAlert();` before any `NtCancelIoFileEx`. `waitForApcOrAlert` (`:1601`) is an alertable, infinite `NtDelayExecution`. Pending pipe reads are issued by `batchDrainSubmittedWindows` as `NtReadFile` with an APC routine (`batchApc`). A read on an anonymous pipe completes (and so queues its APC) only when data arrives or every writer closes, so with a live, silent writer the first wait never returns. The cancel calls after it are never reached. `File/MultiReader.zig` `deinit` (`:99-107`) calls `batch.cancel`, so any early return from a `MultiReader` read loop stalls the same way. Master has the same code (`Threaded.zig:3063-3067`).

`NtCancelIoFileEx` itself is prompt (direct test on a pending pipe read: `SUCCESS` in 0 ms, APC fired with `CANCELLED`, wait 0 ms).

Repro `repro5_batch_cancel_stall.zig` (a watchdog thread terminates the hang; it spawns `cmd /c ping`, which holds the pipes silently for 20 s):

```zig
const std = @import("std");
const Io = std.Io;

fn watchdog(io: Io, start: Io.Timestamp) void {
    io.sleep(.fromSeconds(8), .awake) catch {};
    std.debug.print("BUG: Batch.cancel still blocked after {d} ms\n", .{start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds()});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    // A child that holds stdout/stderr open but stays silent for ~20 s.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "C:\\Windows\\System32\\cmd.exe", "/c", "ping -n 21 127.0.0.1 >nul" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });

    // Poll once with a short timeout; this leaves two reads pending in the batch.
    mr.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } }) catch |err|
        std.debug.print("fill: error.{t} (expected)\n", .{err});

    const start = Io.Timestamp.now(io, .awake);
    _ = try std.Thread.spawn(.{}, watchdog, .{ io, start });
    mr.batch.cancel(io); // what MultiReader.deinit does
    std.debug.print("Batch.cancel took {d} ms\n", .{start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds()});
}
```

Build and run:

```
zig build-exe -target x86_64-windows-gnu repro5_batch_cancel_stall.zig
.\repro5_batch_cancel_stall.exe
```

Observed (exit code 2 from the watchdog):

```
fill: error.Timeout (expected)
BUG: Batch.cancel still blocked after 8014 ms
exit code: 2
```

Further measurements (same child, `Batch.cancel` after a 300 ms `fill`; measured with a longer variant of this repro): silent child, cancel returns after 20224 ms and 20156 ms (when the child exits); child writes once at about 3 s, 3040 ms; another thread kills the child 3 s into the cancel, 3005 ms; child killed before cancel, 0 ms; child writing every second, 0 ms; a no-op APC queued to the current thread right before cancel (`NtQueueApcThread(GetCurrentThread(), ...)`), 0 ms. The last shows the leading wait is what blocks.

Expected: `Batch.cancel` returns promptly (cancelled reads report `error.Canceled` or equivalent), independent of the peer's behaviour.

Suggested fix: issue `NtCancelIoFileEx` for every pending operation first, then wait for the resulting `CANCELLED` APCs. Drop the leading `waitForApcOrAlert()` (or only wait when something is already known to have completed). The final `while (b.pending.head != .none) waitForApcOrAlert();` then terminates because each cancelled read posts its APC.

## 6. `File.Permissions.readOnly` and `setReadOnly` do not compile on Windows

Upstream: not found. Searched Codeberg (issues and pulls, all states, owner `ziglang`) on 2026-12-05 for: `FILE_ATTRIBUTE_READONLY`, `readOnly windows`, `setReadOnly`, `Permissions`, `File permissions windows`, `setPermissions`, `chmod windows`. No hit concerns this. Nearest, none the same: [#31967](https://codeberg.org/ziglang/zig/pulls/31967) open PR: `File.Atomic` should not rely solely on `openat` for permissions (POSIX creation mode, not these methods); [#36631](https://codeberg.org/ziglang/zig/pulls/36631) open PR: Windows rename behaviour.

Suggested title: `std.Io.File.Permissions.readOnly/setReadOnly: compile error on Windows (windows.FILE_ATTRIBUTE_READONLY does not exist)`

Description. On Windows `Permissions` is an `enum(DWORD)` of file attributes (`lib/std/Io/File.zig`:332). Its `readOnly` (`:346-349`) and `setReadOnly` (`:351-357`) name `windows.FILE_ATTRIBUTE_READONLY`, which `std.os.windows` no longer declares: the attribute now lives as `windows.FILE.ATTRIBUTE.READONLY`, a `packed struct(ULONG)` field (`lib/std/os/windows.zig`:655-657), and `toAttributes` already returns that struct. The methods are lazily analysed, so nothing fails until a Windows build calls either one; then the build stops inside std.

Repro `repro6_permissions_readonly.zig`:

```zig
const std = @import("std");

pub fn main() void {
    const p: std.Io.File.Permissions = .default_file;
    std.debug.print("readOnly: {}\n", .{p.readOnly()});
}
```

Build:

```
zig build-exe -target x86_64-windows-gnu repro6_permissions_readonly.zig
```

Observed:

```
lib/std/Io/File.zig:348:36: error: root source file struct 'os.windows' has no member named 'FILE_ATTRIBUTE_READONLY'
        return attributes & windows.FILE_ATTRIBUTE_READONLY != 0;
```

Expected: it compiles and returns whether the read-only attribute is set.

Suggested fix: use the struct field, e.g. `return toAttributes(self).READONLY;` and, for `setReadOnly`, `var a = toAttributes(self); a.READONLY = read_only; return @fromBackingInt(@intCast(@as(windows.DWORD, @bitCast(a))));`. Add a Windows-target compile of a call to each to the std tests so this cannot regress unseen.

## 7. `Dir.setFilePermissions` and `Dir.setPermissions` panic on Windows

Upstream: not found. Searched Codeberg (issues and pulls, all states, owner `ziglang`) on 2026-12-05 for: `setFilePermissions`, `dirSetFilePermissions`, `dirSetPermissionsWindows`, `TODO implement`, `setPermissions`, `chmod windows`. The `TODO implement` hits are unrelated compiler items.

Suggested title: `std.Io.Dir.setFilePermissions / setPermissions panic with "TODO implement" on Windows`

Description. `dirSetFilePermissions` (`lib/std/Io/Threaded.zig`:8600-8609) begins with `if (is_windows) @panic("TODO implement dirSetFilePermissions windows");`, and `dirSetPermissionsWindows` (`:8585-8590`) is `@panic("TODO implement dirSetPermissionsWindows")`. Both are reachable from the public `Dir.setFilePermissions` / `Dir.setPermissions` with no compile-time or error-union warning. The by-handle `File.setPermissions` is implemented on Windows (`fileSetPermissions`, `:9331-9362`, via `NtSetInformationFile` `.Basic`), so the by-path form can open the file and delegate. A caller cannot catch a panic, and the signatures advertise `SetFilePermissionsError`.

Repro `repro7_setfilepermissions.zig`:

```zig
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = "perm_target.txt", .data = "x" });
    const readonly: Io.File.Permissions = @enumFromInt(0x1); // FILE_ATTRIBUTE_READONLY

    // The by-handle form works ...
    var f = try cwd.openFile(io, "perm_target.txt", .{ .mode = .read_write });
    try f.setPermissions(io, readonly);
    f.close(io);
    std.debug.print("File.setPermissions: ok\n", .{});

    // ... the by-path form panics.
    try cwd.setFilePermissions(io, "perm_target.txt", .default_file, .{});
    std.debug.print("Dir.setFilePermissions: ok\n", .{});
}
```

Build and run (from a directory on an NTFS C: volume; delete `perm_target.txt` with `attrib -r` or `Remove-Item -Force` between runs, since it is left read-only):

```
zig build-exe -target x86_64-windows-gnu repro7_setfilepermissions.zig
.\repro7_setfilepermissions.exe
```

Observed:

```
File.setPermissions: ok
thread 9176 panic: TODO implement dirSetFilePermissions windows
```

Expected: `Dir.setFilePermissions` sets the attributes, or returns an error from `SetFilePermissionsError`.

Suggested fix: on Windows open the file (`FILE_WRITE_ATTRIBUTES`, honouring `follow_symlinks`) and reuse `fileSetPermissions`; implement `dirSetPermissionsWindows` the same way on the directory handle. Note for any caller: the by-handle route cannot CLEAR a read-only attribute through `File.openFile`, because `.read_only` maps to `GENERIC_READ` (no `WRITE_ATTRIBUTES`) and `.write_only` is denied by the attribute itself; a by-path implementation opening with `FILE_WRITE_ATTRIBUTES` avoids that.

## 8. `File.Stat.permissions` is always `.default_file` on Windows

Upstream: not found. Searched Codeberg (issues and pulls, all states, owner `ziglang`) on 2026-12-05 for: `stat permissions`, `Stat permissions windows`, `FileAttributes`, `Permissions`, `readOnly windows`. No hit.

Suggested title: `std.Io.File.Stat.permissions is always .default_file on Windows, so the read-only attribute cannot be read back`

Description. `Stat.permissions` is documented as the file's permissions, and on POSIX it is the mode. The Windows stat paths hard-code `.permissions = .default_file` (`lib/std/Io/Threaded.zig`:4148 for devices, `:4175` for the ordinary `NtQueryInformationFile` path), although the latter has already queried `info.BasicInformation.FileAttributes` (it uses it for `.kind` on the next line). Consequence: a program cannot learn the attributes of a file by `stat`, and cannot do read-modify-write of `Permissions` (`setPermissions(stat.permissions)` writes attributes `0`, which `NtSetInformationFile` treats as "no change"). `Permissions.readOnly()` (entry 6, once it compiles) is therefore always false for a stat'ed file.

Repro `repro8_stat_permissions.zig`:

```zig
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = "stat_target.txt", .data = "x" });
    const readonly: Io.File.Permissions = @enumFromInt(0x1); // FILE_ATTRIBUTE_READONLY
    var f = try cwd.openFile(io, "stat_target.txt", .{ .mode = .read_write });
    try f.setPermissions(io, readonly);
    f.close(io);

    const st = try cwd.statFile(io, "stat_target.txt", .{});
    std.debug.print("stat.permissions = 0x{x} (the file is read-only; expected 0x1 bit set)\n", .{@intFromEnum(st.permissions)});
    if (cwd.openFile(io, "stat_target.txt", .{ .mode = .write_only })) |w| {
        w.close(io);
        std.debug.print("opened for write: unexpected\n", .{});
    } else |err| std.debug.print("open for write: error.{t} (the attribute is set)\n", .{err});
}
```

Build and run (same cleanup note as entry 7):

```
zig build-exe -target x86_64-windows-gnu repro8_stat_permissions.zig
.\repro8_stat_permissions.exe
```

Observed:

```
stat.permissions = 0x0 (the file is read-only; expected 0x1 bit set)
open for write: error.AccessDenied (the attribute is set)
```

Expected: `stat.permissions` carries the file's attributes (`0x1` here).

Suggested fix: in the `:4175` path set `.permissions = @fromBackingInt(@bitCast(info.BasicInformation.FileAttributes))` (the attributes the function already holds), and do the same wherever the other Windows stat variants have the attributes at hand.
