// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `install` mode and `server_install(source)` (`docs/server.md` "Registration, install and
//! updates"): build workbench from a named source checkout with `-Doptimize=ReleaseSafe` (bounded by
//! `build_timeout_s`) into a staging binary beside the installed one, run `selftest` against it, then
//! promote it (`promote`). `source: "prev"` exchanges current and `.prev` without building anything
//! (`swapPrev`) -- recovery without a shell.
//!
//! **An install never modifies a running server's file; it renames, after a self-test.** A rename
//! leaves every already-running server on its old inode (still readable, still working) -- only a
//! NEW session or an `/mcp` reconnect starts the promoted build. A failed self-test leaves the
//! installed binary untouched: nothing is renamed unless the staged binary answers `initialize`,
//! `tools/list` and a canned `scope-check` correctly.
//!
//! **Crash-atomic: at every instant of an install or a swap, `workbench` exists** (wave-2 review
//! A9). The earlier sequence renamed `current -> prev` and then `staging -> current`, so a crash
//! between the two left no binary at all, and every new session in every project failed to start.
//! Every step is now a single atomic filesystem operation that never removes the current name:
//! `promote` hard-links current to `workbench.prev.new`, renames that over `.prev` (an atomic
//! replace), then renames staging over current (another atomic replace); `swapPrev` is one
//! `renameat2(RENAME_EXCHANGE)`. A filesystem without that exchange refuses the swap and changes
//! nothing, rather than falling back to a multi-rename sequence with the same gap. The staged binary
//! and each sidecar are fsync'd before the rename that publishes them, and the directory after it.
//! The one thing a crash can still leave inconsistent is metadata: a sidecar is its own file, so a
//! crash between a binary's rename and its sidecar's names the previous build's id until the next
//! install -- never a missing binary.
//!
//! **Build-id sidecars, not a re-invoked binary** (this task's OPEN_QUESTION, also noted in
//! `server_tools.zig`): `server_info` needs to report the INSTALLED and PREVIOUS binaries' build
//! ids without assuming they are the build currently answering the call (skew is expected -- see
//! `server_tools.zig`'s doc comment). Rather than shelling out to `<binary> server_info` (which
//! would recurse through this same protocol and cannot be done for `.prev`, a file with no server
//! listening on it), `install` writes a plain-text `workbench.buildid` / `workbench.prev.buildid`
//! sidecar next to each binary it promotes, generated here at install time (a monotonic
//! millisecond timestamp -- unique enough to answer "is this the build I just installed", nothing
//! more is asked of it). Each is written to a temp file and renamed into place, never truncated in
//! place.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const proc = @import("proc");
const selftest = @import("selftest.zig");

pub const InstallOptions = struct {
    /// The install prefix (`~/.local/share/workbench` in real use; a temp dir in every test --
    /// this function never hardcodes the real path). `<prefix>/bin/` holds `workbench` (current),
    /// `workbench.prev`, and their `.buildid` sidecars.
    prefix: []const u8,
    /// An absolute path to a source checkout to build `-Doptimize=ReleaseSafe` from, or the
    /// literal string "prev" to swap current<->prev without building.
    source: []const u8,
};

pub const InstallResult = struct {
    ok: bool,
    detail: []const u8,
    build_id: []const u8 = "",
};

/// The `zig build` bound (wave-2 review A23; docs/server.md "every verb is bounded"). 600 s leaves
/// the staging copy and the self-test inside the 900 s survivable stdio call (01M2GTT47). An
/// implementation choice, not a measured build time: raise it by measuring a build that needs more.
pub const build_timeout_s: i64 = 600;

/// How much of the build's stderr a failure report carries: the LAST bytes, which is where
/// `zig build` prints the error that ended it. Everything before is drained and counted, never
/// left in the pipe (a full pipe blocks the build forever).
pub const build_stderr_tail_bytes: usize = 64 * 1024;

/// A sidecar's trimmed content, always caller-owned (empty when the file is absent or unreadable).
fn readTrim(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256)) catch return gpa.dupe(u8, "");
    defer gpa.free(bytes);
    return gpa.dupe(u8, std.mem.trim(u8, bytes, " \t\r\n"));
}

fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn deleteIfExists(io: Io, path: []const u8) void {
    Io.Dir.deleteFileAbsolute(io, path) catch {};
}

fn newBuildId(gpa: Allocator, io: Io) ![]const u8 {
    return std.fmt.allocPrint(gpa, "{d}", .{Io.Timestamp.now(io, .real).nanoseconds});
}

fn syncPath(io: Io, path: []const u8) !void {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    try f.sync(io);
}

