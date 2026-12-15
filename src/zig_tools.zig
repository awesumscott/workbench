// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `zig_build` tool (trk `01M9BAFFT`, ruled by `01M9BAEHG`): `zig build` without a shell, with the
//! "one build at a time, never /tmp" rule enforced by the tool instead of by a prompt.
//!
//! **This is deliberately NOT the rejected generic `run_command`** (docs/server.md "Rejected
//! alternatives"). The argv is `zig build <steps...> -D<name>=<value>...` and nothing else: `steps` is a
//! non-empty list and a step starting with `-` is refused before anything runs (a step token that reached
//! zig as a flag could override the cache directory, Enix 01M33S7R5), `options` is a list of
//! `{name, value}` whose name may not be empty, start with `-` or hold `=`. There is no flag field, no
//! argv field and no way to name another program: the program is `zig` from PATH, or `.workbench.json`'s
//! `zig.exe`, and which one ran is in the result.
//!
//! **The lock and the cache come from `.workbench.json`'s `zig` object**, never from the call:
//! `zig.global_cache_dir` is exported as `ZIG_GLOBAL_CACHE_DIR` (a path under `/tmp` or the host's temp
//! directory is refused), and `zig.lock` is a file the call takes an exclusive `Io.File` lock on before
//! starting zig and holds until zig's whole process group has ended. That lock is `flock(2)` on Linux
//! (`LockFileEx` on Windows) inside `std`, exactly what `flock(1)` takes, so `flock <lock> zig build ...`
//! in a shell and a `zig_build` call exclude each other (tested). The wait for it is a `tryLock` poll, not
//! a blocking `lock`, so it counts against `timeout_s` and a cancel ends it. With neither key set there is
//! no lock and no cache override, and the result says so (`lock: null`, `cache.global_source`).
//!
//! **`errors` is a best-effort extraction** of zig's `<file>:<line>:<col>: error: <message>` lines (Enix's
//! `tools/enixdev/zigbuild.zig` `parseZigErrors` is the prior art, read and re-derived, not imported). It
//! never substitutes for `ok`/`exit_code`: an error with no location stays visible in `log_tail`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const Ctx = @import("ctx").Ctx;
const proc = @import("proc");
const platform = @import("platform");
const roots = @import("roots");
const config = @import("config");

/// The part of the build's output a result carries (stdout then stderr, cut on a whole UTF-8 character):
/// where zig's summary and the last errors are. An implementation choice, raised by measuring a real need.
pub const log_tail_bytes: usize = 64 << 10;
/// The most `errors` entries one result carries; past it `truncated` is true.
pub const max_errors: usize = 100;
/// What is kept of each of stdout and stderr to parse errors from and to take `log_tail` from: the LAST
/// this many bytes (zig's summary comes last); a build that prints more loses its earliest output.
pub const capture_bytes: usize = 4 << 20;
/// How often a wait for the lock retries `tryLock` and looks at the deadline and the cancel.
const lock_poll_ms: i64 = 50;

pub const BuildOption = struct {
    name: []const u8,
    value: []const u8,
};

pub const ZigBuildArgs = struct {
    root: []const u8,
    steps: []const []const u8,
    options: []const BuildOption = &.{},
    timeout_s: f64,
};

pub const BuildError = struct {
    file: []const u8,
    line: u32,
    col: u32,
    message: []const u8,
};

pub const ZigInfo = struct {
    /// The program as spawned: `zig` (resolved through PATH) or the configured absolute path.
    exe: []const u8,
    /// `path` or `config`.
    source: []const u8,
};

pub const CacheInfo = struct {
    /// The global cache dir the build ran with: the configured one, else an inherited
    /// `ZIG_GLOBAL_CACHE_DIR`, else null (zig's own default, not chosen by this tool).
    global: ?[]const u8,
    /// The local cache dir: an inherited `ZIG_LOCAL_CACHE_DIR`, else zig's default `<root>/.zig-cache`.
    local: []const u8,
    /// `config`, `environment` or `default`.
    global_source: []const u8,
};

pub const ZigBuildResult = struct {
    ok: bool,
    /// Null when zig never exited with a status (timed out, cancelled, killed by a signal, or never started).
    exit_code: ?i64,
    timed_out: bool,
    cancelled: bool,
    /// False when the call ended while waiting for the lock: zig was never started.
    started: bool,
    duration_ms: i64,
    /// How long the call waited for the lock; 0 with no lock.
    lock_wait_ms: i64,
    /// The lock file held for the build, or null: no `zig.lock` is configured and nothing serialized this call.
    lock: ?[]const u8,
    zig: ZigInfo,
    cache: CacheInfo,
    errors: []const BuildError,
    log_tail: []const u8,
    /// `log_tail` is not the whole output, `errors` is not every error, or the capture dropped earlier output.
    truncated: bool,
    /// The output was not valid UTF-8 and has U+FFFD in place of each invalid sequence (`mcp.jsonText`).
    lossy: bool = false,
};

// ---- argument validation ------------------------------------------------------------------------

fn hasNul(s: []const u8) bool {
    return std.mem.findScalar(u8, s, 0) != null;
}

/// The refusal for a call `ZigBuildArgs`' type cannot rule out, or null. Runs before anything is read or started.
fn validate(arena: Allocator, args: ZigBuildArgs) Allocator.Error!?[]const u8 {
    if (!Io.Dir.path.isAbsolute(args.root)) return try arena.print("root: must be an absolute path to the directory holding build.zig, got '{s}'", .{args.root});
    if (args.steps.len == 0) return "steps: must name at least one step";
    for (args.steps, 0..) |step, i| {
        if (step.len == 0) return try arena.print("steps[{d}]: must not be empty", .{i});
        if (step[0] == '-') return try arena.print("steps[{d}]: '{s}' starts with '-', which zig would read as a flag, not a step name", .{ i, step });
        if (hasNul(step)) return try arena.print("steps[{d}]: must not contain a NUL byte", .{i});
    }
    for (args.options, 0..) |opt, i| {
        if (opt.name.len == 0) return try arena.print("options[{d}].name: must not be empty", .{i});
        if (opt.name[0] == '-') return try arena.print("options[{d}].name: '{s}' starts with '-'; give the name without -D", .{ i, opt.name });
        if (std.mem.findScalar(u8, opt.name, '=') != null) return try arena.print("options[{d}].name: '{s}' holds '='; the value is its own field", .{ i, opt.name });
        if (hasNul(opt.name) or hasNul(opt.value)) return try arena.print("options[{d}]: name and value must not contain a NUL byte", .{i});
    }
    if (!(args.timeout_s > 0)) return "timeout_s: must be positive";
    if (args.timeout_s > proc.max_timeout_s) return try arena.print("timeout_s: exceeds the {d} s cap", .{proc.max_timeout_s});
    return null;
}

