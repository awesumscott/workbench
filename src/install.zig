// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `install` -- the build, self-test and promote mechanism behind a server's `server_install` and
//! `server_info` (`docs/server.md` "Registration, install and updates"). An exported package module
//! (Enix 01M2JYY2X): workbench's own `install` mode and `server_install` drive it, and so does Enix's
//! `enixdev`. Everything that differs between servers is a parameter: the binary's name, the build
//! (argv, cwd, environment), and the self-test run against the staged binary. Nothing here names a
//! server, a real prefix or a project path.
//!
//! Under `<prefix>`: `bin/<name>` (current), `bin/<name>.prev`, a `.build.json` sidecar beside each,
//! `stage/` (the build's own install prefix, removed after every build) and `install.lock`.
//!
//! **An install never modifies a running server's file; it renames, after a self-test.** A rename
//! leaves every running server on its old inode; only a new session or an `/mcp` reconnect starts the
//! promoted build. Nothing is renamed unless the staged binary passes the caller's self-test.
//!
//! **Crash-atomic: at every instant of an install or a swap, `<name>` exists.** Renaming current to
//! `.prev` and then staging over current left a gap in which a crash removed the binary every session
//! starts. No step here removes the current name: `promote` hard-links current to `<name>.prev.new`,
//! renames that over `.prev`, then renames staging over current (each an atomic replace); `swapPrev`
//! is one `renameat2(RENAME_EXCHANGE)` for the binaries and one for the sidecars, and a filesystem
//! without the exchange refuses the swap and changes nothing. The staged binary and each sidecar are
//! fsync'd before the rename that publishes them, and the directory after it.
//!
//! **Windows makes the same promises by other means.** A running image's file cannot be replaced or
//! deleted there, only renamed, or unlinked while it has another name, and there is no atomic
//! exchange. `promote` is unchanged in shape because its hard link already gives current a second
//! name before staging is renamed over it. A `prev` that is itself a running image (a session
//! started before the last install) gets a second name `<name>.retired.<n>` and is then replaced, so
//! `prev` is never absent; the retired name is deleted by a later install once that process has exited. `platform.renameExchange` is three
//! renames there (`a` exists throughout, `b` is absent for one step), so `swapPrev` starts by
//! finishing one a crash interrupted (`platform.recoverExchange`).
//!
//! **The build id is the binary's SHA-256.** The question `server_info` exists to answer is whether
//! the running server is the installed build, and only a value both sides compute the same way answers
//! it: the running process hashes `/proc/self/exe` (the inode it started from, even after an install
//! renamed a new file over its name), and the installed and previous binaries are hashed on disk. A
//! compiled-in id and an install-time id are two different numbers for one build. So the sidecar
//! carries what a hash cannot -- the source the build came from -- plus the id it describes, and it is
//! reported only when that id matches the file's hash: the crash window between a binary's rename and
//! its sidecar's reads as `sidecar_mismatch`, never as another build's source.
//!
//! **The build is bounded and runs in its own process group.** It is killed at the bound as a group,
//! so the compiler processes `zig build` spawned die with it rather than running on after the call
//! returns; its stderr is drained continuously into a bounded tail, so a build that prints more than a
//! pipe holds never blocks on it. The build installs into `<prefix>/stage` (its argv ends with that
//! path, as `--prefix`'s value), so the staged file is that build's own output and no concurrent build
//! writing the source tree's `zig-out` can be copied in its place.
//!
//! **One install at a time.** Every install and swap holds an exclusive `flock` on
//! `<prefix>/install.lock`; a second is refused (`install_in_progress`), since both would stage to one
//! name.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const proc = @import("proc");
const platform = @import("platform");

/// Holds the running image's file open (`platform.pinSelfImage`). A server built on this package calls it
/// first thing in `main`, so that `binaries` can name the build it is running after an install has
/// replaced its file's name. Nothing on Linux.
pub const pinSelfImage = platform.pinSelfImage;

/// The default build bound. 600 s leaves the self-test inside the `proc.max_timeout_s` a stdio call measurably
/// survives (Enix 01M2GTT47); the comptime assert below keeps it so. An implementation choice, not a measured build time: raise it by
/// measuring a build that needs more.
pub const default_build_timeout_s: i64 = 600;
comptime {
    std.debug.assert(@as(f64, @floatFromInt(default_build_timeout_s)) < proc.max_timeout_s);
}

/// How much of the build's stderr a failure carries: the LAST bytes, where `zig build` prints the
/// error that ended it.
pub const build_stderr_tail_bytes: usize = 64 * 1024;

/// What the source checkout held when a build started. Each field is null when git could not say (a
/// tarball, an export). `dirty` covers tracked files only: an untracked file is not something a
/// `zig build` names as an input, and a checkout can carry permanent untracked rigs.
pub const SourceInfo = struct {
    commit: ?[]const u8,
    tree: ?[]const u8,
    dirty: ?bool,
};

/// The sidecar beside each binary. `build_id` names the binary it describes, so a reader can tell
/// whether the sidecar and the binary are still a pair.
pub const Sidecar = struct {
    build_id: []const u8,
    source: SourceInfo,
    installed_ms: i64,
};

/// The installed binary's name and the prefix it lives under.
pub const Target = struct {
    /// `<prefix>/bin/` holds the binaries. A caller derives it (`~/.local/share/<name>`); every test
    /// passes a temp dir.
    prefix: []const u8,
    /// `workbench`, `enixdev`: names the binary, its `.prev`, their sidecars and the staged file the
    /// build must leave at `<stage>/bin/<binary_name>`.
    binary_name: []const u8,
};

pub const SelftestResult = struct { ok: bool, detail: []const u8 };

/// The self-test a candidate binary must pass before it is promoted (or swapped back). It is handed
/// an absolute path to an untrusted binary and must bound itself; `context` is the caller's own.
pub const Selftest = struct {
    context: ?*const anyopaque = null,
    run: *const fn (context: ?*const anyopaque, gpa: Allocator, io: Io, binary_path: []const u8) anyerror!SelftestResult,
};

pub const Build = struct {
    /// The build program, e.g. `zig`.
    program: []const u8,
    /// Its arguments. The stage prefix is appended as the last one, so they end with `--prefix`
    /// (e.g. `build -Doptimize=safe --prefix`).
    args: []const []const u8,
    /// The source checkout the build runs in; its git state is the sidecar's `source`.
    cwd: []const u8,
    /// The build's environment; null inherits the calling process's.
    environ_map: ?*const std.process.Environ.Map = null,
    timeout_s: i64 = default_build_timeout_s,
};

pub const Request = union(enum) {
    /// Build, self-test the staged binary, promote it.
    build: Build,
    /// Self-test `.prev` and exchange it with current. Nothing is built.
    prev,
};

/// Every name an install touches.
pub const Paths = struct {
    bin_dir: []const u8,
    current: []const u8,
    prev: []const u8,
    staging: []const u8,
    prev_new: []const u8,
    cur_meta: []const u8,
    prev_meta: []const u8,
    stage_prefix: []const u8,
    lock: []const u8,
    /// The binary's file name; `retired` names start with it (`retired_marker`).
    name: []const u8,

    /// `gpa` is an arena: the paths are never individually freed.
    pub fn init(gpa: Allocator, target: Target) !Paths {
        const bin_dir = try Io.Dir.path.join(gpa, &.{ target.prefix, "bin" });
        const name = target.binary_name;
        return .{
            .bin_dir = bin_dir,
            .current = try Io.Dir.path.join(gpa, &.{ bin_dir, name }),
            .prev = try binPath(gpa, bin_dir, name, ".prev"),
            .staging = try binPath(gpa, bin_dir, name, ".staging"),
            .prev_new = try binPath(gpa, bin_dir, name, ".prev.new"),
            .cur_meta = try binPath(gpa, bin_dir, name, ".build.json"),
            .prev_meta = try binPath(gpa, bin_dir, name, ".prev.build.json"),
            .stage_prefix = try Io.Dir.path.join(gpa, &.{ target.prefix, "stage" }),
            .lock = try Io.Dir.path.join(gpa, &.{ target.prefix, "install.lock" }),
            .name = name,
        };
    }

    fn binPath(gpa: Allocator, bin_dir: []const u8, name: []const u8, suffix: []const u8) ![]const u8 {
        const file = try std.mem.concat(gpa, u8, &.{ name, suffix });
        return Io.Dir.path.join(gpa, &.{ bin_dir, file });
    }
};

// ── filesystem primitives ────────────────────────────────────────────────────────────────────────

fn deleteIfExists(io: Io, path: []const u8) void {
    Io.Dir.deleteFileAbsolute(io, path) catch {};
}

/// The suffix of the name a running `prev` is moved to when it cannot be replaced.
const retired_marker = ".retired.";

/// Deletes every `<name>.retired.<n>` it can: a retired image whose process has exited goes, one still
/// running stays for the next install. Never an error.
fn sweepRetired(gpa: Allocator, io: Io, p: Paths) void {
    var dir = Io.Dir.openDirAbsolute(io, p.bin_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, p.name)) continue;
        if (!std.mem.startsWith(u8, entry.name[p.name.len..], retired_marker)) continue;
        names.append(gpa, gpa.dupe(u8, entry.name) catch continue) catch continue;
    }
    for (names.items) |n| dir.deleteFile(io, n) catch {};
}