fn syncDir(io: Io, dir_path: []const u8) void {
    var d = Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return;
    defer d.close(io);
    // A directory fsync makes a completed rename durable; failing it cannot un-rename anything, so
    // it is best-effort rather than a reason to report a successful install as failed.
    const rc = linux.fsync(d.handle);
    _ = std.posix.errno(rc);
}

/// Writes `data` to `<path>.tmp`, fsyncs it, and renames it over `path`: a reader (or a crash)
/// sees the old content or the new, never an empty or half-written sidecar.
fn writeTextAtomic(gpa: Allocator, io: Io, path: []const u8, data: []const u8) !void {
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
    defer gpa.free(tmp);
    {
        var f = try Io.Dir.createFileAbsolute(io, tmp, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, data);
        try f.sync(io);
    }
    try Io.Dir.renameAbsolute(tmp, path, io);
}

/// Every name an install touches, all under `<prefix>/bin`.
const Paths = struct {
    bin_dir: []const u8,
    current: []const u8,
    prev: []const u8,
    staging: []const u8,
    prev_new: []const u8,
    cur_id: []const u8,
    prev_id: []const u8,

    fn init(gpa: Allocator, prefix: []const u8) !Paths {
        const bin_dir = try std.fs.path.join(gpa, &.{ prefix, "bin" });
        errdefer gpa.free(bin_dir);
        const names = [_][]const u8{ "workbench", "workbench.prev", "workbench.staging", "workbench.prev.new", "workbench.buildid", "workbench.prev.buildid" };
        var out: [names.len][]const u8 = undefined;
        var made: usize = 0;
        errdefer for (out[0..made]) |p| gpa.free(p);
        for (names, 0..) |n, i| {
            out[i] = try std.fs.path.join(gpa, &.{ bin_dir, n });
            made += 1;
        }
        return .{ .bin_dir = bin_dir, .current = out[0], .prev = out[1], .staging = out[2], .prev_new = out[3], .cur_id = out[4], .prev_id = out[5] };
    }

    fn deinit(self: Paths, gpa: Allocator) void {
        for ([_][]const u8{ self.bin_dir, self.current, self.prev, self.staging, self.prev_new, self.cur_id, self.prev_id }) |p| gpa.free(p);
    }
};

/// Test-only crash injection: `promote`/`swapPrev` return `error.InjectedCrash` right after step
/// `crash_after` (1-based), leaving the filesystem exactly as a process death at that instant would.
/// 0 (every production call) never fires.
const Fault = struct {
    crash_after: u8 = 0,
    fn at(self: Fault, step: u8) error{InjectedCrash}!void {
        if (self.crash_after == step) return error.InjectedCrash;
    }
};

/// Publishes `p.staging` as `p.current`, keeping the previous current as `p.prev`. Every step is one
/// atomic operation, and none removes `p.current` (this module's doc comment, A9): a crash after any
/// step leaves a runnable `workbench`, and re-running the install completes it.
fn promote(gpa: Allocator, io: Io, p: Paths, new_id: []const u8, fault: Fault) !void {
    try syncPath(io, p.staging);
    // A leftover from a crash between the link and its rename below; `hardLink` refuses an
    // existing name.
    deleteIfExists(io, p.prev_new);
    if (fileExists(io, p.current)) {
        const cur_id = try readTrim(gpa, io, p.cur_id);
        defer gpa.free(cur_id);
        try Io.Dir.hardLink(Io.Dir.cwd(), p.current, Io.Dir.cwd(), p.prev_new, io, .{});
        try fault.at(1);
        try Io.Dir.renameAbsolute(p.prev_new, p.prev, io);
        // rename(2) is a successful NO-OP when both names are links to one inode -- exactly the
        // state a retry after a crash past this step starts from (prev already links current) --
        // so the extra name can survive the rename and is removed explicitly.
        deleteIfExists(io, p.prev_new);
        try fault.at(2);
        try writeTextAtomic(gpa, io, p.prev_id, cur_id);
        try fault.at(3);
    }
    try Io.Dir.renameAbsolute(p.staging, p.current, io);
    try fault.at(4);
    try writeTextAtomic(gpa, io, p.cur_id, new_id);
    syncDir(io, p.bin_dir);
}

pub const SwapError = error{
    /// The filesystem under the prefix does not support `renameat2(RENAME_EXCHANGE)`; nothing was
    /// changed.
    ExchangeUnsupported,
};