fn buildArgv(arena: Allocator, exe: []const u8, args: ZigBuildArgs) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, exe);
    try argv.append(arena, "build");
    try argv.appendSlice(arena, args.steps);
    for (args.options) |opt| try argv.append(arena, try arena.print("-D{s}={s}", .{ opt.name, opt.value }));
    return argv.items;
}

// ---- the environment and the cache dir ----------------------------------------------------------

fn wholeEntries(r: platform.BoundedRead) []const u8 {
    if (!r.truncated) return r.bytes;
    return r.bytes[0..(std.mem.findScalarLast(u8, r.bytes, 0) orelse 0)];
}

/// The build's environment: this process's own, plus `ZIG_GLOBAL_CACHE_DIR` when one is configured.
fn buildEnvFrom(gpa: Allocator, inherited: ?[]const u8, global_cache_dir: ?[]const u8) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(gpa);
    errdefer map.deinit();
    if (inherited) |text| {
        var it = std.mem.splitScalar(u8, text, 0);
        while (it.next()) |entry| {
            if (entry.len == 0) continue;
            const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
            try map.put(entry[0..eq], entry[eq + 1 ..]);
        }
    }
    if (global_cache_dir) |dir| try map.put("ZIG_GLOBAL_CACHE_DIR", dir);
    return map;
}

fn isPathSep(c: u8) bool {
    return std.mem.findScalar(u8, roots.path_seps, c) != null;
}

fn samePathText(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// True when `path` is `dir` or lies beneath it (component-wise, so `/tmpfoo` is not under `/tmp`).
fn isUnder(path: []const u8, dir: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, roots.path_seps);
    if (d.len == 0 or path.len < d.len) return false;
    if (!samePathText(path[0..d.len], d)) return false;
    return path.len == d.len or isPathSep(path[d.len]);
}

/// `path` as the file system sees it: symlinks resolved as far as the path exists, the rest kept
/// (`roots.resolveRoot`); the path itself when it cannot be resolved.
fn realOr(io: Io, arena: Allocator, path: []const u8) []const u8 {
    return roots.resolveRoot(io, arena, path) catch path;
}

/// Whether `path` is under `/tmp`, `/var/tmp` or one of the host's temp directories (`TMPDIR`, `TEMP`, `TMP` of
/// `env`). Judged both as written and with symlinks resolved on each side, so a link into `/tmp` and a temp dir
/// that is itself a link are both caught.
fn underTempDir(io: Io, arena: Allocator, path: []const u8, env: *const std.process.Environ.Map) Allocator.Error!bool {
    const candidates = [_][]const u8{ path, realOr(io, arena, path) };
    var temps: std.ArrayList([]const u8) = .empty;
    try temps.appendSlice(arena, &.{ "/tmp", "/var/tmp" });
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| {
        if (env.get(name)) |dir| if (dir.len != 0) try temps.append(arena, dir);
    }
    for (temps.items) |t| {
        const real_t = realOr(io, arena, t);
        for (candidates) |c| if (isUnder(c, t) or isUnder(c, real_t)) return true;
    }
    return false;
}

fn homeOf(env: *const std.process.Environ.Map) ?[]const u8 {
    const home = env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return null;
    return if (home.len != 0 and Io.Dir.path.isAbsolute(home)) home else null;
}

/// `path` with a leading `~/` replaced by the home directory; an absolute path as is. Null when the path is
/// home-relative and the home directory is unset or not absolute. The result has no `..` segment (the config
/// parser refused those) as long as home has none; a home that does is refused the same way.
fn expandHome(arena: Allocator, env: *const std.process.Environ.Map, path: []const u8) Allocator.Error!?[]const u8 {
    if (!config.isHomeRelative(path)) return path;
    const home = homeOf(env) orelse return null;
    const joined = try Io.Dir.path.join(arena, &.{ home, path[2..] });
    var it = std.mem.splitAny(u8, joined, roots.path_seps);
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return null;
    return joined;
}

// ---- the lock -----------------------------------------------------------------------------------

const Held = struct { file: Io.File, wait_ms: i64 };
const LockOutcome = union(enum) { held: Held, timed_out: i64, cancelled: i64, failed: []const u8 };

fn elapsedMs(io: Io, start: Io.Timestamp) i64 {
    return start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
}

/// Takes the exclusive lock on `path` (created if absent, its directory too), polling `tryLock` until it is
/// held, `total_ms` since `start` have passed, or `cancel` asks to stop. The returned file is the lock:
/// `unlock` and `close` it once the build's group has ended.
fn acquireLock(io: Io, arena: Allocator, path: []const u8, start: Io.Timestamp, total_ms: i64, cancel: *const mcp.Cancel) Allocator.Error!LockOutcome {
    if (Io.Dir.path.dirname(path)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch {};
    const file = Io.Dir.createFileAbsolute(io, path, .{ .truncate = false }) catch |e|
        return .{ .failed = try arena.print("cannot open the lock file '{s}' ({s}); .workbench.json zig.lock", .{ path, @errorName(e) }) };
    while (true) {
        const got = file.tryLock(io, .exclusive) catch |e| {
            file.close(io);
            return .{ .failed = try arena.print("cannot lock '{s}' ({s})", .{ path, @errorName(e) }) };
        };
        if (got) return .{ .held = .{ .file = file, .wait_ms = elapsedMs(io, start) } };
        if (cancel.isRequested()) {
            file.close(io);
            return .{ .cancelled = elapsedMs(io, start) };
        }
        const left = total_ms - elapsedMs(io, start);
        if (left <= 0) {
            file.close(io);
            return .{ .timed_out = elapsedMs(io, start) };
        }
        Io.sleep(io, .fromMilliseconds(@min(lock_poll_ms, left)), .awake) catch {};
    }
}

// ---- output: errors and the tail ----------------------------------------------------------------

/// Zig's `<file>:<line>:<col>: error: <message>` lines out of `text`. Split OUTWARD from the marker: `<file>` is
/// everything left of the last two colons before it, so a path holding a colon still parses. A line with no
/// location (a bare `error: ...`, a `note:`) is skipped; it stays in the log. `more` is set when `max_errors`
/// cut the list.
fn parseZigErrors(arena: Allocator, text: []const u8) Allocator.Error!struct { errors: []const BuildError, more: bool } {
    var out: std.ArrayList(BuildError) = .empty;
    const marker = ": error: ";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const idx = std.mem.find(u8, line, marker) orelse continue;
        const loc = line[0..idx];
        const col_sep = std.mem.findScalarLast(u8, loc, ':') orelse continue;
        const rest = loc[0..col_sep];
        const line_sep = std.mem.findScalarLast(u8, rest, ':') orelse continue;
        const line_no = std.fmt.parseInt(u32, rest[line_sep + 1 ..], 10) catch continue;
        const col_no = std.fmt.parseInt(u32, loc[col_sep + 1 ..], 10) catch continue;
        if (out.items.len == max_errors) return .{ .errors = out.items, .more = true };
        try out.append(arena, .{ .file = rest[0..line_sep], .line = line_no, .col = col_no, .message = line[idx + marker.len ..] });
    }
    return .{ .errors = out.items, .more = false };
}