/// Test-only seams (never reachable outside `builtin.is_test`): how many of the next renames
/// `renameFile` refuses with `AccessDenied` (the Windows running-image refusal, which Linux never
/// raises), and whether `recoverParked` reports an unrecoverable parked file.
var test_rename_denials: if (builtin.is_test) u8 else void = if (builtin.is_test) 0 else {};
var test_recovery_fails: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

fn renameFile(from: []const u8, to: []const u8) !void {
    if (comptime builtin.is_test) {
        if (test_rename_denials > 0) {
            test_rename_denials -= 1;
            return error.AccessDenied;
        }
    }
    return platform.rename(from, to, false);
}

fn recoverParked(gpa: Allocator, a: []const u8, b: []const u8) !void {
    if (comptime builtin.is_test) {
        if (test_recovery_fails) return error.ExchangeNotRecovered;
    }
    return platform.recoverExchange(gpa, a, b);
}

/// Where `renameOverRetiring` stops for the crash-injection test: after `to` has its second name.
const retire_fault_step: u8 = 5;

/// `from` becomes `to`, replacing it. Where the platform refuses to replace the file at `to`
/// (`AccessDenied`: on Windows, a running image), `to` is first hard-linked to a retired name
/// `<name>.retired.<n>` -- its file then has a second name, which a running image's name may be replaced
/// over -- and `from` is renamed over `to` directly, so `to` is never absent. If the replace is
/// refused again (a read-only file, say), the retired name is removed and the error returned: only an
/// image the second name makes replaceable is retired. A sharing violation (`FileBusy`: an open
/// handle, antivirus) is not retired either, and is returned as it is.
fn renameOverRetiring(gpa: Allocator, io: Io, p: Paths, from: []const u8, to: []const u8, fault: Fault) !void {
    renameFile(from, to) catch |e| switch (e) {
        error.AccessDenied => {
            var n: u32 = 0;
            const retired = while (true) : (n += 1) {
                const candidate = try gpa.print("{s}{s}{d}", .{ p.current, retired_marker, n });
                // A free name is one that does not exist; a stat that fails any other way (a name too
                // long, a permission refusal) is not "taken", and looking on would never end.
                _ = Io.Dir.cwd().statFile(io, candidate, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => break candidate,
                    else => |other| return other,
                };
            };
            try platform.hardLink(to, retired);
            try fault.at(retire_fault_step);
            renameFile(from, to) catch |e2| {
                deleteIfExists(io, retired);
                return e2;
            };
        },
        else => return e,
    };
}

/// The lowercase hex SHA-256 of the file at `path` -- the build id (module doc comment).
pub fn hashFile(io: Io, path: []const u8) ![64]u8 {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    return hashOpenFile(io, f);
}

/// `hashFile` of an open file, read from its start.
pub fn hashOpenFile(io: Io, f: Io.File) ![64]u8 {
    var buf: [64 * 1024]u8 = undefined;
    var r = f.reader(io, &buf);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&chunk) catch return r.err orelse error.ReadFailed;
        if (n == 0) break;
        h.update(chunk[0..n]);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// `hashFile`, allocated; null when the file is absent or unreadable.
pub fn hashOrNull(gpa: Allocator, io: Io, path: []const u8) ?[]const u8 {
    if (!platform.fileExists(io, path)) return null;
    const h = hashFile(io, path) catch return null;
    return gpa.dupe(u8, &h) catch null;
}

fn syncPath(io: Io, path: []const u8) !void {
    // Windows only: `FlushFileBuffers` refuses a handle opened read-only (AccessDenied), which failed
    // every promote there. `fsync(2)` takes a read-only handle, and asking for write access on Linux
    // would fail on a read-only staged file (EACCES) or a running binary (ETXTBSY) for nothing.
    var f = try Io.Dir.cwd().openFile(io, path, .{ .mode = if (builtin.os.tag == .windows) .read_write else .read_only });
    defer f.close(io);
    try f.sync(io);
}

/// Writes `data` to `<path>.tmp`, fsyncs it, and renames it over `path`: a reader (or a crash) sees
/// the old content or the new, never a truncated sidecar.
fn writeTextAtomic(gpa: Allocator, io: Io, path: []const u8, data: []const u8) !void {
    const tmp = try gpa.print("{s}.tmp", .{path});
    {
        var f = try Io.Dir.createFileAbsolute(io, tmp, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, data);
        try f.sync(io);
    }
    try platform.rename(tmp, path, false);
}

/// Test-only crash injection: `promote`/`swapPrev` return `error.InjectedCrash` right after step
/// `crash_after` (1-based; 5 is inside a Windows replace of a running `prev`), leaving the filesystem as a process death at that instant would. 0, every
/// production call, never fires.
const Fault = struct {
    crash_after: u8 = 0,
    fn at(self: Fault, step: u8) error{InjectedCrash}!void {
        if (self.crash_after == step) return error.InjectedCrash;
    }
};

/// Publishes `p.staging` as `p.current`, keeping the previous current (and its sidecar) as `p.prev`.
/// Every step is one atomic operation and none removes `p.current`, so a crash after any step leaves a
/// runnable binary, and re-running the promote completes it. (Windows, a running `p.prev`: `prev` is
/// absent between two of the steps; `prev_new`, a link of current, makes the retry safe.)
fn promote(gpa: Allocator, io: Io, p: Paths, sidecar_json: []const u8, fault: Fault) !void {
    try syncPath(io, p.staging);
    // A leftover from a crash between the link and its rename below; `hardLink` refuses an existing
    // name.
    deleteIfExists(io, p.prev_new);
    if (platform.fileExists(io, p.current)) {
        // An absent sidecar is nothing to carry over; one that exists but cannot be read is an error,
        // not "absent" (it would be dropped from `prev` without a word).
        const cur_meta: ?[]u8 = Io.Dir.cwd().readFileAlloc(io, p.cur_meta, gpa, .limited(64 * 1024)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        try platform.hardLink(p.current, p.prev_new);
        try fault.at(1);
        try renameOverRetiring(gpa, io, p, p.prev_new, p.prev, fault);
        // rename(2) is a successful no-op when both names link one inode -- the state a retry after a
        // crash past this step starts from -- so the extra name can survive and is removed here.
        deleteIfExists(io, p.prev_new);
        try fault.at(2);
        if (cur_meta) |m| try writeTextAtomic(gpa, io, p.prev_meta, m) else deleteIfExists(io, p.prev_meta);
        try fault.at(3);
    }
    try platform.rename(p.staging, p.current, false);
    try fault.at(4);
    try writeTextAtomic(gpa, io, p.cur_meta, sidecar_json);
    platform.syncDir(io, p.bin_dir);
}

/// Makes `p.prev` current. With a current binary present the two are exchanged by `platform.renameExchange`:
/// ONE `renameat2(RENAME_EXCHANGE)` on Linux, so both names exist at every instant; three renames on
/// Windows, where `current` exists at every instant and `prev` is absent between two of them
/// (`platform.recoverExchange` finishes a crash there); with none, `prev` is renamed
/// into place. The sidecars follow the binaries -- exchanged, never rewritten from each other's
/// content, so each keeps the provenance of the binary it was written for.
fn swapPrev(gpa: Allocator, io: Io, p: Paths, fault: Fault) !void {
    const cur_meta_exists = platform.fileExists(io, p.cur_meta);
    const prev_meta_exists = platform.fileExists(io, p.prev_meta);
    if (platform.fileExists(io, p.current)) {
        try platform.renameExchange(gpa, p.current, p.prev);
        try fault.at(1);
        if (cur_meta_exists and prev_meta_exists) {
            try platform.renameExchange(gpa, p.cur_meta, p.prev_meta);
        } else if (prev_meta_exists) {
            try platform.rename(p.prev_meta, p.cur_meta, false);
        } else if (cur_meta_exists) {
            try platform.rename(p.cur_meta, p.prev_meta, false);
        }
        try fault.at(2);
    } else {
        try platform.rename(p.prev, p.current, false);
        try fault.at(1);
        if (prev_meta_exists) {
            try platform.rename(p.prev_meta, p.cur_meta, false);
        } else {
            deleteIfExists(io, p.cur_meta);
        }
    }
    platform.syncDir(io, p.bin_dir);
}

// ── the bounded build ────────────────────────────────────────────────────────────────────────────

pub const BoundedRun = struct {
    /// Null when `timed_out`: the child was killed at the bound and its exit is not a result.
    term: ?std.process.Child.Term,
    timed_out: bool,
    /// The LAST `tail_bytes` of stderr.
    stderr_tail: []u8,
    /// How many earlier stderr bytes were read and discarded to keep `stderr_tail` bounded.
    stderr_dropped: u64,
};

/// Runs `argv` in `cwd` in its OWN process group, draining stderr into a bounded tail, and kills the
/// whole group at `timeout` (module doc comment). `gpa` is an arena: `stderr_tail` is never freed
/// here.
pub fn runBounded(gpa: Allocator, io: Io, argv: []const []const u8, cwd: []const u8, environ_map: ?*const std.process.Environ.Map, timeout: Io.Timeout, tail_bytes: usize) !BoundedRun {
    const run = try proc.runCaptured(gpa, io, argv, .{
        .cwd = cwd,
        .env = environ_map,
        .timeout = timeout,
        .stderr = .{ .tail = tail_bytes },
    });
    // A tail whose start the bound cut inside a UTF-8 character begins past that character's
    // orphaned continuation bytes (counted as dropped), so the cut itself never reads as `lossy`.
    var orphans: usize = 0;
    if (run.stderr_dropped > 0) while (orphans < run.stderr.len and orphans < 3 and (run.stderr[orphans] & 0xC0) == 0x80) : (orphans += 1) {};
    return .{
        .term = run.term,
        .timed_out = run.timed_out,
        .stderr_tail = run.stderr[orphans..],
        .stderr_dropped = run.stderr_dropped + orphans,
    };
}

// ── source provenance ────────────────────────────────────────────────────────────────────────────

/// One line of `git <args>` output in `cwd`, trimmed; null when git fails or cannot run.
pub fn gitOutput(gpa: Allocator, io: Io, cwd: []const u8, args: []const []const u8) ?[]const u8 {
    const argv = std.mem.concat(gpa, []const u8, &.{ &.{"git"}, args }) catch return null;
    const r = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = cwd } }) catch return null;
    switch (r.term) {
        .exited => |c| if (c != 0) return null,
        else => return null,
    }
    return std.mem.trim(u8, r.stdout, " \t\r\n");
}

