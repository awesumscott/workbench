// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Helpers the modules' inline tests share so one test body runs on both platforms (docs/server.md
//! "Platforms", "Tests."): a child that stays alive for a known time, a child that exits at once,
//! and the two environment skips (symlink privilege, git under a UNC checkout). Imported by tests
//! only; nothing here is reachable from an executable.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const is_windows = builtin.os.tag == .windows;

/// argv of a child that lives about `secs` seconds and prints nothing. Windows has no `sleep`:
/// `ping -n N` waits N-1 seconds between its N echoes, and `timeout` refuses a redirected stdin.
pub fn sleepArgv(comptime secs: u32) []const []const u8 {
    if (is_windows) return &.{ "ping", "-n", std.fmt.comptimePrint("{d}", .{secs + 1}), "127.0.0.1" };
    return &.{ "sleep", std.fmt.comptimePrint("{d}", .{secs}) };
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