/// The last `max` bytes of `bytes`, starting on a whole UTF-8 character.
fn utf8Suffix(bytes: []const u8, max: usize) []const u8 {
    if (bytes.len <= max) return bytes;
    var start = bytes.len - max;
    while (start < bytes.len and (bytes[start] & 0xC0) == 0x80) start += 1;
    return bytes[start..];
}

/// stdout, then stderr (separate pipes, so their interleaving is not kept), joined on a newline.
fn combine(arena: Allocator, stdout: []const u8, stderr: []const u8) Allocator.Error![]const u8 {
    if (stdout.len == 0) return arena.dupe(u8, stderr);
    if (stderr.len == 0) return arena.dupe(u8, stdout);
    const sep: []const u8 = if (stdout[stdout.len - 1] == '\n') "" else "\n";
    return std.mem.concat(arena, u8, &.{ stdout, sep, stderr });
}

// ---- the handler --------------------------------------------------------------------------------

fn refused(msg: []const u8) mcp.Outcome {
    return mcp.Outcome.err(msg);
}

fn isDirectory(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true }) catch return false;
    return st.kind == .directory;
}

fn zigBuildHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ZigBuildArgs, cancel: *const mcp.Cancel) mcp.Outcome {
    return zigBuild(gpa, io, arena, args, cancel) catch |e| switch (e) {
        error.OutOfMemory => mcp.Outcome.err("oom"),
        else => mcp.Outcome.err(arena.print("zig_build failed: {s}", .{@errorName(e)}) catch "zig_build failed"),
    };
}

fn zigBuild(gpa: Allocator, io: Io, arena: Allocator, args: ZigBuildArgs, cancel: *const mcp.Cancel) !mcp.Outcome {
    const block = try platform.environBlock(gpa, io);
    defer if (block) |b| gpa.free(b.bytes);
    return zigBuildWithEnv(gpa, io, arena, args, cancel, if (block) |b| wholeEntries(b) else null);
}