pub fn sourceInfo(gpa: Allocator, io: Io, root: []const u8) SourceInfo {
    const status = gitOutput(gpa, io, root, &.{ "status", "--porcelain", "--untracked-files=no" });
    return .{
        .commit = gitOutput(gpa, io, root, &.{ "rev-parse", "HEAD" }),
        .tree = gitOutput(gpa, io, root, &.{ "rev-parse", "HEAD^{tree}" }),
        .dirty = if (status) |s| s.len != 0 else null,
    };
}

// ── installOrSwap ────────────────────────────────────────────────────────────────────────────────

pub const BuildFailure = struct {
    timed_out: bool,
    /// The build's exit code; null when it timed out, died on a signal, or could not be started.
    exit_code: ?u8,
    /// The build's stderr tail -- or, when the caller could not prepare the build or it could not be
    /// started, why.
    stderr_tail: []const u8,
    stderr_dropped: u64,
    /// For a JSON front end: `stderr_tail` was not valid UTF-8 and has U+FFFD in place of each
    /// invalid sequence (workbench's `mcp.jsonText` sets it; this module never does).
    lossy: bool = false,
};

pub const Installed = struct {
    /// The promoted binary's path and SHA-256.
    path: []const u8,
    build_id: []const u8,
    source: SourceInfo,
    /// The binary now at `.prev` (the one that was current), or null on a first install.
    prev_build_id: ?[]const u8,
    /// For a JSON front end: `path` (under the install prefix) was not valid UTF-8 (as `BuildFailure`).
    lossy: bool = false,
};

pub const Swapped = struct {
    path: []const u8,
    /// The binary now current (the one that was `.prev`).
    build_id: []const u8,
    prev_build_id: ?[]const u8,
    /// For a JSON front end: `path` was not valid UTF-8 (as `BuildFailure`).
    lossy: bool = false,
};

pub const Outcome = union(enum) {
    installed: Installed,
    swapped: Swapped,
    /// The build failed, exceeded its bound, or could not be started; nothing under the prefix changed.
    build_failed: BuildFailure,
    /// The build succeeded but did not leave `<stage>/bin/<name>` where the promote needs it.
    stage_failed: []const u8,
    /// The staged (or `.prev`) binary failed the self-test; the installed binaries are untouched.
    selftest_failed: []const u8,
    /// A `prev` request with no `<name>.prev` installed.
    no_prev,
    /// A `prev` request on a filesystem with neither `RENAME_EXCHANGE` nor hard links (`error.ExchangeUnsupported`); nothing was changed.
    exchange_unsupported,
    /// Another install holds `<prefix>/install.lock`.
    install_in_progress,
    /// A crashed exchange left a parked file that could not be finished or removed (the text names it);
    /// nothing was changed.
    recovery_failed: []const u8,

    /// True for the two outcomes that changed the installed binary.
    pub fn succeeded(self: Outcome) bool {
        return switch (self) {
            .installed, .swapped => true,
            else => false,
        };
    }
};

/// Builds, self-tests the result, and promotes it -- or, for `.prev`, self-tests `.prev` and swaps it
/// back. Never touches an installed binary unless the self-test passes. `gpa` is an arena the caller
/// owns: nothing allocated here is individually freed.
pub fn installOrSwap(gpa: Allocator, io: Io, target: Target, request: Request, selftest: Selftest) !Outcome {
    const p = try Paths.init(gpa, target);
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);

    var lock_file = try Io.Dir.createFileAbsolute(io, p.lock, .{ .truncate = false });
    defer lock_file.close(io);
    if (!try lock_file.tryLock(io, .exclusive)) return .install_in_progress;
    defer lock_file.unlock(io);

    // Held under the lock, so nothing else is mid-install: an exchange a crash interrupted is finished
    // before either name is read, and retired images of exited processes go.
    for ([_][2][]const u8{ .{ p.current, p.prev }, .{ p.cur_meta, p.prev_meta } }) |pair| {
        recoverParked(gpa, pair[0], pair[1]) catch |e| switch (e) {
            error.ExchangeNotRecovered => return .{ .recovery_failed = try gpa.print("an interrupted exchange left {s}{s} and it can be neither renamed to {s} nor deleted; move or delete it by hand", .{ pair[1], platform.exchange_parked_suffix, pair[1] }) },
            else => return e,
        };
    }
    sweepRetired(gpa, io, p);

    const build = switch (request) {
        .prev => {
            if (!platform.fileExists(io, p.prev)) return .no_prev;
            const st = try selftest.run(selftest.context, gpa, io, p.prev);
            if (!st.ok) return .{ .selftest_failed = st.detail };
            swapPrev(gpa, io, p, .{}) catch |e| switch (e) {
                error.ExchangeUnsupported => return .exchange_unsupported,
                else => return e,
            };
            return .{ .swapped = .{
                .path = p.current,
                .build_id = hashOrNull(gpa, io, p.current) orelse return error.PromotedBinaryUnreadable,
                .prev_build_id = hashOrNull(gpa, io, p.prev),
            } };
        },
        .build => |b| b,
    };

    const source = sourceInfo(gpa, io, build.cwd);

    deleteIfExists(io, p.staging);
    Io.Dir.cwd().deleteTree(io, p.stage_prefix) catch {};
    defer Io.Dir.cwd().deleteTree(io, p.stage_prefix) catch {};

    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{build.program}, build.args, &.{p.stage_prefix} });
    const run = runBounded(gpa, io, argv, build.cwd, build.environ_map, .{ .duration = .{ .raw = .fromSeconds(build.timeout_s), .clock = .awake } }, build_stderr_tail_bytes) catch |e|
        return .{ .build_failed = .{ .timed_out = false, .exit_code = null, .stderr_tail = try gpa.print("could not run the build ({s}): {t}", .{ build.program, e }), .stderr_dropped = 0 } };
    const exit_code: ?u8 = if (run.term) |t| switch (t) {
        .exited => |c| c,
        else => null,
    } else null;
    if (run.timed_out or exit_code == null or exit_code.? != 0) {
        return .{ .build_failed = .{ .timed_out = run.timed_out, .exit_code = exit_code, .stderr_tail = run.stderr_tail, .stderr_dropped = run.stderr_dropped } };
    }

    const built = try Io.Dir.path.join(gpa, &.{ p.stage_prefix, "bin", target.binary_name });
    platform.rename(built, p.staging, false) catch |e|
        return .{ .stage_failed = try gpa.print("the build exited 0 but {s} could not be staged: {t}", .{ built, e }) };

    const st = try selftest.run(selftest.context, gpa, io, p.staging);
    if (!st.ok) {
        deleteIfExists(io, p.staging);
        return .{ .selftest_failed = st.detail };
    }

    const new_id = try gpa.dupe(u8, &(try hashFile(io, p.staging)));
    const sidecar = try std.json.Stringify.valueAlloc(gpa, Sidecar{
        .build_id = new_id,
        .source = source,
        .installed_ms = Io.Timestamp.now(io, .real).toMilliseconds(),
    }, .{});
    try promote(gpa, io, p, sidecar, .{});
    return .{ .installed = .{
        .path = p.current,
        .build_id = new_id,
        .source = source,
        .prev_build_id = hashOrNull(gpa, io, p.prev),
    } };
}

// ── what server_info reads ───────────────────────────────────────────────────────────────────────