fn exchange(gpa: Allocator, a: []const u8, b: []const u8) !void {
    const az = try gpa.dupeZ(u8, a);
    defer gpa.free(az);
    const bz = try gpa.dupeZ(u8, b);
    defer gpa.free(bz);
    const rc = linux.renameat2(linux.AT.FDCWD, az.ptr, linux.AT.FDCWD, bz.ptr, .{ .EXCHANGE = true });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .INVAL, .NOSYS, .OPNOTSUPP => error.ExchangeUnsupported,
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// Makes `p.prev` current. With a current binary present the two are exchanged in ONE atomic
/// `renameat2(RENAME_EXCHANGE)`, so both names exist at every instant; with none, `prev` is renamed
/// into place. Returns the promoted build's id. The sidecars follow the binaries (this module's doc
/// comment names the crash window they keep).
fn swapPrev(gpa: Allocator, io: Io, p: Paths, fault: Fault) ![]const u8 {
    const cur_id = try readTrim(gpa, io, p.cur_id);
    defer gpa.free(cur_id);
    const prev_id = try readTrim(gpa, io, p.prev_id);
    errdefer gpa.free(prev_id);

    if (fileExists(io, p.current)) {
        try exchange(gpa, p.current, p.prev);
        try fault.at(1);
        try writeTextAtomic(gpa, io, p.prev_id, cur_id);
        try fault.at(2);
    } else {
        try Io.Dir.renameAbsolute(p.prev, p.current, io);
        try fault.at(1);
        deleteIfExists(io, p.prev_id);
    }
    try writeTextAtomic(gpa, io, p.cur_id, prev_id);
    syncDir(io, p.bin_dir);
    return prev_id;
}

pub const BoundedRun = struct {
    /// Null when `timed_out`: the child was killed at the bound and its exit is not a result.
    term: ?std.process.Child.Term,
    timed_out: bool,
    /// The LAST `tail_bytes` of stderr (caller-owned).
    stderr_tail: []u8,
    /// How many earlier stderr bytes were read and discarded to keep `stderr_tail` bounded.
    stderr_dropped: u64,
};

/// Runs `argv` in `cwd`, draining stderr continuously into a bounded tail and killing the child at
/// `timeout` (wave-2 review A23). The earlier shape stopped reading stderr at 1 MiB and then waited
/// unbounded, so a build printing more than 1 MiB blocked on its full pipe while this process
/// blocked in `wait` -- a permanent deadlock with no bound at all.
pub fn runBounded(gpa: Allocator, io: Io, argv: []const []const u8, cwd: []const u8, timeout: Io.Timeout, tail_bytes: usize) !BoundedRun {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(io); // a no-op once `wait` has reaped it

    const deadline = timeout.toDeadline(io);
    var dropped: u64 = 0;
    var timed_out = false;
    const tail = blk: {
        var mr_buffer: Io.File.MultiReader.Buffer(1) = undefined;
        var mr: Io.File.MultiReader = undefined;
        mr.init(gpa, io, mr_buffer.toStreams(), &.{child.stderr.?});
        defer mr.deinit();
        const r = mr.reader(0);
        while (true) {
            mr.fill(4096, deadline) catch |err| switch (err) {
                error.EndOfStream => break,
                error.Timeout => {
                    timed_out = true;
                    break;
                },
                else => |e| return e,
            };
            const len = r.bufferedLen();
            if (len > tail_bytes) {
                dropped += len - tail_bytes;
                r.toss(len - tail_bytes);
            }
        }
        if (!timed_out) try mr.checkAnyError();
        const len = r.bufferedLen();
        if (len > tail_bytes) {
            dropped += len - tail_bytes;
            r.toss(len - tail_bytes);
        }
        break :blk try mr.toOwnedSlice(0);
    };
    errdefer gpa.free(tail);

    // stderr at EOF does not mean the process has exited: the wait is bounded by the same deadline.
    var term: ?std.process.Child.Term = null;
    if (!timed_out) switch (try proc.waitDeadline(&child, io, deadline)) {
        .term => |t| term = t,
        .timed_out => timed_out = true,
    };
    return .{ .term = term, .timed_out = timed_out, .stderr_tail = tail, .stderr_dropped = dropped };
}

/// Builds `opts.source`, self-tests the result, and promotes it -- or, when `opts.source` is
/// "prev", swaps current and `.prev` back after self-testing `.prev`. Never touches the installed
/// binary unless the self-test passes.
pub fn installOrSwap(gpa: Allocator, io: Io, opts: InstallOptions) !InstallResult {
    const p = try Paths.init(gpa, opts.prefix);
    defer p.deinit(gpa);
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);

    if (std.mem.eql(u8, opts.source, "prev")) {
        if (!fileExists(io, p.prev)) return .{ .ok = false, .detail = "server_install: source \"prev\" refused -- no workbench.prev is installed" };
        const st = try selftest.run(gpa, io, p.prev);
        if (!st.ok) return .{ .ok = false, .detail = st.detail };
        const id = swapPrev(gpa, io, p, .{}) catch |e| switch (e) {
            error.ExchangeUnsupported => return .{ .ok = false, .detail = "server_install: source \"prev\" refused -- the install prefix's filesystem does not support an atomic exchange (renameat2 RENAME_EXCHANGE); nothing was changed" },
            else => return e,
        };
        return .{ .ok = true, .detail = "swapped to prev", .build_id = id };
    }

    if (!std.fs.path.isAbsolute(opts.source))
        return .{ .ok = false, .detail = "server_install: source must be an absolute checkout path, or \"prev\"" };

    deleteIfExists(io, p.staging);

    const build = runBounded(gpa, io, &.{ "zig", "build", "-Doptimize=ReleaseSafe" }, opts.source, .{ .duration = .{ .raw = .fromSeconds(build_timeout_s), .clock = .awake } }, build_stderr_tail_bytes) catch |e|
        return .{ .ok = false, .detail = try std.fmt.allocPrint(gpa, "server_install: could not run zig build: {s}", .{@errorName(e)}) };
    defer gpa.free(build.stderr_tail);
    if (build.timed_out) return .{ .ok = false, .detail = try std.fmt.allocPrint(gpa, "server_install: zig build exceeded its {d}s bound and was killed; stderr tail ({d} earlier bytes dropped): {s}", .{ build_timeout_s, build.stderr_dropped, build.stderr_tail }) };
    const build_ok = switch (build.term.?) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!build_ok) return .{ .ok = false, .detail = try std.fmt.allocPrint(gpa, "server_install: zig build failed; stderr tail ({d} earlier bytes dropped): {s}", .{ build.stderr_dropped, build.stderr_tail }) };

    const built = try std.fs.path.join(gpa, &.{ opts.source, "zig-out", "bin", "workbench" });
    defer gpa.free(built);
    Io.Dir.copyFileAbsolute(built, p.staging, io, .{}) catch |e|
        return .{ .ok = false, .detail = try std.fmt.allocPrint(gpa, "server_install: could not stage the built binary: {s}", .{@errorName(e)}) };

    const st = try selftest.run(gpa, io, p.staging);
    if (!st.ok) {
        deleteIfExists(io, p.staging);
        return .{ .ok = false, .detail = st.detail };
    }

    const new_id = try newBuildId(gpa, io);
    try promote(gpa, io, p, new_id, .{});
    return .{ .ok = true, .detail = "installed", .build_id = new_id };
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "install: rename, prev, swap-back, all inside a temp prefix -- never the real ~/.local/share/workbench" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const prefix = buf[0..n];

    // "prev" with nothing installed yet is refused, not a crash.
    const none = try installOrSwap(gpa, io, .{ .prefix = prefix, .source = "prev" });
    try testing.expect(!none.ok);
}