/// `zigBuild` over an explicit inherited environment (a NUL-separated `KEY=VALUE` block), so a test can
/// give it a `HOME` of its own and an inherited `ZIG_GLOBAL_CACHE_DIR` without touching this process's.
fn zigBuildWithEnv(gpa: Allocator, io: Io, arena: Allocator, args: ZigBuildArgs, cancel: *const mcp.Cancel, inherited: ?[]const u8) !mcp.Outcome {
    if (try validate(arena, args)) |msg| return refused(msg);
    const start = Io.Timestamp.now(io, .awake);

    if (!isDirectory(io, args.root)) return refused(try arena.print("root '{s}' is not an existing directory", .{args.root}));
    const root_real = try roots.resolveRoot(io, arena, args.root);

    const cfg_raw: config.ZigConfig = switch (try config.loadProjectConfigForRoot(io, gpa, root_real)) {
        .invalid => |p| {
            defer p.deinit(gpa);
            return refused(try arena.print("{f}", .{p}));
        },
        .ok => |c| blk: {
            defer c.deinit(gpa);
            // Copied to the arena: `c` is gone at the end of this block, the call still needs these.
            break :blk .{
                .exe = if (c.zig.exe) |s| try arena.dupe(u8, s) else null,
                .global_cache_dir = if (c.zig.global_cache_dir) |s| try arena.dupe(u8, s) else null,
                .lock = if (c.zig.lock) |s| try arena.dupe(u8, s) else null,
            };
        },
    };

    var env = try buildEnvFrom(gpa, inherited, null);
    defer env.deinit();

    // `~/` forms are expanded from the home directory, then judged like any absolute path.
    var cfg = cfg_raw;
    inline for (.{ "exe", "global_cache_dir", "lock" }) |key| {
        if (@field(cfg, key)) |raw| {
            @field(cfg, key) = (try expandHome(arena, &env, raw)) orelse
                return refused(try arena.print("config .workbench.json (key 'zig.{s}'): '{s}' needs {s} set to an absolute path to expand '~/'", .{ key, raw, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME" }));
        }
    }

    if (cfg.global_cache_dir) |dir| {
        if (try underTempDir(io, arena, dir, &env))
            return refused(try arena.print("config .workbench.json (key 'zig.global_cache_dir'): '{s}' is under /tmp or the system temp directory; a build cache must not live there", .{dir}));
        try env.put("ZIG_GLOBAL_CACHE_DIR", dir);
    } else if (env.get("ZIG_GLOBAL_CACHE_DIR")) |dir| {
        if (try underTempDir(io, arena, dir, &env))
            return refused(try arena.print("the inherited ZIG_GLOBAL_CACHE_DIR '{s}' is under /tmp or the system temp directory; a build cache must not live there (set .workbench.json zig.global_cache_dir to override it)", .{dir}));
    }

    const exe = cfg.exe orelse "zig";
    const zig_info: ZigInfo = .{ .exe = exe, .source = if (cfg.exe != null) "config" else "path" };
    const global: ?[]const u8 = cfg.global_cache_dir orelse env.get("ZIG_GLOBAL_CACHE_DIR");
    const cache: CacheInfo = .{
        .global = global,
        .local = env.get("ZIG_LOCAL_CACHE_DIR") orelse try Io.Dir.path.join(arena, &.{ root_real, ".zig-cache" }),
        .global_source = if (cfg.global_cache_dir != null) "config" else if (global != null) "environment" else "default",
    };

    // Clamped before the float->int conversion: an out-of-range f64 would panic in @intFromFloat.
    const total_ms: i64 = @intFromFloat(std.math.clamp(args.timeout_s * 1000.0, 0, 86_400_000));

    var lock_file: ?Io.File = null;
    defer if (lock_file) |f| {
        f.unlock(io);
        f.close(io);
    };
    var lock_wait_ms: i64 = 0;
    if (cfg.lock) |lock_path| {
        switch (try acquireLock(io, arena, lock_path, start, total_ms, cancel)) {
            .held => |h| {
                lock_file = h.file;
                lock_wait_ms = h.wait_ms;
            },
            .timed_out => |ms| return try finish(arena, .{ .timed_out = true, .started = false, .duration_ms = ms, .lock_wait_ms = ms, .lock = lock_path, .zig = zig_info, .cache = cache }),
            .cancelled => |ms| return try finish(arena, .{ .cancelled = true, .started = false, .duration_ms = ms, .lock_wait_ms = ms, .lock = lock_path, .zig = zig_info, .cache = cache }),
            .failed => |msg| return refused(msg),
        }
    }

    const left_ms = total_ms - elapsedMs(io, start);
    if (left_ms <= 0) return try finish(arena, .{ .timed_out = true, .started = false, .duration_ms = elapsedMs(io, start), .lock_wait_ms = lock_wait_ms, .lock = cfg.lock, .zig = zig_info, .cache = cache });

    const argv = try buildArgv(arena, exe, args);
    const run = proc.runCaptured(gpa, io, argv, .{
        .cwd = root_real,
        .env = &env,
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } },
        .stdout = .{ .tail = capture_bytes },
        .stderr = .{ .tail = capture_bytes },
        .cancel = .of(cancel),
    }) catch |e| switch (e) {
        error.FileNotFound => return refused(try arena.print("the zig executable '{s}' was not found ({s})", .{ exe, if (cfg.exe != null) "from .workbench.json zig.exe" else "looked up on PATH" })),
        else => return e,
    };
    defer run.deinit(gpa);

    const exit_code: ?i64 = if (run.term) |t| switch (t) {
        .exited => |c| @as(i64, c),
        else => null,
    } else null;
    const log = try combine(arena, run.stdout, run.stderr);
    const parsed = try parseZigErrors(arena, log);
    const tail = utf8Suffix(log, log_tail_bytes);
    return try finish(arena, .{
        .ok = exit_code != null and exit_code.? == 0 and !run.timed_out and !run.cancelled,
        .exit_code = exit_code,
        .timed_out = run.timed_out,
        .cancelled = run.cancelled,
        .started = true,
        .duration_ms = elapsedMs(io, start),
        .lock_wait_ms = lock_wait_ms,
        .lock = cfg.lock,
        .zig = zig_info,
        .cache = cache,
        .errors = parsed.errors,
        .log_tail = tail,
        .truncated = run.anyDropped() or tail.len < log.len or parsed.more,
    });
}

const Partial = struct {
    ok: bool = false,
    exit_code: ?i64 = null,
    timed_out: bool = false,
    cancelled: bool = false,
    started: bool,
    duration_ms: i64,
    lock_wait_ms: i64,
    lock: ?[]const u8,
    zig: ZigInfo,
    cache: CacheInfo,
    errors: []const BuildError = &.{},
    log_tail: []const u8 = "",
    truncated: bool = false,
};

fn finish(arena: Allocator, p: Partial) Allocator.Error!mcp.Outcome {
    return mcp.Outcome.ok(try mcp.jsonText(arena, ZigBuildResult{
        .ok = p.ok,
        .exit_code = p.exit_code,
        .timed_out = p.timed_out,
        .cancelled = p.cancelled,
        .started = p.started,
        .duration_ms = p.duration_ms,
        .lock_wait_ms = p.lock_wait_ms,
        .lock = p.lock,
        .zig = p.zig,
        .cache = p.cache,
        .errors = p.errors,
        .log_tail = p.log_tail,
        .truncated = p.truncated,
    }));
}

pub const tool_table = [_]mcp.Tool(Ctx){
    mcp.def(
        Ctx,
        ZigBuildArgs,
        "zig_build",
        "Runs `zig build <steps...> -D<name>=<value>...` with `root` as the working directory (the directory " ++
            "holding build.zig) -- never a shell and never another flag: a step starting with '-' is refused " ++
            "before anything runs, and an option name may not be empty, start with '-' or hold '='. The project's " ++
            ".workbench.json `zig` object supplies the rest: `global_cache_dir` (exported as ZIG_GLOBAL_CACHE_DIR; " ++
            "under /tmp is refused), `lock` (an exclusive file lock held for the whole build, shared with " ++
            "flock(1), so only one build runs at a time across every server and shell; waiting for it counts " ++
            "against `timeout_s`) and `exe` (instead of `zig` from PATH). With none of them set there is no lock " ++
            "and no cache override, and the result says so. " ++
            std.fmt.comptimePrint("`timeout_s` is required and capped at {d} s; a timeout or a cancel ends the whole " ++
                "process group and is a result (timed_out / cancelled), never an error. The result carries ok, " ++
                "exit_code, duration_ms, lock_wait_ms, which zig ran, the cache dirs used, `errors` parsed from " ++
                "zig's `file:line:col: error:` lines (best effort: ok and exit_code decide, and an error with no " ++
                "location is only in log_tail) and `log_tail`, the last output.", .{proc.max_timeout_s}),
        .{ .read_only = false, .destructive = false },
        zigBuildHandler,
    ),
};

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;
const ts = @import("test_support");

fn expectRefusal(args: ZigBuildArgs, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const msg = (try validate(arena_state.allocator(), args)) orelse {
        std.debug.print("accepted, expected refusal \"{s}\"\n", .{expected});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqualStrings(expected, msg);
}

const ok_steps: []const []const u8 = &.{"test"};

test "tool_table: one entry named zig_build, not read-only, lock none" {
    try testing.expectEqual(@as(usize, 1), tool_table.len);
    try testing.expectEqualStrings("zig_build", tool_table[0].name);
    try testing.expect(!tool_table[0].annotations.read_only);
    try testing.expectEqual(mcp.Annotations.Locking.none, tool_table[0].annotations.lock);
    try testing.expectEqual(mcp.Annotations.Cancelability.cancelable, tool_table[0].annotations.cancel);
}

test "validate: a step starting with '-' is refused before anything runs, however it is spelled" {
    const root = if (builtin.os.tag == .windows) "C:\\p" else "/p";
    try expectRefusal(.{ .root = root, .steps = &.{"--cache-dir"}, .timeout_s = 5 }, "steps[0]: '--cache-dir' starts with '-', which zig would read as a flag, not a step name");
    try expectRefusal(.{ .root = root, .steps = &.{ "test", "-p" }, .timeout_s = 5 }, "steps[1]: '-p' starts with '-', which zig would read as a flag, not a step name");
    try expectRefusal(.{ .root = root, .steps = &.{"--"}, .timeout_s = 5 }, "steps[0]: '--' starts with '-', which zig would read as a flag, not a step name");
    try expectRefusal(.{ .root = root, .steps = &.{""}, .timeout_s = 5 }, "steps[0]: must not be empty");
    try expectRefusal(.{ .root = root, .steps = &.{}, .timeout_s = 5 }, "steps: must name at least one step");
    // Paired positive.
    try testing.expect((try validate(testing.allocator, .{ .root = root, .steps = ok_steps, .timeout_s = 5 })) == null);
}

test "validate: option names that are empty, start with '-' or hold '=' are refused; an empty value is fine" {
    const root = if (builtin.os.tag == .windows) "C:\\p" else "/p";
    try expectRefusal(.{ .root = root, .steps = ok_steps, .options = &.{.{ .name = "", .value = "x" }}, .timeout_s = 5 }, "options[0].name: must not be empty");
    try expectRefusal(.{ .root = root, .steps = ok_steps, .options = &.{.{ .name = "-Dx", .value = "1" }}, .timeout_s = 5 }, "options[0].name: '-Dx' starts with '-'; give the name without -D");
    try expectRefusal(.{ .root = root, .steps = ok_steps, .options = &.{ .{ .name = "ok", .value = "1" }, .{ .name = "a=b", .value = "1" } }, .timeout_s = 5 }, "options[1].name: 'a=b' holds '='; the value is its own field");
    try testing.expect((try validate(testing.allocator, .{ .root = root, .steps = ok_steps, .options = &.{ .{ .name = "optimize", .value = "ReleaseSafe" }, .{ .name = "flag", .value = "" } }, .timeout_s = 5 })) == null);
}

test "validate: root must be absolute; timeout_s is bounded" {
    try expectRefusal(.{ .root = "rel", .steps = ok_steps, .timeout_s = 5 }, "root: must be an absolute path to the directory holding build.zig, got 'rel'");
    const root = if (builtin.os.tag == .windows) "C:\\p" else "/p";
    try expectRefusal(.{ .root = root, .steps = ok_steps, .timeout_s = -1 }, "timeout_s: must be positive");
    try expectRefusal(.{ .root = root, .steps = ok_steps, .timeout_s = 0 }, "timeout_s: must be positive");
    try expectRefusal(.{ .root = root, .steps = ok_steps, .timeout_s = proc.max_timeout_s + 1 }, std.fmt.comptimePrint("timeout_s: exceeds the {d} s cap", .{proc.max_timeout_s}));
}

test "buildArgv: exactly zig build, the steps, then -Dname=value per option" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgv(arena_state.allocator(), "zig", .{ .root = "/p", .steps = &.{ "test", "check" }, .options = &.{ .{ .name = "target", .value = "x86_64-windows-gnu" }, .{ .name = "v", .value = "a b" } }, .timeout_s = 1 });
    try testing.expectEqual(@as(usize, 6), argv.len);
    for ([_][]const u8{ "zig", "build", "test", "check", "-Dtarget=x86_64-windows-gnu", "-Dv=a b" }, argv) |want, got| try testing.expectEqualStrings(want, got);
}

test "underTempDir: /tmp, /var/tmp and the environment's temp dirs, component-wise" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", "/var/scratch/t/");
    try testing.expect(try underTempDir(io, arena, "/tmp", &env));
    try testing.expect(try underTempDir(io, arena, "/tmp/zig-cache", &env));
    try testing.expect(try underTempDir(io, arena, "/var/tmp/zig-cache", &env));
    try testing.expect(try underTempDir(io, arena, "/var/scratch/t/x/y", &env));
    try testing.expect(!try underTempDir(io, arena, "/tmpfoo/cache", &env));
    try testing.expect(!try underTempDir(io, arena, "/home/u/.cache/zig", &env));
    try testing.expect(!try underTempDir(io, arena, "/var/scratch/tt", &env));
}

