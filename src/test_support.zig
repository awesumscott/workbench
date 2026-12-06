// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Helpers the modules' inline tests share so one test body runs on both platforms (docs/server.md
//! "Platforms", "Tests."): a child that stays alive for a known time, a child that exits at once,
//! and the two environment skips (symlink privilege, git under a UNC checkout). Imported by tests
//! only; nothing here is reachable from an executable.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const platform = @import("platform");
const testing = std.testing;

pub const is_windows = builtin.os.tag == .windows;

/// Polls a group until nothing is left in it, for at most `ms` (a killed member is gone once its reaper
/// has run). False when something is still alive after that.
pub fn groupGoneWithin(io: Io, leader: platform.GroupLeader, ms: i64) !bool {
    var waited: i64 = 0;
    while (platform.groupAlive(leader)) : (waited += 20) {
        if (waited >= ms) return false;
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    return true;
}

/// argv of a child that lives about `secs` seconds and prints nothing. Windows has no `sleep`:
/// `ping -n N` waits N-1 seconds between its N echoes, and `timeout` refuses a redirected stdin.
pub fn sleepArgv(comptime secs: u32) []const []const u8 {
    if (is_windows) return &.{ "ping", "-n", std.fmt.comptimePrint("{d}", .{secs + 1}), "127.0.0.1" };
    return &.{ "sleep", std.fmt.comptimePrint("{d}", .{secs}) };
}

/// argv of a child that lives about `secs` seconds through a DESCENDANT it does not exec into: the child
/// is a shell, and the sleeper is its child, which inherits the pipes. Killing the leader alone leaves
/// the pipes open.
pub fn descendantArgv(comptime secs: u32) []const []const u8 {
    if (is_windows) return &.{ "cmd.exe", "/c", "ping", "-n", std.fmt.comptimePrint("{d}", .{secs + 1}), "127.0.0.1" };
    return &.{ "sh", "-c", std.fmt.comptimePrint("sleep {d}; :", .{secs}) };
}

/// The process name `sleepArgv`'s child shows in the process table.
pub const sleep_name = if (is_windows) "PING.EXE" else "sleep";

/// The binary `sleepArgv` runs, for the tests that copy it under a unique name so an exact-count
/// match cannot race unrelated processes of the same name.
pub const sleep_exe_path = if (is_windows) "C:\\Windows\\System32\\PING.EXE" else "/usr/bin/sleep";

/// What a copied executable's name must end in to be runnable.
pub const exe_suffix = if (is_windows) ".exe" else "";

/// `sleepArgv(secs)` with `exe` in place of the program name (a unique copy of it), assembled in
/// `buf`.
pub fn sleepArgvExe(buf: *[4][]const u8, exe: []const u8, comptime secs: u32) []const []const u8 {
    const tail = sleepArgv(secs)[1..];
    buf[0] = exe;
    for (tail, 1..) |a, i| buf[i] = a;
    return buf[0 .. tail.len + 1];
}

/// argv of a child that lives a fraction of a second (`ping -n 1` answers at once).
pub const brief_argv: []const []const u8 = if (is_windows) &.{ "ping", "-n", "1", "127.0.0.1" } else &.{ "sleep", "0.1" };

/// argv of a child that exits 0 at once.
pub const true_argv: []const []const u8 = if (is_windows) &.{ "cmd", "/c", "exit", "0" } else &.{"true"};

/// argv of a child that exits with `code` at once.
pub fn exitArgv(comptime code: u8) []const []const u8 {
    if (is_windows) return &.{ "cmd", "/c", "exit", std.fmt.comptimePrint("{d}", .{code}) };
    return &.{ "sh", "-c", std.fmt.comptimePrint("exit {d}", .{code}) };
}

/// A FIFO at `abs_path` (`mknod(2)`; `Io.Dir` has no wrapper). Windows has none, so a test that wants one skips.
pub fn mkfifo(abs_path: []const u8) !void {
    if (is_windows) return error.SkipZigTest;
    const linux = std.os.linux;
    var buf = try std.posix.toPosixPath(abs_path);
    switch (std.posix.errno(linux.mknod(&buf, linux.S.IFIFO | 0o600, 0))) {
        .SUCCESS => {},
        else => |e| return std.posix.unexpectedErrno(e),
    }
}

/// Creating a symlink on Windows needs `SeCreateSymbolicLinkPrivilege` (an elevated shell or
/// Developer Mode); a test that cannot get one skips rather than failing for the environment.
pub fn skipIfNoSymlink(err: anyerror) anyerror {
    if (is_windows and (err == error.PermissionDenied or err == error.AccessDenied)) return error.SkipZigTest;
    return err;
}

/// `Dir.symLinkAbsolute` that skips the test where Windows withholds the privilege.
pub fn symLinkAbsolute(io: Io, target: []const u8, link: []const u8, flags: Io.Dir.SymLinkFlags) !void {
    Io.Dir.symLinkAbsolute(io, target, link, flags) catch |e| return skipIfNoSymlink(e);
}

/// `cwd().symLink` that skips the test where Windows withholds the privilege.
pub fn symLink(io: Io, target: []const u8, link: []const u8, flags: Io.Dir.SymLinkFlags) !void {
    Io.Dir.cwd().symLink(io, target, link, flags) catch |e| return skipIfNoSymlink(e);
}

/// A link at `link_abs` to the directory `rel_target` names (relative to `link_abs`'s own directory),
/// that a test can follow without privilege: a symlink on POSIX; on Windows a junction (`mklink /J`),
/// which needs no `SeCreateSymbolicLinkPrivilege` and takes an absolute target, so `rel_target` is
/// resolved here. Skips where `cmd.exe` cannot make one (a `\\wsl.localhost` working directory).
pub fn dirLink(io: Io, rel_target: []const u8, link_abs: []const u8) !void {
    if (!is_windows) return symLink(io, rel_target, link_abs, .{ .is_directory = true });
    const gpa = std.testing.allocator;
    const parent = Io.Dir.path.dirname(link_abs) orelse return error.SkipZigTest;
    const target = try Io.Dir.path.resolveAlloc(gpa, &.{ parent, rel_target });
    defer gpa.free(target);
    const r = try std.process.run(gpa, io, .{ .argv = &.{ system32("cmd.exe"), "/c", "mklink", "/J", link_abs, target } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) return error.SkipZigTest;
}

/// Skips on Windows when `dir` is a UNC path (`\\wsl.localhost\...`), which is where a checkout lives
/// when the Windows tests are run from WSL. Git for Windows (`git init` succeeds, the next command
/// says `fatal: not in a git directory`) and `cmd.exe` (it falls back to `C:\Windows` as its working
/// directory) both refuse to work in one. A checkout on a drive letter, a real Windows host's case,
/// runs the test.
pub fn skipIfUnc(io: Io, dir: Io.Dir) !void {
    if (!is_windows) return;
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buf);
    if (std.mem.startsWith(u8, buf[0..n], "\\\\")) return error.SkipZigTest;
}

/// `name` under the Windows system directory, as the host reaches it: through WSL's `/mnt/c` mount
/// from Linux, directly on Windows.
pub fn system32(comptime name: []const u8) []const u8 {
    return (if (is_windows) "C:\\Windows\\System32\\" else "/mnt/c/Windows/System32/") ++ name;
}

/// Git for Windows' bundled `sh.exe`.
pub const git_bash_sh = if (is_windows) "C:\\Program Files\\Git\\bin\\sh.exe" else "/mnt/c/Program Files/Git/bin/sh.exe";

/// Windows PowerShell 5's `powershell.exe`.
pub const powershell_exe = if (is_windows) "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" else "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";

/// A scratch directory on a local disk, for the tests that need a change notification or a git child.
/// Windows: under `%TEMP%`, because the test tree may sit on a `\\wsl.localhost` share, which carries
/// no change notification (the `Watcher` refuses it by design) and cannot be a process's working
/// directory. Elsewhere: `std.testing.tmpDir`.
pub const ScratchDir = struct {
    dir: Io.Dir,
    /// The directory's absolute path (owned).
    root: []u8,
    base: ?Io.Dir = null,
    sub: []u8 = &.{},
    tmp: ?std.testing.TmpDir = null,

    pub fn init(gpa: Allocator, io: Io) !ScratchDir {
        if (!is_windows) {
            var t = std.testing.tmpDir(.{});
            errdefer t.cleanup();
            const z = try t.dir.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(z);
            return .{ .dir = t.dir, .root = try gpa.dupe(u8, z), .tmp = t };
        }
        const blk = (try platform.environBlock(gpa, io)) orelse return error.SkipZigTest;
        defer gpa.free(blk.bytes);
        var temp: ?[]const u8 = null;
        var it = std.mem.splitScalar(u8, blk.bytes, 0);
        while (it.next()) |entry| if (entry.len > 5 and std.ascii.eqlIgnoreCase(entry[0..5], "TEMP=")) {
            temp = entry[5..];
        };
        var rnd: [6]u8 = undefined;
        io.random(&rnd);
        const sub = try std.fmt.allocPrint(gpa, "workbench-test-{x}", .{rnd});
        errdefer gpa.free(sub);
        var base = try Io.Dir.openDirAbsolute(io, temp orelse return error.SkipZigTest, .{});
        errdefer base.close(io);
        const dir = try base.createDirPathOpen(io, sub, .{});
        return .{ .dir = dir, .root = try Io.Dir.path.join(gpa, &.{ temp.?, sub }), .base = base, .sub = sub };
    }

    pub fn deinit(self: *ScratchDir, gpa: Allocator, io: Io) void {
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

/// Runs `argv` with `dir` as cwd and fails with `error.GitCommandFailed` (printing stderr) on a
/// non-zero exit. Skips under a UNC checkout, where Git for Windows cannot run.
pub fn runGit(dir: Io.Dir, io: Io, argv: []const []const u8) !void {
    try skipIfUnc(io, dir);
    const r = try std.process.run(testing.allocator, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("git command failed (argv len {d}): {s}\n", .{ argv.len, r.stderr });
        return error.GitCommandFailed;
    }
}

/// A throwaway repository on `main` with one commit (`README`) and a test identity.
pub const GitTestRepo = struct {
    tmp: testing.TmpDir,

    pub fn init(io: Io) !GitTestRepo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try runGit(tmp.dir, io, &.{ "git", "init", "-q", "-b", "main" });
        try runGit(tmp.dir, io, &.{ "git", "config", "user.email", "workbench-test@example.com" });
        try runGit(tmp.dir, io, &.{ "git", "config", "user.name", "workbench test" });
        try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "hello\n" });
        try runGit(tmp.dir, io, &.{ "git", "add", "README" });
        try runGit(tmp.dir, io, &.{ "git", "commit", "-q", "-m", "base" });
        return .{ .tmp = tmp };
    }

    pub fn deinit(self: *GitTestRepo) void {
        self.tmp.cleanup();
    }

    /// Writes each file (creating its parent directory), stages it and commits them together.
    pub fn commitFiles(self: *GitTestRepo, io: Io, files: []const struct { path: []const u8, data: []const u8 }, message: []const u8) !void {
        for (files) |f| {
            if (Io.Dir.path.dirname(f.path)) |dir| {
                self.tmp.dir.createDir(io, dir, .default_dir) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
            }
            try self.tmp.dir.writeFile(io, .{ .sub_path = f.path, .data = f.data });
            try runGit(self.tmp.dir, io, &.{ "git", "add", f.path });
        }
        try runGit(self.tmp.dir, io, &.{ "git", "commit", "-q", "-m", message });
    }
};

/// Copies the real `sleep` binary into `tmp` under a per-call unique basename, so an exact
/// process-name match count can never collide with another process on a shared host (two `/proc`
/// scans for a name like "sleep" can disagree when the host has its own background `sleep` churn).
/// Returns the copy's absolute path; the caller frees it.
pub fn uniqueSleepCopyPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    const bytes = (try platform.readWholeFile(gpa, io, sleep_exe_path, 8 << 20)) orelse return error.SleepBinaryNotFound;
    defer gpa.free(bytes);
    const name = try std.fmt.allocPrint(gpa, "wbtest-sleep-{d}-{d}{s}", .{ platform.selfPid(), Io.Timestamp.now(io, .awake).nanoseconds, exe_suffix });
    defer gpa.free(name);
    var f = try tmp.dir.createFile(io, name, .{ .permissions = .executable_file });
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return Io.Dir.path.join(gpa, &.{ dir_path, name });
}