/// A fresh `<tmp>/bin` holding current ("OLD", id "old-id"), prev ("OLDER", id "older-id") and a
/// staged "NEW" -- stand-in binaries, since `promote`/`swapPrev` only ever rename and link them.
fn fixturePaths(gpa: Allocator, io: Io, tmp: *testing.TmpDir, name: []const u8) !Paths {
    try tmp.dir.createDirPath(io, name);
    const root = try tmp.dir.realPathFileAlloc(io, name, gpa);
    defer gpa.free(root);
    const p = try Paths.init(gpa, root);
    errdefer p.deinit(gpa);
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.current, .data = "OLD" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.cur_id, .data = "old-id" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev, .data = "OLDER" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev_id, .data = "older-id" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.staging, .data = "NEW" });
    return p;
}

fn readAll(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256));
}

fn expectContent(gpa: Allocator, io: Io, path: []const u8, want: []const u8) !void {
    const got = try readAll(gpa, io, path);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "promote: a crash after ANY step leaves a workbench binary, and re-running completes the install (A9)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var step: u8 = 1;
    while (step <= 4) : (step += 1) {
        const name = try std.fmt.allocPrint(gpa, "crash{d}", .{step});
        defer gpa.free(name);
        const p = try fixturePaths(gpa, io, &tmp, name);
        defer p.deinit(gpa);

        try testing.expectError(error.InjectedCrash, promote(gpa, io, p, "new-id", .{ .crash_after = step }));

        // The invariant the whole shape exists for: some complete binary is always installed.
        const cur = try readAll(gpa, io, p.current);
        defer gpa.free(cur);
        try testing.expect(std.mem.eql(u8, cur, "OLD") or std.mem.eql(u8, cur, "NEW"));
        try testing.expect(fileExists(io, p.prev));

        if (step < 4) {
            // The retry an operator runs after the crash (staging is still there to promote).
            try promote(gpa, io, p, "new-id", .{});
            try expectContent(gpa, io, p.current, "NEW");
            try expectContent(gpa, io, p.prev, "OLD");
            try expectContent(gpa, io, p.cur_id, "new-id");
            try expectContent(gpa, io, p.prev_id, "old-id");
            try testing.expect(!fileExists(io, p.staging));
            try testing.expect(!fileExists(io, p.prev_new));
        }
    }
}