pub const BinaryInfo = struct {
    path: []const u8,
    present: bool,
    /// The SHA-256 of the file as it is on disk now; null when absent or unreadable.
    build_id: ?[]const u8,
    /// The build's source, from the sidecar -- only when the sidecar names this very binary.
    source: ?SourceInfo,
    installed_ms: ?i64,
    /// A sidecar exists but describes a different binary (or cannot be parsed): a crash between a
    /// binary's rename and its sidecar's, or a hand-copied binary. The source is then unknown, never
    /// borrowed.
    sidecar_mismatch: bool,
};

pub fn binaryInfo(gpa: Allocator, io: Io, path: []const u8, meta_path: []const u8) BinaryInfo {
    const id = hashOrNull(gpa, io, path);
    var info: BinaryInfo = .{ .path = path, .present = platform.fileExists(io, path), .build_id = id, .source = null, .installed_ms = null, .sidecar_mismatch = false };
    const bytes = Io.Dir.cwd().readFileAlloc(io, meta_path, gpa, .limited(64 * 1024)) catch return info;
    const meta = std.json.parseFromSliceLeaky(Sidecar, gpa, bytes, .{ .ignore_unknown_fields = true }) catch {
        info.sidecar_mismatch = true;
        return info;
    };
    if (id != null and std.mem.eql(u8, meta.build_id, id.?)) {
        info.source = meta.source;
        info.installed_ms = meta.installed_ms;
    } else {
        info.sidecar_mismatch = true;
    }
    return info;
}

pub const RunningInfo = struct {
    /// The running executable's path and SHA-256.
    path: ?[]const u8,
    build_id: ?[]const u8,
};

pub const Binaries = struct {
    running: RunningInfo,
    installed: BinaryInfo,
    prev: BinaryInfo,
    running_is_installed: bool,
    running_is_prev: bool,
};

fn eqlOpt(a: ?[]const u8, b: ?[]const u8) bool {
    return a != null and b != null and std.mem.eql(u8, a.?, b.?);
}

/// Where the running binary's bytes are read from.
pub const RunningImage = union(enum) {
    /// The file this process is running from, however its names have changed since it started
    /// (`platform.openSelfImage`): the one answer that survives an install.
    process,
    /// A file of the caller's choosing (a test's stand-in).
    file: []const u8,
};

/// The running binary alone: `self_exe` is the path to report and `image` says where to hash it from
/// (see `binaries`). For a caller with no install prefix to look under.
pub fn runningInfo(gpa: Allocator, io: Io, self_exe: ?[]const u8, image: RunningImage) !RunningInfo {
    const hashed: ?[64]u8 = switch (image) {
        .file => |path| hashFile(io, path) catch null,
        .process => blk: {
            var f = platform.openSelfImage(io) catch break :blk null;
            defer f.close(io);
            break :blk hashOpenFile(io, f) catch null;
        },
    };
    const id: ?[]const u8 = if (hashed) |h| try gpa.dupe(u8, &h) else null;
    return .{ .path = self_exe, .build_id = id };
}

/// The running, installed and previous binaries, each by hash. `self_exe` is the path to report for
/// the running binary and `image` where its bytes are read from: `.process` in real use, which is the
/// file this process started from even after an install replaced or renamed its name (Linux
/// `/proc/self/exe`, Windows a handle kept open since startup). A test passes a file of its choosing.
pub fn binaries(gpa: Allocator, io: Io, target: Target, self_exe: ?[]const u8, image: RunningImage) !Binaries {
    const p = try Paths.init(gpa, target);
    const running = try runningInfo(gpa, io, self_exe, image);
    const running_id = running.build_id;
    const installed = binaryInfo(gpa, io, p.current, p.cur_meta);
    const prev = binaryInfo(gpa, io, p.prev, p.prev_meta);
    return .{
        .running = running,
        .installed = installed,
        .prev = prev,
        .running_is_installed = eqlOpt(running_id, installed.build_id),
        .running_is_prev = eqlOpt(running_id, prev.build_id),
    };
}

// ── tests: every one inside a tmpDir prefix ──────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

/// A fresh `<tmp>/<name>/bin` holding current ("OLD"), prev ("OLDER") and a staged "NEW", each with a
/// sidecar naming its content's hash -- stand-in binaries, since `promote`/`swapPrev` only rename and
/// link them.
/// The fixture binary's name: runnable where a program is found by its suffix.
const fixture_binary = "srv" ++ ts.exe_suffix;

fn fixturePaths(gpa: Allocator, io: Io, tmp: *testing.TmpDir, name: []const u8) !Paths {
    // `promote` hard-links, which a `\\wsl.localhost` share refuses (`HardLinksUnsupported`); a drive letter works.
    try ts.skipIfUnc(io, tmp.dir);
    try tmp.dir.createDirPath(io, name);
    const root = try tmp.dir.realPathFileAlloc(io, name, gpa);
    const p = try Paths.init(gpa, .{ .prefix = root, .binary_name = fixture_binary });
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.current, .data = "OLD" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.cur_meta, .data = try sidecarFor(gpa, io, p.current, "old") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev, .data = "OLDER" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev_meta, .data = try sidecarFor(gpa, io, p.prev, "older") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.staging, .data = "NEW" });
    return p;
}

/// A sidecar naming `path`'s current hash, with `commit` as its source commit.
fn sidecarFor(gpa: Allocator, io: Io, path: []const u8, commit: []const u8) ![]const u8 {
    const h = try hashFile(io, path);
    return std.json.Stringify.valueAlloc(gpa, Sidecar{ .build_id = &h, .source = .{ .commit = commit, .tree = null, .dirty = false }, .installed_ms = 1 }, .{});
}

fn expectContent(gpa: Allocator, io: Io, path: []const u8, want: []const u8) !void {
    const got = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    try testing.expectEqualStrings(want, got);
}

/// The sidecar at `meta` names the binary at `bin` and records `commit`.
fn expectPair(gpa: Allocator, io: Io, bin: []const u8, meta: []const u8, commit: []const u8) !void {
    const info = binaryInfo(gpa, io, bin, meta);
    try testing.expect(!info.sidecar_mismatch);
    try testing.expectEqualStrings(commit, info.source.?.commit.?);
}

/// A literal `/p/...` path as `Paths` spells it on this platform: the `/p` prefix verbatim, the joined
/// rest with `\` separators on Windows.
fn posixToNative(gpa: Allocator, path: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, path);
    if (ts.is_windows) std.mem.replaceScalar(u8, out[2..], '/', '\\'); // the "/p" prefix is kept as given
    return out;
}

test "Paths: every name derives from the binary name and the prefix" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const p = try Paths.init(arena_state.allocator(), .{ .prefix = "/p", .binary_name = "enixdev" });
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/bin/enixdev"), p.current);
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/bin/enixdev.prev"), p.prev);
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/bin/enixdev.staging"), p.staging);
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/bin/enixdev.prev.new"), p.prev_new);
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/bin/enixdev.build.json"), p.cur_meta);
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/bin/enixdev.prev.build.json"), p.prev_meta);
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/stage"), p.stage_prefix);
    try testing.expectEqualStrings(try posixToNative(arena_state.allocator(), "/p/install.lock"), p.lock);
}

test "promote: a crash after ANY step leaves a binary, and re-running completes the install with binaries and sidecars paired" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var step: u8 = 1;
    while (step <= 4) : (step += 1) {
        const p = try fixturePaths(gpa, io, &tmp, try gpa.print("crash{d}", .{step}));
        const new_meta = try sidecarFor(gpa, io, p.staging, "new");

        try testing.expectError(error.InjectedCrash, promote(gpa, io, p, new_meta, .{ .crash_after = step }));

        // The invariant the whole shape exists for: some complete binary is always installed.
        const cur = try Io.Dir.cwd().readFileAlloc(io, p.current, gpa, .limited(64));
        try testing.expect(std.mem.eql(u8, cur, "OLD") or std.mem.eql(u8, cur, "NEW"));
        try testing.expect(platform.fileExists(io, p.prev));

        if (step < 4) {
            try promote(gpa, io, p, new_meta, .{});
            try expectContent(gpa, io, p.current, "NEW");
            try expectContent(gpa, io, p.prev, "OLD");
            try expectPair(gpa, io, p.current, p.cur_meta, "new");
            try expectPair(gpa, io, p.prev, p.prev_meta, "old");
            try testing.expect(!platform.fileExists(io, p.staging));
            try testing.expect(!platform.fileExists(io, p.prev_new));
        } else {
            // Crashed between the binary's rename and its sidecar's: the sidecar no longer describes
            // the binary, and binaryInfo says so rather than report OLD's source for NEW.
            const info = binaryInfo(gpa, io, p.current, p.cur_meta);
            try testing.expect(info.sidecar_mismatch);
            try testing.expect(info.source == null);
        }
    }
}

test "syncPath: a read-only staged file syncs on Linux (no write access is asked for)" {
    // Windows asks for write access on purpose (`FlushFileBuffers` refuses a read-only handle), so a
    // read-only file is the one case it cannot sync.
    if (ts.is_windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "staged", .data = "NEW", .flags = .{ .permissions = Io.File.Permissions.default_file.setReadOnly(true) } });
    const path = try tmp.dir.realPathFileAlloc(io, "staged", gpa);
    defer gpa.free(path);
    try syncPath(io, path);
}