test "underTempDir: a symlink into /tmp is judged by where it leads, existing or not beneath it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const link = try fx.path(arena, "lnk");
    try ts.symLinkAbsolute(io, "/tmp", link, .{});
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try testing.expect(try underTempDir(io, arena, try fx.path(arena, "lnk/not-yet-made"), &env));
    try testing.expect(try underTempDir(io, arena, link, &env));
    // Paired negative: a plain directory beside it is not.
    try testing.expect(!try underTempDir(io, arena, try fx.path(arena, "plain"), &env));
}

test "expandHome: ~/ joins the home directory, an absolute path is kept, an unset or relative home is null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try expandHome(arena, &env, "~/.cache/z"));
    try testing.expectEqualStrings("/abs/x", (try expandHome(arena, &env, "/abs/x")).?);
    if (builtin.os.tag == .windows) return;
    try env.put("HOME", "relative");
    try testing.expectEqual(@as(?[]const u8, null), try expandHome(arena, &env, "~/.cache/z"));
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.cache/z", (try expandHome(arena, &env, "~/.cache/z")).?);
    try env.put("HOME", "/home/../etc");
    try testing.expectEqual(@as(?[]const u8, null), try expandHome(arena, &env, "~/.cache/z"));
}

test "parseZigErrors: file:line:col errors parse (a path holding a colon too); locationless errors, notes and bad numbers are skipped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text =
        "build.zig:3:5: error: expected type 'u8', found '*const [1:0]u8'\n" ++
        "    const x: u8 = \"a\";\n" ++
        "                  ^~~\n" ++
        "build.zig:3:5: note: a note\r\n" ++
        "error: the following command failed with 1 compilation errors:\n" ++
        "/c:/dir/src/m.zig:10:20: error: use of undeclared identifier 'q'\r\n" ++
        "x.zig:a:b: error: not numbers\n";
    const r = try parseZigErrors(arena_state.allocator(), text);
    try testing.expect(!r.more);
    try testing.expectEqual(@as(usize, 2), r.errors.len);
    try testing.expectEqualStrings("build.zig", r.errors[0].file);
    try testing.expectEqual(@as(u32, 3), r.errors[0].line);
    try testing.expectEqual(@as(u32, 5), r.errors[0].col);
    try testing.expectEqualStrings("expected type 'u8', found '*const [1:0]u8'", r.errors[0].message);
    try testing.expectEqualStrings("/c:/dir/src/m.zig", r.errors[1].file);
    try testing.expectEqualStrings("use of undeclared identifier 'q'", r.errors[1].message);
}

test "parseZigErrors: more than max_errors errors are cut and say so" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..max_errors + 5) |i| try text.print(arena, "f.zig:{d}:1: error: e\n", .{i + 1});
    const r = try parseZigErrors(arena, text.items);
    try testing.expectEqual(max_errors, r.errors.len);
    try testing.expect(r.more);
}

test "utf8Suffix: keeps the end and starts on a whole character" {
    try testing.expectEqualStrings("cd", utf8Suffix("abcd", 2));
    try testing.expectEqualStrings("abcd", utf8Suffix("abcd", 9));
    // "é" is two bytes; a cut through the middle of it drops the half.
    try testing.expectEqualStrings("b", utf8Suffix("a\u{e9}b", 2));
    try testing.expectEqualStrings("\u{e9}b", utf8Suffix("a\u{e9}b", 3));
}

// -- end to end: a fake `zig` script for the tool's own behavior, the real zig for what only zig can say --

const Fixture = struct {
    tmp: testing.TmpDir,
    /// The fixture's root, a work-tree top of its own (`.git` inside), so its `.workbench.json` is the one found.
    root: []const u8,

    fn init(gpa: Allocator, io: Io) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(io, ".git", .default_dir);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        return .{ .tmp = tmp, .root = try gpa.dupe(u8, buf[0..n]) };
    }

    fn deinit(self: *Fixture, gpa: Allocator) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn path(self: Fixture, arena: Allocator, name: []const u8) ![]const u8 {
        return Io.Dir.path.join(arena, &.{ self.root, name });
    }

    fn writeConfig(self: Fixture, io: Io, arena: Allocator, zig_obj: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = try arena.print("{{\"zig\":{s}}}", .{zig_obj}) });
    }

    /// A shell script standing in for zig, executable, at `<root>/fakezig`.
    fn writeFakeZig(self: Fixture, io: Io, body: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "fakezig", .data = body, .flags = .{ .permissions = .fromMode(0o755) } });
    }
};