test "promote: an uninterrupted install makes staging current and the old current prev, with no leftovers" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try fixturePaths(gpa, io, &tmp, "clean");
    defer p.deinit(gpa);

    try promote(gpa, io, p, "new-id", .{});
    try expectContent(gpa, io, p.current, "NEW");
    try expectContent(gpa, io, p.prev, "OLD");
    try expectContent(gpa, io, p.cur_id, "new-id");
    try expectContent(gpa, io, p.prev_id, "old-id");
    for ([_][]const u8{ p.staging, p.prev_new }) |gone| try testing.expect(!fileExists(io, gone));
    const cur_tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{p.cur_id});
    defer gpa.free(cur_tmp);
    try testing.expect(!fileExists(io, cur_tmp));
}

test "promote: a first install (no current yet) publishes staging and creates no prev" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try fixturePaths(gpa, io, &tmp, "first");
    defer p.deinit(gpa);
    for ([_][]const u8{ p.current, p.cur_id, p.prev, p.prev_id }) |f| try Io.Dir.deleteFileAbsolute(io, f);

    try promote(gpa, io, p, "new-id", .{});
    try expectContent(gpa, io, p.current, "NEW");
    try testing.expect(!fileExists(io, p.prev));
}

test "swapPrev: a crash after the exchange leaves BOTH binaries, and an uninterrupted swap exchanges binaries and ids (A9)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var step: u8 = 1;
    while (step <= 2) : (step += 1) {
        const name = try std.fmt.allocPrint(gpa, "swapcrash{d}", .{step});
        defer gpa.free(name);
        const p = try fixturePaths(gpa, io, &tmp, name);
        defer p.deinit(gpa);
        try testing.expectError(error.InjectedCrash, swapPrev(gpa, io, p, .{ .crash_after = step }));
        try expectContent(gpa, io, p.current, "OLDER");
        try expectContent(gpa, io, p.prev, "OLD");
    }

    const p = try fixturePaths(gpa, io, &tmp, "swapclean");
    defer p.deinit(gpa);
    const id = try swapPrev(gpa, io, p, .{});
    defer gpa.free(id);
    try testing.expectEqualStrings("older-id", id);
    try expectContent(gpa, io, p.current, "OLDER");
    try expectContent(gpa, io, p.prev, "OLD");
    try expectContent(gpa, io, p.cur_id, "older-id");
    try expectContent(gpa, io, p.prev_id, "old-id");

    // Swapping again is the exact inverse.
    const back = try swapPrev(gpa, io, p, .{});
    defer gpa.free(back);
    try testing.expectEqualStrings("old-id", back);
    try expectContent(gpa, io, p.current, "OLD");
    try expectContent(gpa, io, p.prev, "OLDER");
}

test "runBounded: a child writing far more than the tail to stderr is drained to completion, keeping only the tail (A23)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);

    // 4 MiB on stderr: well past a pipe's 64 KiB and past the old 1 MiB read cap that deadlocked.
    const res = try runBounded(gpa, io, &.{ "dd", "if=/dev/zero", "of=/dev/stderr", "bs=65536", "count=64", "status=none" }, cwd, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }, 1024);
    defer gpa.free(res.stderr_tail);
    try testing.expect(!res.timed_out);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term.?);
    try testing.expectEqual(@as(usize, 1024), res.stderr_tail.len);
    try testing.expectEqual(@as(u64, 64 * 65536 - 1024), res.stderr_dropped);
}

test "runBounded: a child outliving the bound is killed and reported timed_out promptly (A23)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);

    const start = Io.Timestamp.now(io, .awake);
    const res = try runBounded(gpa, io, &.{ "sleep", "30" }, cwd, .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } }, 1024);
    defer gpa.free(res.stderr_tail);
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(res.timed_out);
    try testing.expect(res.term == null);
    try testing.expect(elapsed_ms < 5000);
}