test "promote: an uninterrupted install makes staging current and the old current prev, with no leftovers; a first install creates no prev" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "clean");
    try promote(gpa, io, p, try sidecarFor(gpa, io, p.staging, "new"), .{});
    try expectContent(gpa, io, p.current, "NEW");
    try expectContent(gpa, io, p.prev, "OLD");
    try expectPair(gpa, io, p.current, p.cur_meta, "new");
    try expectPair(gpa, io, p.prev, p.prev_meta, "old");
    for ([_][]const u8{ p.staging, p.prev_new, try gpa.print("{s}.tmp", .{p.cur_meta}) }) |gone| try testing.expect(!platform.fileExists(io, gone));

    const first = try fixturePaths(gpa, io, &tmp, "first");
    for ([_][]const u8{ first.current, first.cur_meta, first.prev, first.prev_meta }) |f| try Io.Dir.deleteFileAbsolute(io, f);
    try promote(gpa, io, first, try sidecarFor(gpa, io, first.staging, "new"), .{});
    try expectContent(gpa, io, first.current, "NEW");
    try testing.expect(!platform.fileExists(io, first.prev));
    try testing.expect(!platform.fileExists(io, first.prev_meta));
}

test "renameOverRetiring: a retired name that cannot be examined (AccessDenied) is returned, not searched past forever" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (platform.selfUid() == 0) return error.SkipZigTest; // root searches a 000 directory
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "retire-denied");
    // The replace is refused (the seam), and the retired-name candidates sit in a directory that
    // cannot be searched, so no stat of one can say "absent" or "present".
    try tmp.dir.setFilePermissions(io, "retire-denied/bin", @fromBackingInt(@intCast(0)), .{});
    defer tmp.dir.setFilePermissions(io, "retire-denied/bin", @fromBackingInt(@intCast(0o755)), .{}) catch {};
    test_rename_denials = 1;
    defer test_rename_denials = 0;
    try testing.expectError(error.AccessDenied, renameOverRetiring(gpa, io, p, p.staging, p.current, .{}));
}

test "promote: an unreadable current sidecar is an error, not an absent one dropped from prev" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (platform.selfUid() == 0) return error.SkipZigTest; // root reads a 000 file
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "promote-meta");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.staging, .data = "NEW" });
    const meta_rel = try gpa.print("promote-meta/bin/{s}", .{Io.Dir.path.basename(p.cur_meta)});
    try tmp.dir.setFilePermissions(io, meta_rel, @fromBackingInt(@intCast(0)), .{});
    defer tmp.dir.setFilePermissions(io, meta_rel, @fromBackingInt(@intCast(0o644)), .{}) catch {};
    try testing.expectError(error.AccessDenied, promote(gpa, io, p, "{}", .{}));
    try expectContent(gpa, io, p.current, "OLD");
}

test "renameOverRetiring: a replace refused twice removes the retired name, returns the refusal and leaves the target untouched; refused once it retires and replaces" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "retire");
    const retired = try gpa.print("{s}{s}0", .{ p.current, retired_marker });

    test_rename_denials = 2;
    defer test_rename_denials = 0;
    try testing.expectError(error.AccessDenied, renameOverRetiring(gpa, io, p, p.staging, p.current, .{}));
    try testing.expect(!platform.fileExists(io, retired));
    try expectContent(gpa, io, p.current, "OLD");
    try expectContent(gpa, io, p.staging, "NEW");

    // Paired positive: refused once, the retire path runs and the replace lands.
    test_rename_denials = 1;
    try renameOverRetiring(gpa, io, p, p.staging, p.current, .{});
    try expectContent(gpa, io, p.current, "NEW");
    try testing.expect(platform.fileExists(io, retired));
}

test "installOrSwap: a parked exchange file that cannot be recovered reports recovery_failed naming it, changing nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "recovery");
    const target: Target = .{ .prefix = Io.Dir.path.dirname(p.bin_dir).?, .binary_name = fixture_binary };
    var probe: Probe = .{ .gpa = gpa };

    test_recovery_fails = true;
    defer test_recovery_fails = false;
    const out = try installOrSwap(gpa, io, target, .prev, probe.selftest());
    try testing.expect(out == .recovery_failed);
    try testing.expect(std.mem.find(u8, out.recovery_failed, p.prev) != null);
    try testing.expect(std.mem.find(u8, out.recovery_failed, "by hand") != null);
    try expectContent(gpa, io, p.current, "OLD");
    try expectContent(gpa, io, p.prev, "OLDER");
    try testing.expectEqual(@as(usize, 0), probe.seen.items.len);
}

test "promote: a current binary with no sidecar becomes prev, and a stale prev sidecar is removed rather than left describing the wrong binary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "nometa");
    try Io.Dir.deleteFileAbsolute(io, p.cur_meta);
    try testing.expect(platform.fileExists(io, p.prev_meta)); // describes the old prev ("OLDER")
    try promote(gpa, io, p, try sidecarFor(gpa, io, p.staging, "new"), .{});
    try expectContent(gpa, io, p.current, "NEW");
    try expectContent(gpa, io, p.prev, "OLD");
    try testing.expect(!platform.fileExists(io, p.prev_meta));
    try expectPair(gpa, io, p.current, p.cur_meta, "new");
    try testing.expect(binaryInfo(gpa, io, p.prev, p.prev_meta).source == null);
}

test "swapPrev: a crash after either step leaves BOTH binaries exchanged, and an uninterrupted swap exchanges binaries and sidecars and inverts itself" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var step: u8 = 1;
    while (step <= 2) : (step += 1) {
        const p = try fixturePaths(gpa, io, &tmp, try gpa.print("swapcrash{d}", .{step}));
        try testing.expectError(error.InjectedCrash, swapPrev(gpa, io, p, .{ .crash_after = step }));
        try expectContent(gpa, io, p.current, "OLDER");
        try expectContent(gpa, io, p.prev, "OLD");
        // After step 1 the sidecars have not followed yet; the hash check reports it. After step 2
        // they have.
        if (step == 1) try testing.expect(binaryInfo(gpa, io, p.current, p.cur_meta).sidecar_mismatch);
        if (step == 2) try expectPair(gpa, io, p.current, p.cur_meta, "older");
    }

    const p = try fixturePaths(gpa, io, &tmp, "swapclean");
    try swapPrev(gpa, io, p, .{});
    try expectContent(gpa, io, p.current, "OLDER");
    try expectContent(gpa, io, p.prev, "OLD");
    try expectPair(gpa, io, p.current, p.cur_meta, "older");
    try expectPair(gpa, io, p.prev, p.prev_meta, "old");

    try swapPrev(gpa, io, p, .{});
    try expectContent(gpa, io, p.current, "OLD");
    try expectContent(gpa, io, p.prev, "OLDER");
    try expectPair(gpa, io, p.current, p.cur_meta, "old");
    try expectPair(gpa, io, p.prev, p.prev_meta, "older");
}

test "swapPrev: the sidecars are exchanged whole, so fields beyond the build id travel with their binary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "whole");
    const cur_before = try Io.Dir.cwd().readFileAlloc(io, p.cur_meta, gpa, .limited(1 << 16));
    const prev_before = try Io.Dir.cwd().readFileAlloc(io, p.prev_meta, gpa, .limited(1 << 16));
    try swapPrev(gpa, io, p, .{});
    try expectContent(gpa, io, p.prev_meta, cur_before);
    try expectContent(gpa, io, p.cur_meta, prev_before);
}

/// A runnable file at `path` whose bytes are the system sleeper's plus `tag` (so two differ), and a
/// child running from it: the file is that process's image, which Windows will neither replace nor
/// delete.
fn runImage(io: Io, path: []const u8, tag: []const u8) !std.process.Child {
    // A copy keeps the executable bit; the tag, appended, makes two images differ.
    try Io.Dir.copyFileAbsolute(ts.sleep_exe_path, path, io, .{});
    {
        var f = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, tag, (try f.stat(io)).size);
    }
    var argv: [4][]const u8 = undefined;
    return std.process.spawn(io, .{ .argv = ts.sleepArgvExe(&argv, path, 30), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
}

fn retiredCount(io: Io, p: Paths) !usize {
    var dir = try Io.Dir.openDirAbsolute(io, p.bin_dir, .{ .iterate = true });
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.find(u8, e.name, retired_marker) != null) n += 1;
    }
    return n;
}