fn callTool(arena: Allocator, gpa: Allocator, io: Io, args: ZigBuildArgs, cancel: *const mcp.Cancel) !struct { is_error: bool, text: []const u8, json: std.json.Value } {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const argjson = try mcp.jsonText(arena, args);
    const argv = try std.json.parseFromSliceLeaky(std.json.Value, arena, argjson, .{});
    const is_error = try tool_table[0].call(.{}, gpa, io, arena, argv, &out, cancel);
    const text = try arena.dupe(u8, out.items);
    const json = if (is_error) std.json.Value{ .null = {} } else try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    return .{ .is_error = is_error, .text = text, .json = json };
}

fn getStr(v: std.json.Value, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}

fn getBool(v: std.json.Value, key: []const u8) bool {
    return v.object.get(key).?.bool;
}

fn readAll(io: Io, arena: Allocator, abs: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, abs, arena, .limited(1 << 20));
}

test "zig_build with a fake zig: argv is exactly build/steps/-D, the cache dir and zig.exe come from config, the result says what ran" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // a /bin/sh script stands in for zig
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);

    const cache = try fx.path(arena, "gcache");
    const exe = try fx.path(arena, "fakezig");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"global_cache_dir\":\"{s}\"}}", .{ exe, cache }));
    try fx.writeFakeZig(io, "#!/bin/sh\nprintf '%s\\n' \"$@\" > argv.txt\nprintf '%s\\n' \"$ZIG_GLOBAL_CACHE_DIR\" > env.txt\npwd > pwd.txt\necho built\nexit 0\n");

    var cancel: mcp.Cancel = .{};
    const r = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = &.{ "test", "check" }, .options = &.{.{ .name = "optimize", .value = "ReleaseSafe" }}, .timeout_s = 30 }, &cancel);
    try testing.expect(!r.is_error);
    try testing.expect(getBool(r.json, "ok"));
    try testing.expectEqual(@as(i64, 0), r.json.object.get("exit_code").?.integer);
    try testing.expect(getBool(r.json, "started"));
    try testing.expectEqualStrings("built\n", getStr(r.json, "log_tail"));
    try testing.expectEqualStrings(exe, getStr(r.json.object.get("zig").?, "exe"));
    try testing.expectEqualStrings("config", getStr(r.json.object.get("zig").?, "source"));
    try testing.expectEqualStrings(cache, getStr(r.json.object.get("cache").?, "global"));
    try testing.expectEqualStrings("config", getStr(r.json.object.get("cache").?, "global_source"));
    try testing.expect(r.json.object.get("lock").? == .null);
    try testing.expectEqual(@as(i64, 0), r.json.object.get("lock_wait_ms").?.integer);

    try testing.expectEqualStrings("build\ntest\ncheck\n-Doptimize=ReleaseSafe\n", try readAll(io, arena, try fx.path(arena, "argv.txt")));
    try testing.expectEqualStrings(try arena.print("{s}\n", .{cache}), try readAll(io, arena, try fx.path(arena, "env.txt")));
    try testing.expectEqualStrings(try arena.print("{s}\n", .{fx.root}), try readAll(io, arena, try fx.path(arena, "pwd.txt")));
}

test "zig_build with no zig key: zig from PATH, no lock, no cache override, said so in the result" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    // No build.zig here: zig itself reports it, which is enough to see what ran and how.
    var cancel: mcp.Cancel = .{};
    const r = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = &.{"test"}, .timeout_s = 60 }, &cancel);
    if (r.is_error) return error.SkipZigTest; // no zig on PATH
    try testing.expect(!getBool(r.json, "ok"));
    try testing.expectEqualStrings("zig", getStr(r.json.object.get("zig").?, "exe"));
    try testing.expectEqualStrings("path", getStr(r.json.object.get("zig").?, "source"));
    try testing.expect(r.json.object.get("lock").? == .null);
    try testing.expect(r.json.object.get("cache").?.object.get("global_source") != null);
    try testing.expect(getStr(r.json.object.get("cache").?, "local").len != 0);
}

test "zig_build: a global_cache_dir under /tmp, a malformed zig key and a missing root are refused before zig starts" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    var cancel: mcp.Cancel = .{};

    try fx.writeConfig(io, arena, "{\"global_cache_dir\":\"/tmp/zig-cache\"}");
    const tmp_refused = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 5 }, &cancel);
    try testing.expect(tmp_refused.is_error);
    try testing.expect(std.mem.find(u8, tmp_refused.text, "zig.global_cache_dir") != null);
    try testing.expect(std.mem.find(u8, tmp_refused.text, "under /tmp") != null);

    try fx.writeConfig(io, arena, "{\"lok\":\"/x\"}");
    const typo = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 5 }, &cancel);
    try testing.expect(typo.is_error);
    try testing.expect(std.mem.find(u8, typo.text, "zig.lok") != null);

    try fx.writeConfig(io, arena, "{\"exe\":\"/nonexistent/zig\"}");
    const missing_exe = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 5 }, &cancel);
    try testing.expect(missing_exe.is_error);
    try testing.expect(std.mem.find(u8, missing_exe.text, "/nonexistent/zig") != null);

    const no_root = try callTool(arena, gpa, io, .{ .root = try fx.path(arena, "nope"), .steps = ok_steps, .timeout_s = 5 }, &cancel);
    try testing.expect(no_root.is_error);

    const flag_step = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = &.{"--cache-dir"}, .timeout_s = 5 }, &cancel);
    try testing.expect(flag_step.is_error);
    // Nothing ran: no fake zig was ever configured, and no output file was written.
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(io, "argv.txt", .{}));
}

test "zig_build with the real zig: a passing step is ok, a compile error in build.zig is parsed into errors" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    var cancel: mcp.Cancel = .{};

    try fx.tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const s = b.step("hello", "does nothing");
        \\    _ = s;
        \\}
        \\
    });
    const pass = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = &.{"hello"}, .timeout_s = 300 }, &cancel);
    if (pass.is_error) return error.SkipZigTest; // no zig on PATH
    if (!getBool(pass.json, "ok")) {
        std.debug.print("real zig did not build the fixture: {s}\n", .{pass.text});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(i64, 0), pass.json.object.get("exit_code").?.integer);
    try testing.expectEqual(@as(usize, 0), pass.json.object.get("errors").?.array.items.len);

    try fx.tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b;
        \\    const x: u8 = "a";
        \\    _ = x;
        \\}
        \\
    });
    const fail = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = &.{"hello"}, .timeout_s = 300 }, &cancel);
    try testing.expect(!fail.is_error);
    try testing.expect(!getBool(fail.json, "ok"));
    try testing.expect(fail.json.object.get("exit_code").?.integer != 0);
    const errs = fail.json.object.get("errors").?.array.items;
    try testing.expect(errs.len >= 1);
    try testing.expectEqualStrings("build.zig", getStr(errs[0], "file"));
    try testing.expectEqual(@as(i64, 4), errs[0].object.get("line").?.integer);
    try testing.expect(std.mem.find(u8, getStr(errs[0], "message"), "expected type 'u8'") != null);
}