test "promote with the current AND the previous binary running: the install completes, the running previous image is retired rather than replaced, and a later sweep removes it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "running");
    // Both names are live images: a session started before the last install runs from prev, the
    // server doing this install from current.
    var prev_child = try runImage(io, p.prev, "P");
    defer prev_child.kill(io);
    var cur_child = try runImage(io, p.current, "C");
    defer cur_child.kill(io);
    const cur_id = try hashFile(io, p.current);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.cur_meta, .data = try sidecarFor(gpa, io, p.current, "old") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev_meta, .data = try sidecarFor(gpa, io, p.prev, "older") });

    try promote(gpa, io, p, try sidecarFor(gpa, io, p.staging, "new"), .{});
    try expectContent(gpa, io, p.current, "NEW");
    try expectPair(gpa, io, p.current, p.cur_meta, "new");
    // prev is the build that was current -- the running image's own bytes -- with its sidecar.
    try testing.expectEqualStrings(&cur_id, &(try hashFile(io, p.prev)));
    try expectPair(gpa, io, p.prev, p.prev_meta, "old");
    try testing.expect(!platform.fileExists(io, p.staging));
    try testing.expect(!platform.fileExists(io, p.prev_new));
    // Windows cannot replace the previous running image: it was moved aside. Linux replaced it.
    try testing.expectEqual(@as(usize, if (ts.is_windows) 1 else 0), try retiredCount(io, p));

    // Still running: the sweep removes nothing it cannot. Once it exits, it removes the image.
    sweepRetired(gpa, io, p);
    try testing.expectEqual(@as(usize, if (ts.is_windows) 1 else 0), try retiredCount(io, p));
    prev_child.kill(io);
    sweepRetired(gpa, io, p);
    try testing.expectEqual(@as(usize, 0), try retiredCount(io, p));
}

test "promote over a running prev: a crash after prev gains its retired name leaves prev present, and re-running completes the install" {
    // Windows only: Linux replaces a running prev outright, so there is no such window.
    if (!ts.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "retirecrash");
    var prev_child = try runImage(io, p.prev, "P");
    defer prev_child.kill(io);
    const prev_id = try hashFile(io, p.prev);
    const new_meta = try sidecarFor(gpa, io, p.staging, "new");

    try testing.expectError(error.InjectedCrash, promote(gpa, io, p, new_meta, .{ .crash_after = retire_fault_step }));
    // The rollback target is still there under its own name, and under the retired one.
    try testing.expectEqualStrings(&prev_id, &(try hashFile(io, p.prev)));
    try testing.expectEqual(@as(usize, 1), try retiredCount(io, p));
    try expectContent(gpa, io, p.current, "OLD");

    try promote(gpa, io, p, new_meta, .{});
    try expectContent(gpa, io, p.current, "NEW");
    try expectContent(gpa, io, p.prev, "OLD");
    // The first retired name holds the running image; the retry's own went to a fresh one or was not needed.
    try testing.expect(try retiredCount(io, p) >= 1);
    prev_child.kill(io);
    sweepRetired(gpa, io, p);
    try testing.expectEqual(@as(usize, 0), try retiredCount(io, p));
}

test "swapPrev with both binaries running exchanges them and their sidecars, and swaps back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const p = try fixturePaths(gpa, io, &tmp, "swaprunning");
    var prev_child = try runImage(io, p.prev, "P");
    defer prev_child.kill(io);
    var cur_child = try runImage(io, p.current, "C");
    defer cur_child.kill(io);
    const cur_id = try hashFile(io, p.current);
    const prev_id = try hashFile(io, p.prev);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.cur_meta, .data = try sidecarFor(gpa, io, p.current, "cur") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev_meta, .data = try sidecarFor(gpa, io, p.prev, "prv") });

    try swapPrev(gpa, io, p, .{});
    try testing.expectEqualStrings(&prev_id, &(try hashFile(io, p.current)));
    try testing.expectEqualStrings(&cur_id, &(try hashFile(io, p.prev)));
    try expectPair(gpa, io, p.current, p.cur_meta, "prv");
    try expectPair(gpa, io, p.prev, p.prev_meta, "cur");
    try testing.expect(!platform.fileExists(io, try gpa.print("{s}{s}", .{ p.prev, platform.exchange_parked_suffix })));

    try swapPrev(gpa, io, p, .{});
    try testing.expectEqualStrings(&cur_id, &(try hashFile(io, p.current)));
    try testing.expectEqualStrings(&prev_id, &(try hashFile(io, p.prev)));
}

test "installOrSwap prev: an exchange a crash left between its renames (current replaced, prev absent, its content parked) is finished before the request is read" {
    // Windows only: Linux's exchange is one atomic call and parks nothing.
    if (!ts.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    try ts.skipIfUnc(io, tmp.dir);
    const target: Target = .{ .prefix = try Io.Dir.path.join(gpa, &.{ home, "prefix" }), .binary_name = fixture_binary };
    const p = try Paths.init(gpa, target);
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);
    // The state after step 2 of an exchange of current ("OLD") and prev ("GOOD-OLDER"): current is the
    // old prev, prev absent, the old current parked.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.current, .data = "GOOD-OLDER" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try gpa.print("{s}{s}", .{ p.prev, platform.exchange_parked_suffix }), .data = "GOOD-OLD" });
    var probe: Probe = .{ .gpa = gpa };

    const swapped = try installOrSwap(gpa, io, target, .prev, probe.selftest());
    // Recovery put "GOOD-OLD" back as prev, so the request found one and swapped it in.
    try testing.expect(swapped == .swapped);
    try expectContent(gpa, io, p.current, "GOOD-OLD");
    try expectContent(gpa, io, p.prev, "GOOD-OLDER");
    try testing.expect(!platform.fileExists(io, try gpa.print("{s}{s}", .{ p.prev, platform.exchange_parked_suffix })));
}

test "runBounded: a child writing far more than the tail to stderr is drained to completion, keeping only the tail" {
    // POSIX-only: drives `dd if=/dev/zero of=/dev/stderr`.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);

    // 4 MiB on stderr: far past a pipe's 64 KiB.
    const res = try runBounded(gpa, io, &.{ "dd", "if=/dev/zero", "of=/dev/stderr", "bs=65536", "count=64", "status=none" }, cwd, null, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }, 1024);
    try testing.expect(!res.timed_out);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term.?);
    try testing.expectEqual(@as(usize, 1024), res.stderr_tail.len);
    try testing.expectEqual(@as(u64, 64 * 65536 - 1024), res.stderr_dropped);
}

test "01M2JST7B: runBounded's tail, cut inside a UTF-8 character, starts past the orphaned bytes and counts them dropped; an uncut tail is whole" {
    // POSIX-only: drives `sh -c printf` for exact stderr bytes.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const bound: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };

    // "x€" then ten 'y': 14 bytes; an 11-byte tail starts on the euro sign's last byte.
    const script = "printf 'x\\342\\202\\254yyyyyyyyyy' >&2";
    const cut = try runBounded(gpa, io, &.{ "sh", "-c", script }, cwd, null, bound, 11);
    try testing.expectEqualStrings("yyyyyyyyyy", cut.stderr_tail);
    try testing.expectEqual(@as(u64, 4), cut.stderr_dropped);

    // The paired positive: a bound the whole output fits in keeps the euro sign.
    const whole = try runBounded(gpa, io, &.{ "sh", "-c", script }, cwd, null, bound, 14);
    try testing.expectEqualStrings("x\xe2\x82\xacyyyyyyyyyy", whole.stderr_tail);
    try testing.expectEqual(@as(u64, 0), whole.stderr_dropped);
}

test "runBounded: a timeout with a descendant holding the stderr pipe open returns promptly, the group ended before the tail is taken" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ts.skipIfUnc(io, tmp.dir);
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);

    const start = Io.Timestamp.now(io, .awake);
    const res = try runBounded(gpa, io, ts.descendantArgv(20), cwd, null, .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } }, 1024);
    try testing.expect(res.timed_out);
    try testing.expect(res.term == null);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);
}

test "runBounded: a child outliving the bound is reported timed_out promptly, and the grandchild it spawned dies with its process group" {
    // The rest of this test is POSIX-only (`sh` spawns the grandchild, `/proc/<pid>/stat` reads it);
    // Windows has its own arm: `cmd.exe /c ping` and the Job Object, the grandchild found by its
    // command line in the process table.
    if (builtin.os.tag == .windows) return windowsGrandchildDiesWithGroup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);

    // The shape of `zig build`: a parent that spawned a long-running child of its own.
    const start = Io.Timestamp.now(io, .awake);
    // The pid is written through a temp name and renamed, so the file is whole or absent. The bound
    // leaves a loaded host (a parallel test run) ample time to reach the `wait`.
    const res = try runBounded(gpa, io, &.{ "sh", "-c", "sleep 30 & echo $! > grandchild.tmp && mv grandchild.tmp grandchild.pid; wait" }, cwd, null, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } }, 1024);
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(res.timed_out);
    try testing.expect(res.term == null);
    try testing.expect(elapsed_ms < 10_000);

    const pid_text = tmp.dir.readFileAlloc(io, "grandchild.pid", gpa, .limited(64)) catch |e| {
        std.debug.print("the fixture never recorded its grandchild's pid ({t}) -- the shell did not reach `sleep &` within the bound\n", .{e});
        return e;
    };
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_text, " \n"), 10);
    // SIGKILL is delivered asynchronously; give the kernel a bounded moment to finish the exit.
    var alive = true;
    var last_stat: []const u8 = "";
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        const stat = procStat(gpa, io, pid) catch {
            alive = false;
            break;
        };
        last_stat = stat;
        // A killed grandchild is reparented and reaped by whoever inherits it, so the first poll
        // often finds it as a zombie (Z, or X while being reaped): dead, nothing of it runs. A stat
        // naming no state is a broken probe, never evidence either way.
        const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse {
            std.debug.print("/proc/{d}/stat names no state: \"{s}\"\n", .{ pid, stat });
            return error.UnparsableProcStat;
        };
        if (close_paren + 2 >= stat.len) return error.UnparsableProcStat;
        if (stat[close_paren + 2] == 'Z' or stat[close_paren + 2] == 'X') {
            alive = false;
            break;
        }
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    if (alive) {
        std.debug.print("grandchild pid {d} still running 2 s after the group kill; last stat: \"{s}\"\n", .{ pid, last_stat });
        return error.GrandchildSurvived;
    }
}