test "zig_build: a timeout ends the whole group and is a result; the lock is free again afterwards" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const exe = try fx.path(arena, "fakezig");
    const lock = try fx.path(arena, "build.lock");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"lock\":\"{s}\"}}", .{ exe, lock }));
    // A grandchild that holds the pipes and would outlive the leader.
    try fx.writeFakeZig(io, "#!/bin/sh\nsleep 30 &\necho $! > child.pid\nwait\n");

    var cancel: mcp.Cancel = .{};
    const t0 = Io.Timestamp.now(io, .awake);
    const r = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 1 }, &cancel);
    try testing.expect(t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 15_000);
    try testing.expect(!r.is_error);
    try testing.expect(getBool(r.json, "timed_out"));
    try testing.expect(!getBool(r.json, "ok"));
    try testing.expect(getBool(r.json, "started"));
    try testing.expect(r.json.object.get("exit_code").? == .null);

    // The grandchild is gone with its group (kill -0 fails), and the lock is free.
    const pid = std.mem.trim(u8, try readAll(io, arena, try fx.path(arena, "child.pid")), " \n");
    const probe = try proc.runCaptured(gpa, io, &.{ "sh", "-c", try arena.print("kill -0 {s}", .{pid}) }, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } } });
    defer probe.deinit(gpa);
    try testing.expect(probe.term.? != .exited or probe.term.?.exited != 0);
    var f = try Io.Dir.createFileAbsolute(io, lock, .{ .truncate = false });
    defer f.close(io);
    try testing.expect(try f.tryLock(io, .exclusive));
    f.unlock(io);
}

test "zig_build: a cancel ends the call and its group at once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const exe = try fx.path(arena, "fakezig");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\"}}", .{exe}));
    try fx.writeFakeZig(io, "#!/bin/sh\nsleep 30\n");

    var cancel: mcp.Cancel = .{};
    cancel.state.store(.stop, .release);
    const t0 = Io.Timestamp.now(io, .awake);
    const r = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 600 }, &cancel);
    try testing.expect(t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);
    try testing.expect(getBool(r.json, "cancelled"));
    try testing.expect(!getBool(r.json, "timed_out"));
    try testing.expect(!getBool(r.json, "ok"));
}

const LockHolder = struct {
    io: Io,
    path: []const u8,
    hold_ms: i64,
    held: std.atomic.Value(bool) = .init(false),

    fn run(self: *LockHolder) void {
        var f = Io.Dir.createFileAbsolute(self.io, self.path, .{ .truncate = false }) catch return;
        defer f.close(self.io);
        f.lock(self.io, .exclusive) catch return;
        self.held.store(true, .release);
        Io.sleep(self.io, .fromMilliseconds(self.hold_ms), .awake) catch {};
        f.unlock(self.io);
    }
};

test "zig_build: a call waits for the lock inside timeout_s -- it times out unstarted while the lock is held and runs once it is released" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const exe = try fx.path(arena, "fakezig");
    const lock = try fx.path(arena, "build.lock");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"lock\":\"{s}\"}}", .{ exe, lock }));
    try fx.writeFakeZig(io, "#!/bin/sh\ntouch ran.txt\nexit 0\n");
    var cancel: mcp.Cancel = .{};

    var holder: LockHolder = .{ .io = io, .path = lock, .hold_ms = 1500 };
    const thread = try std.Thread.spawn(.{}, LockHolder.run, .{&holder});
    defer thread.join();
    while (!holder.held.load(.acquire)) try Io.sleep(io, .fromMilliseconds(10), .awake);

    // Held elsewhere: the wait counts against timeout_s and zig never starts.
    const blocked = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 0.3 }, &cancel);
    try testing.expect(getBool(blocked.json, "timed_out"));
    try testing.expect(!getBool(blocked.json, "started"));
    try testing.expect(blocked.json.object.get("lock_wait_ms").?.integer >= 250);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(io, "ran.txt", .{}));

    // A cancel ends the wait too.
    var stop: mcp.Cancel = .{};
    stop.state.store(.stop, .release);
    const cancelled = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 60 }, &stop);
    try testing.expect(getBool(cancelled.json, "cancelled"));
    try testing.expect(!getBool(cancelled.json, "started"));

    // Released within the budget: the call waits it out, then runs.
    const waited = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 30 }, &cancel);
    try testing.expect(getBool(waited.json, "ok"));
    try testing.expect(waited.json.object.get("lock_wait_ms").?.integer >= 500);
    try fx.tmp.dir.access(io, "ran.txt", .{});
}

const Caller = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    ok: bool = false,

    fn run(self: *Caller) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var cancel: mcp.Cancel = .{};
        const r = callTool(arena_state.allocator(), self.gpa, self.io, .{ .root = self.root, .steps = ok_steps, .timeout_s = 60 }, &cancel) catch return;
        self.ok = !r.is_error and getBool(r.json, "ok");
    }
};

test "zig_build: two concurrent calls on one lock run one after the other, never together" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const exe = try fx.path(arena, "fakezig");
    const lock = try fx.path(arena, "build.lock");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"lock\":\"{s}\"}}", .{ exe, lock }));
    // Records when it started and ended; an overlap would interleave `start` and `end` lines.
    try fx.writeFakeZig(io, "#!/bin/sh\necho start >> trace.txt\nsleep 1\necho end >> trace.txt\nexit 0\n");

    var a: Caller = .{ .gpa = gpa, .io = io, .root = fx.root };
    var b: Caller = .{ .gpa = gpa, .io = io, .root = fx.root };
    const ta = try std.Thread.spawn(.{}, Caller.run, .{&a});
    const tb = try std.Thread.spawn(.{}, Caller.run, .{&b});
    ta.join();
    tb.join();
    try testing.expect(a.ok and b.ok);
    try testing.expectEqualStrings("start\nend\nstart\nend\n", try readAll(io, arena, try fx.path(arena, "trace.txt")));
}

fn haveFlock1(gpa: Allocator, io: Io) bool {
    const r = proc.runCaptured(gpa, io, &.{ "flock", "--version" }, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } } }) catch return false;
    defer r.deinit(gpa);
    return r.term != null and r.term.? == .exited and r.term.?.exited == 0;
}

test "zig_build lock interoperates with flock(1): a shell's flock blocks a tool call, and a running tool call blocks a shell's flock" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    if (!haveFlock1(gpa, io)) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const exe = try fx.path(arena, "fakezig");
    const lock = try fx.path(arena, "build.lock");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"lock\":\"{s}\"}}", .{ exe, lock }));
    try fx.writeFakeZig(io, "#!/bin/sh\ntouch started.txt\nsleep 2\nexit 0\n");
    var cancel: mcp.Cancel = .{};

    // 1. flock(1) holds it; the tool call waits and times out without starting zig.
    {
        const spawned = try platform.spawnGroupLeader(io, .{ .argv = &.{ "flock", "-x", lock, "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        var child = spawned.child;
        defer child.kill(io);
        defer platform.killGroup(spawned.leader);
        // Wait until flock(1) really holds it: a probe open file description is refused.
        var probe = try Io.Dir.createFileAbsolute(io, lock, .{ .truncate = false });
        defer probe.close(io);
        var tries: usize = 0;
        while (try probe.tryLock(io, .exclusive)) : (tries += 1) {
            probe.unlock(io);
            if (tries > 300) return error.TestUnexpectedResult;
            try Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        const r = try callTool(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 0.5 }, &cancel);
        try testing.expect(getBool(r.json, "timed_out"));
        try testing.expect(!getBool(r.json, "started"));
        try testing.expectError(error.FileNotFound, fx.tmp.dir.access(io, "started.txt", .{}));
    }

    // 2. The tool call holds it (fake zig sleeping); `flock -n` from a shell is refused (exit 1).
    var caller: Caller = .{ .gpa = gpa, .io = io, .root = fx.root };
    const thread = try std.Thread.spawn(.{}, Caller.run, .{&caller});
    var waited_ms: i64 = 0;
    while (fx.tmp.dir.access(io, "started.txt", .{})) |_| break else |_| {
        if (waited_ms > 10_000) return error.TestUnexpectedResult;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
        waited_ms += 10;
    }
    const shell = try proc.runCaptured(gpa, io, &.{ "flock", "-n", "-x", lock, "true" }, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } } });
    defer shell.deinit(gpa);
    try testing.expectEqual(@as(u8, 1), shell.term.?.exited);
    thread.join();
    try testing.expect(caller.ok);

    // 3. Afterwards the shell gets it at once.
    const after = try proc.runCaptured(gpa, io, &.{ "flock", "-n", "-x", lock, "true" }, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } } });
    defer after.deinit(gpa);
    try testing.expectEqual(@as(u8, 0), after.term.?.exited);
}

fn callWithEnv(arena: Allocator, gpa: Allocator, io: Io, args: ZigBuildArgs, inherited: []const u8) !struct { is_error: bool, text: []const u8, json: std.json.Value } {
    var cancel: mcp.Cancel = .{};
    const o = try zigBuildWithEnv(gpa, io, arena, args, &cancel, inherited);
    const json = if (o.is_error) std.json.Value{ .null = {} } else try std.json.parseFromSliceLeaky(std.json.Value, arena, o.text, .{});
    return .{ .is_error = o.is_error, .text = o.text, .json = json };
}

test "zig_build: ~/ config paths expand from the inherited HOME before the temp check, and the child sees the expanded cache dir" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const home = try fx.path(arena, "home");
    const exe = try fx.path(arena, "fakezig");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"global_cache_dir\":\"~/gcache\",\"lock\":\"~/locks/build.lock\"}}", .{exe}));
    try fx.writeFakeZig(io, "#!/bin/sh\nprintf '%s\\n' \"$ZIG_GLOBAL_CACHE_DIR\" > env.txt\nexit 0\n");
    const block = try arena.print("HOME={s}\x00ZIG_GLOBAL_CACHE_DIR=/ignored/by/config\x00", .{home});

    const r = try callWithEnv(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 30 }, block);
    if (r.is_error) std.debug.print("{s}\n", .{r.text});
    try testing.expect(!r.is_error);
    try testing.expect(getBool(r.json, "ok"));
    const want = try fx.path(arena, "home/gcache");
    try testing.expectEqualStrings(want, getStr(r.json.object.get("cache").?, "global"));
    try testing.expectEqualStrings("config", getStr(r.json.object.get("cache").?, "global_source"));
    try testing.expectEqualStrings(try fx.path(arena, "home/locks/build.lock"), getStr(r.json, "lock"));
    try testing.expectEqualStrings(try arena.print("{s}\n", .{want}), try readAll(io, arena, try fx.path(arena, "env.txt")));
    // The lock file and its directory were made under the fixture's HOME, nowhere else.
    try fx.tmp.dir.access(io, "home/locks/build.lock", .{});
}

test "zig_build: a ~/ path with HOME unset (or relative) is refused naming the key" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const exe = try fx.path(arena, "fakezig");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"global_cache_dir\":\"~/gcache\"}}", .{exe}));
    try fx.writeFakeZig(io, "#!/bin/sh\ntouch ran.txt\nexit 0\n");
    for ([_][]const u8{ "PATH=/usr/bin\x00", "HOME=relative\x00", "HOME=\x00" }) |block| {
        const r = try callWithEnv(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 30 }, block);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.find(u8, r.text, "key 'zig.global_cache_dir'") != null);
        try testing.expect(std.mem.find(u8, r.text, "HOME") != null);
    }
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(io, "ran.txt", .{}));
}

test "zig_build: an inherited ZIG_GLOBAL_CACHE_DIR under /tmp is refused when no config key overrides it, and an override fixes it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit(gpa);
    const exe = try fx.path(arena, "fakezig");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\"}}", .{exe}));
    try fx.writeFakeZig(io, "#!/bin/sh\ntouch ran.txt\nexit 0\n");
    const block = "ZIG_GLOBAL_CACHE_DIR=/tmp/x\x00";

    const refused_run = try callWithEnv(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 30 }, block);
    try testing.expect(refused_run.is_error);
    try testing.expect(std.mem.find(u8, refused_run.text, "inherited ZIG_GLOBAL_CACHE_DIR '/tmp/x'") != null);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.access(io, "ran.txt", .{}));

    // Paired: the config key overrides the inherited value, so the same environment runs.
    const cache = try fx.path(arena, "gcache");
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\",\"global_cache_dir\":\"{s}\"}}", .{ exe, cache }));
    const ok_run = try callWithEnv(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 30 }, block);
    try testing.expect(!ok_run.is_error);
    try testing.expect(getBool(ok_run.json, "ok"));

    // An inherited cache dir that is not under a temp dir is reported as `environment`.
    try fx.writeConfig(io, arena, try arena.print("{{\"exe\":\"{s}\"}}", .{exe}));
    const env_block = try arena.print("ZIG_GLOBAL_CACHE_DIR={s}\x00", .{cache});
    const env_run = try callWithEnv(arena, gpa, io, .{ .root = fx.root, .steps = ok_steps, .timeout_s = 30 }, env_block);
    try testing.expect(getBool(env_run.json, "ok"));
    try testing.expectEqualStrings("environment", getStr(env_run.json.object.get("cache").?, "global_source"));
}