/// The pid of a running `ping` whose command line carries `marker` as an argument, or null.
fn pingWithMarker(gpa: Allocator, io: Io, marker: []const u8) !?proc.Pid {
    const procs = try proc.listProcesses(gpa, io);
    defer proc.freeProcesses(gpa, procs);
    for (procs) |p| {
        if (!std.ascii.eqlIgnoreCase(p.name(), ts.sleep_name)) continue;
        for (p.argv) |a| if (std.mem.eql(u8, a, marker)) return p.pid;
    }
    return null;
}

/// Windows arm of "the grandchild dies with its process group": `cmd.exe /c ping -l <marker>` is the
/// child and the ping its grandchild, which `runBounded`'s Job Object kill must end with it. The
/// marker is the ping's payload size, unique to this test, so the process table names the grandchild
/// without the test knowing its pid; a control ping with a second marker proves the lookup finds a
/// live ping at all (an absent grandchild would otherwise pass for a broken lookup).
fn windowsGrandchildDiesWithGroup() !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);

    var control = try std.process.spawn(io, .{ .argv = &.{ "ping", "-n", "31", "-l", "1014", "127.0.0.1" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer control.kill(io);
    var seen_control = false;
    var tries: u32 = 0;
    while (tries < 100 and !seen_control) : (tries += 1) {
        seen_control = (try pingWithMarker(gpa, io, "1014")) != null;
        if (!seen_control) try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    try testing.expect(seen_control);

    const start = Io.Timestamp.now(io, .awake);
    const res = try runBounded(gpa, io, &.{ "cmd.exe", "/c", "ping", "-n", "31", "-l", "1013", "127.0.0.1" }, cwd, null, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } }, 1024);
    try testing.expect(res.timed_out);
    try testing.expect(res.term == null);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);

    // TerminateJobObject ends the processes asynchronously: a bounded moment to finish.
    var alive = true;
    tries = 0;
    while (tries < 100 and alive) : (tries += 1) {
        alive = (try pingWithMarker(gpa, io, "1013")) != null;
        if (alive) try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    try testing.expect(!alive);
    // The control, outside the group, is untouched.
    try testing.expect((try pingWithMarker(gpa, io, "1014")) != null);
}

/// `/proc/<pid>/stat`, read as a stream. procfs reports every file's size as 0, and `readFileAlloc`
/// on it returns an EMPTY slice (measured: a live `sleep`, and a killed zombie, both read back ""),
/// so a state check built on it never sees a state at all. That was the grandchild test's
/// intermittent "still running" failure: the group kill had worked, the first poll found the
/// not-yet-reaped zombie, and the empty read was taken for a live process.
fn procStat(gpa: Allocator, io: Io, pid: std.posix.pid_t) ![]const u8 {
    var f = try Io.Dir.cwd().openFile(io, try gpa.print("/proc/{d}/stat", .{pid}), .{});
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    return r.interface.allocRemaining(gpa, .limited(4096)) catch return r.err orelse error.ReadFailed;
}

test "procStat: a live process's stat names its state (the grandchild check depends on it)" {
    // POSIX-only: reads /proc/<pid>/stat.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const stat = try procStat(arena_state.allocator(), testing.io, proc.selfPid());
    const close_paren = std.mem.findScalarLast(u8, stat, ')') orelse return error.TestUnexpectedResult;
    try testing.expect(close_paren + 2 < stat.len);
    try testing.expect(std.mem.findScalar(u8, "RS", stat[close_paren + 2]) != null);
}

/// A throwaway source checkout with one commit.
fn fixtureCheckout(gpa: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    try tmp.dir.createDirPath(io, "src");
    const root = try tmp.dir.realPathFileAlloc(io, "src", gpa);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try Io.Dir.path.join(gpa, &.{ root, "README" }), .data = "fixture\n" });
    const git_id = [_][]const u8{ "-c", "user.email=install-test@example.com", "-c", "user.name=install test", "-c", "commit.gpgsign=false" };
    for ([_][]const []const u8{
        &.{ "init", "-q" },
        &.{ "add", "README" },
        &(git_id ++ [_][]const u8{ "commit", "-q", "-m", "base" }),
    }) |args| {
        if (gitOutput(gpa, io, root, args) == null) return error.FixtureGitFailed;
    }
    return root;
}

/// A builder standing in for `zig build --prefix <stage>`: records the environment variable
/// `BUILD_MARK` it was given, then installs a stand-in binary whose content is `content` at
/// `<stage>/bin/srv`. `exit_code` nonzero fails the "build" after printing to stderr instead.
fn fakeBuilder(gpa: Allocator, io: Io, dir: []const u8, content: []const u8, exit_code: u8) ![]const []const u8 {
    const script = try Io.Dir.path.join(gpa, &.{ dir, try gpa.print("fake-build-{s}-{d}.sh", .{ content, exit_code }) });
    const body = try gpa.print(
        \\#!/bin/sh
        \\printf '%s\n' "$BUILD_MARK" > "{s}/build-env"
        \\if [ {d} -ne 0 ]; then echo "error: fake compile failure" >&2; exit {d}; fi
        \\mkdir -p "$1/bin" && printf '{s}' > "$1/bin/srv"
        \\
    , .{ dir, exit_code, exit_code, content });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .data = body });
    return gpa.dupe([]const u8, &.{script});
}

/// A stand-in self-test: passes a binary whose content starts with "GOOD", and records every path it
/// was asked about in the `Probe` it is handed.
const Probe = struct {
    seen: std.ArrayList([]const u8) = .empty,
    gpa: Allocator,

    fn selftest(self: *Probe) Selftest {
        return .{ .context = self, .run = run };
    }

    fn run(context: ?*const anyopaque, gpa: Allocator, io: Io, binary_path: []const u8) anyerror!SelftestResult {
        const self: *Probe = @ptrCast(@alignCast(@constCast(context.?)));
        try self.seen.append(self.gpa, try self.gpa.dupe(u8, binary_path));
        const bytes = try Io.Dir.cwd().readFileAlloc(io, binary_path, gpa, .limited(64));
        if (std.mem.startsWith(u8, bytes, "GOOD")) return .{ .ok = true, .detail = "good" };
        return .{ .ok = false, .detail = try gpa.print("not a good binary: {s}", .{bytes}) };
    }
};

test "installOrSwap build: runs the build with the caller's environment and cwd, self-tests the STAGED binary, promotes it with its hash and source; a second install keeps the first as prev" {
    // POSIX-only: the fake builder and fixture checkout are `#!/bin/sh` scripts.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const src = try fixtureCheckout(gpa, io, &tmp);
    var env: std.process.Environ.Map = .init(gpa);
    try env.put("PATH", "/usr/bin:/bin:/usr/local/bin");
    try env.put("BUILD_MARK", "caller-env");
    const target: Target = .{ .prefix = try Io.Dir.path.join(gpa, &.{ home, "prefix" }), .binary_name = "srv" };
    const p = try Paths.init(gpa, target);
    var probe: Probe = .{ .gpa = gpa };

    const first = try installOrSwap(gpa, io, target, .{ .build = .{ .program = "sh", .args = try fakeBuilder(gpa, io, home, "GOOD-1", 0), .cwd = src, .environ_map = &env } }, probe.selftest());
    try testing.expect(first == .installed);
    try testing.expect(first.succeeded());
    // The self-test ran against the staged name, before the promote.
    try testing.expectEqual(@as(usize, 1), probe.seen.items.len);
    try testing.expectEqualStrings(p.staging, probe.seen.items[0]);
    try expectContent(gpa, io, p.current, "GOOD-1");
    try testing.expectEqualStrings(&(try hashFile(io, p.current)), first.installed.build_id);
    try testing.expect(first.installed.prev_build_id == null);
    try testing.expectEqual(@as(?bool, false), first.installed.source.dirty);
    try testing.expectEqualStrings(gitOutput(gpa, io, src, &.{ "rev-parse", "HEAD" }).?, first.installed.source.commit.?);
    try expectContent(gpa, io, try Io.Dir.path.join(gpa, &.{ home, "build-env" }), "caller-env\n");
    try expectPair(gpa, io, p.current, p.cur_meta, first.installed.source.commit.?);
    // The stage is gone; nothing but the promoted names remain.
    try testing.expect(!platform.fileExists(io, p.stage_prefix));
    try testing.expect(!platform.fileExists(io, p.staging));

    const second = try installOrSwap(gpa, io, target, .{ .build = .{ .program = "sh", .args = try fakeBuilder(gpa, io, home, "GOOD-2", 0), .cwd = src, .environ_map = &env } }, probe.selftest());
    try testing.expect(second == .installed);
    try testing.expectEqualStrings(first.installed.build_id, second.installed.prev_build_id.?);
    try expectContent(gpa, io, p.prev, "GOOD-1");
    try expectPair(gpa, io, p.prev, p.prev_meta, first.installed.source.commit.?);
    try expectPair(gpa, io, p.current, p.cur_meta, first.installed.source.commit.?);
}

test "installOrSwap build: a failed build, an unstartable build, a build that stages nothing and a staged binary that fails its self-test all leave the installed binary untouched" {
    // POSIX-only: the fake builders are `#!/bin/sh` scripts and `sh -c`.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const src = try fixtureCheckout(gpa, io, &tmp);
    const target: Target = .{ .prefix = try Io.Dir.path.join(gpa, &.{ home, "prefix" }), .binary_name = "srv" };
    const p = try Paths.init(gpa, target);
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.current, .data = "INSTALLED" });
    var probe: Probe = .{ .gpa = gpa };

    const failed = try installOrSwap(gpa, io, target, .{ .build = .{ .program = "sh", .args = try fakeBuilder(gpa, io, home, "GOOD", 3), .cwd = src } }, probe.selftest());
    try testing.expect(failed == .build_failed);
    try testing.expect(!failed.succeeded());
    try testing.expectEqual(@as(?u8, 3), failed.build_failed.exit_code);
    try testing.expect(std.mem.find(u8, failed.build_failed.stderr_tail, "fake compile failure") != null);
    try expectContent(gpa, io, p.current, "INSTALLED");

    const unstartable = try installOrSwap(gpa, io, target, .{ .build = .{ .program = "/nonexistent/zig", .args = &.{}, .cwd = src } }, probe.selftest());
    try testing.expect(unstartable == .build_failed);
    try testing.expect(std.mem.find(u8, unstartable.build_failed.stderr_tail, "could not run the build") != null);

    const nothing = try installOrSwap(gpa, io, target, .{ .build = .{ .program = "sh", .args = &.{ "-c", "exit 0", "sh" }, .cwd = src } }, probe.selftest());
    try testing.expect(nothing == .stage_failed);

    const refused = try installOrSwap(gpa, io, target, .{ .build = .{ .program = "sh", .args = try fakeBuilder(gpa, io, home, "BAD", 0), .cwd = src } }, probe.selftest());
    try testing.expect(refused == .selftest_failed);
    try testing.expect(std.mem.find(u8, refused.selftest_failed, "BAD") != null);
    try expectContent(gpa, io, p.current, "INSTALLED");
    try testing.expect(!platform.fileExists(io, p.staging));
    try testing.expect(!platform.fileExists(io, p.prev));
    // None of the four got as far as a self-test except the last.
    try testing.expectEqual(@as(usize, 1), probe.seen.items.len);
}

test "installOrSwap build: a build that outlives its bound reports timed_out, leaves the installed binary and prefix unchanged, and its group is gone" {
    // POSIX-only: the build is `sh`, which starts a `sleep` of its own as `zig build` starts compilers.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const src = try fixtureCheckout(gpa, io, &tmp);
    const target: Target = .{ .prefix = try Io.Dir.path.join(gpa, &.{ home, "prefix" }), .binary_name = "srv" };
    const p = try Paths.init(gpa, target);
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.current, .data = "INSTALLED" });
    var probe: Probe = .{ .gpa = gpa };

    const timed = try installOrSwap(gpa, io, target, .{ .build = .{
        .program = "sh",
        .args = &.{ "-c", try gpa.print("echo $$ > '{s}/leader.pid'; exec >&- 2>&-; sleep 30 & wait", .{home}), "sh" },
        .cwd = src,
        .timeout_s = 1,
    } }, probe.selftest());
    try testing.expect(timed == .build_failed);
    try testing.expect(timed.build_failed.timed_out);
    try testing.expect(timed.build_failed.exit_code == null);
    try expectContent(gpa, io, p.current, "INSTALLED");
    try testing.expect(!platform.fileExists(io, p.staging));
    try testing.expect(!platform.fileExists(io, p.prev));
    try testing.expectEqual(@as(usize, 0), probe.seen.items.len);

    // The build's whole group, its `sleep` included, was ended at the bound.
    const pid_text = try tmp.dir.readFileAlloc(io, "leader.pid", gpa, .limited(64));
    const leader = platform.GroupLeader.fromPid(try std.fmt.parseInt(platform.Pid, std.mem.trim(u8, pid_text, " \n"), 10)).?;
    try testing.expect(try ts.groupGoneWithin(io, leader, 30_000));
}

test "installOrSwap prev: no prev refuses; a held install lock refuses a concurrent install and changes nothing; a self-tested prev swaps back; a prev that fails its self-test does not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The install lock and the exchange's hard link both need a drive letter, not a `\\wsl.localhost` share.
    try ts.skipIfUnc(io, tmp.dir);
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const target: Target = .{ .prefix = try Io.Dir.path.join(gpa, &.{ home, "prefix" }), .binary_name = "srv" };
    const p = try Paths.init(gpa, target);
    var probe: Probe = .{ .gpa = gpa };

    try testing.expect(try installOrSwap(gpa, io, target, .prev, probe.selftest()) == .no_prev);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.current, .data = "BROKEN" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev, .data = "GOOD-PREV" });
    const good_id = try hashFile(io, p.prev);

    {
        var holder = try Io.Dir.createFileAbsolute(io, p.lock, .{ .truncate = false });
        defer holder.close(io);
        try holder.lock(io, .exclusive);
        defer holder.unlock(io);
        try testing.expect(try installOrSwap(gpa, io, target, .prev, probe.selftest()) == .install_in_progress);
        try expectContent(gpa, io, p.current, "BROKEN");
        try testing.expectEqual(@as(usize, 0), probe.seen.items.len);
    }

    const swapped = try installOrSwap(gpa, io, target, .prev, probe.selftest());
    try testing.expect(swapped == .swapped);
    try testing.expectEqualStrings(&good_id, swapped.swapped.build_id);
    try testing.expectEqualStrings(p.prev, probe.seen.items[0]);
    try expectContent(gpa, io, p.prev, "BROKEN");

    // Swapping to a prev that fails its self-test is refused, and nothing moves.
    const refused = try installOrSwap(gpa, io, target, .prev, probe.selftest());
    try testing.expect(refused == .selftest_failed);
    try expectContent(gpa, io, p.current, "GOOD-PREV");
}

test "binaries: the running binary's hash, the installed and prev builds with verified sources, and whether the running one is either" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const target: Target = .{ .prefix = try Io.Dir.path.join(gpa, &.{ home, "prefix" }), .binary_name = "srv" };
    const p = try Paths.init(gpa, target);

    // Nothing installed: every field says so, nothing fabricated.
    const running = try Io.Dir.path.join(gpa, &.{ home, "running" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = running, .data = "RUNNING" });
    const empty = try binaries(gpa, io, target, running, .{ .file = running });
    try testing.expect(!empty.installed.present);
    try testing.expect(empty.installed.build_id == null);
    try testing.expect(!empty.installed.sidecar_mismatch);
    try testing.expect(!empty.running_is_installed);
    try testing.expectEqualStrings(&(try hashFile(io, running)), empty.running.build_id.?);

    // The running binary is installed; an older build is prev.
    try Io.Dir.cwd().createDirPath(io, p.bin_dir);
    try Io.Dir.copyFileAbsolute(running, p.current, io, .{});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.cur_meta, .data = try sidecarFor(gpa, io, p.current, "cur") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev, .data = "OLDER" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev_meta, .data = try sidecarFor(gpa, io, p.prev, "older") });

    const info = try binaries(gpa, io, target, running, .{ .file = running });
    try testing.expect(info.running_is_installed);
    try testing.expect(!info.running_is_prev);
    try testing.expectEqualStrings("cur", info.installed.source.?.commit.?);
    try testing.expectEqualStrings("older", info.prev.source.?.commit.?);

    // A sidecar that names another binary, and one that does not parse, both report a mismatch and
    // no source.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.cur_meta, .data = try sidecarFor(gpa, io, p.prev, "older") });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p.prev_meta, .data = "{not json" });
    const mismatched = try binaries(gpa, io, target, running, .{ .file = running });
    try testing.expect(mismatched.installed.sidecar_mismatch and mismatched.installed.source == null);
    try testing.expect(mismatched.prev.sidecar_mismatch and mismatched.prev.source == null);

    // A different binary is running (a session started before the install): neither.
    const other = try Io.Dir.path.join(gpa, &.{ home, "other" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = other, .data = "OTHER" });
    const skew = try binaries(gpa, io, target, other, .{ .file = other });
    try testing.expect(!skew.running_is_installed and !skew.running_is_prev);
}
