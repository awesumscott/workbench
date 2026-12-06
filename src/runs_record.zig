// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The on-disk run record: layout, id generation, and `start` -- the call that creates a new run
//! directory and hands it to the shim (`runs_shim.zig`) as a detached, own-process-group child.
//!
//! A run lives at `<root>/<repo_key>/<run_id>/`. `root` and `repo_key` are caller parameters --
//! nothing here knows about any particular project's cache layout. `repo_key` is one path segment
//! (a caller-derived, filesystem-safe string; how it is derived -- e.g. from a repository's real
//! git-common-dir -- is the caller's concern, not this module's).
//!
//! Layout, every file written atomically or append-only:
//!   run.json      -- immutable once written: argv, cwd, an env-name summary (not values -- see
//!                     `StartOptions.env`), created_ms, repo_key, format_version. Its strings are
//!                     the caller's and the OS's EXACT bytes, base64 with a discriminator beside
//!                     them when they are not valid UTF-8 (`encoding_suffix`); every other record
//!                     here is text-free, which `writeJsonFileAtomic` enforces.
//!   lock          -- the flock target. Held exclusively by the shim for the run's whole life;
//!                     see `runs_shim.zig` for why this -- not a pid -- is the liveness signal.
//!   events.jsonl  -- append-only, one JSON object per line, monotonic `seq` (`runs_record.Event`).
//!   exit.json     -- written once, atomically (temp + rename), by the shim itself when its child
//!                     exits normally. Absent + lock free + no live shim = crashed (`runs_read.zig`).
//!   process.json  -- written once, atomically, by the shim right after it spawns the command:
//!                     `ProcessIdentity`, the pids and `/proc` start times `runs_cancel.zig` checks
//!                     before it signals anything. Never a liveness signal (that stays the lock).
//!   spawned.json  -- written once, atomically, by `start` itself right after it spawns the shim:
//!                     `SpawnedShim`, the shim's pid and `/proc` start time. It is what lets
//!                     `runs_read` tell a shim that has not taken its lock yet (`.starting`) from
//!                     one that died before it did (`.crashed`). Never a liveness signal once the
//!                     lock exists.
//!   cancel.json   -- written once, atomically and exclusively, by `runs_cancel.cancel`:
//!                     `CancelRequest`. Its presence is what makes the shim record `cancelled`
//!                     and escalate to SIGKILL after the request's grace.
//!   result.json   -- reserved slot for a consumer's own structured result; this module never
//!                     writes it.
//!   logs/stdout.log, logs/stderr.log -- the run's command's output, redirected by the OS at
//!                     spawn time (no manual pump loop).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proc = @import("proc");
const platform = @import("platform");

/// Test-only: makes the `spawned.json` write fail. `void` outside tests, so production carries no seam.
pub var test_announce_delay_ms: if (builtin.is_test) u32 else void = if (builtin.is_test) 1500 else {};
pub var test_fail_spawned_write: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

pub const format_version: u32 = 1;

/// One run's immutable facts, as written to `run.json` before the shim ever sees the directory.
pub const RunRecord = struct {
    format_version: u32 = format_version,
    repo_key: []const u8,
    argv: []const []const u8,
    /// Absolute path, or null to inherit the shim's own cwd.
    cwd: ?[]const u8 = null,
    /// The NAMES of environment variables this run's command needs set, not their values: a run
    /// record is read back by callers with no particular trust relationship to whatever secrets
    /// might be in the environment, so `run.json` never carries a value, only which keys were
    /// part of the caller's explicit environment (`StartOptions.env`'s entries are used to build
    /// the child's actual environment at spawn time and their values are never persisted).
    env_names: []const []const u8 = &.{},
    created_ms: i64,
};

/// `RunRecord`'s field list, walked in declaration order by `encodeRunRecord`/`decodeRunRecord`.
const run_record_info = @typeInfo(RunRecord).@"struct";

/// One line of `events.jsonl`. A fixed shape covers every event this module itself emits
/// (`started`, and exactly one of `exited` / `signalled` / `cancelled` as the terminal event);
/// optional fields are unset where a `kind` does not use them. `terminal: true` marks the one
/// frame the feed and `run_wait` callers may treat as "this run is over" -- see `runs_feed.zig`'s
/// doc comment for why a socket close is never that signal.
/// Every kind this module itself ever writes. A fixed enum, not a string: an `Event`/`ExitInfo` is
/// read back from a freshly-`readFileAlloc`'d buffer that this module frees as soon as it is done
/// with it, and JSON's default string parsing only copies a string when it MUST (escapes present) --
/// otherwise it slices directly into that buffer (`std.json.ParseOptions.allocate`'s documented
/// default, `.alloc_if_needed`). A `[]const u8` field would dangle the moment the read buffer is
/// freed unless every caller remembered to request `.alloc_always` AND separately own the result
/// past the parsed value's arena; a plain value-type enum has no such lifetime at all.
pub const Kind = enum {
    started,
    exited,
    signalled,
    unknown,
    spawn_failed,
    /// `start` never announced the shim (its stdin closed without the go-byte, after `spawned.json` was
    /// written or failed), so the shim ended the run without launching the command.
    not_announced,
    /// The command ended after a `cancel.json` request, however it ended; `exit_code`/`signal`
    /// still say how (a command that ignored SIGTERM shows the shim's SIGKILL).
    cancelled,
};

pub const Event = struct {
    seq: u64,
    ts_ms: i64,
    kind: Kind,
    terminal: bool = false,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
};

pub const ExitInfo = struct {
    kind: Kind,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
    finished_ms: i64,
    /// An `events.jsonl` append failed part way and the file could not be cut back to its last
    /// whole line, so the shim stopped appending: the log ends before the run does and holds no
    /// terminal event.
    events_incomplete: bool = false,
    /// A cancel request was seen but `cancel.json` could not be read or parsed, so the grace was the
    /// default, not the caller's.
    cancel_request_unreadable: bool = false,
};

/// The processes a run consists of, as `process.json` records them. Not part of `RunRecord`:
/// `run.json` is written before the shim exists, and neither pid is known until the shim runs.
///
/// A pid alone is not an identity -- pids are reused. Each pid is paired with its `/proc/<pid>/stat`
/// start time (`proc.startTime`, clock ticks since boot), which a reused pid cannot match; that pair
/// is what `proc.openCheckedPidfd` verifies. A start time is null only if `/proc` could not be read
/// at record time, and a null start time is never treated as a match.
pub const ProcessIdentity = struct {
    shim_pid: i32,
    shim_start_time: ?u64,
    /// The run's command. The shim spawns it with `.pgid = platform.own_group`, so on Linux its pid is also the id of the
    /// process group everything it starts inherits -- the group a cancel signals.
    pgid: i32,
    leader_start_time: ?u64,
};

/// `spawned.json`: the shim `start` just spawned, by pid and `/proc` start time (`proc.startTime`).
/// A null start time is never treated as a match, so a shim whose identity could not be read at
/// spawn is not recognised as `.starting`.
pub const SpawnedShim = struct {
    shim_pid: platform.Pid,
    shim_start_time: ?u64,
};

/// `cancel.json`: a request to cancel, written by `runs_cancel.cancel` after it has verified the
/// run's identity and before it signals. `grace_ms` is how long the shim waits, after first
/// observing the request, before it sends SIGKILL to the whole process group.
pub const CancelRequest = struct {
    requested_ms: i64,
    grace_ms: u32,
};

pub fn readProcessIdentity(allocator: Allocator, io: Io, dir: Io.Dir) !?ProcessIdentity {
    return readSmallJson(ProcessIdentity, allocator, io, dir, "process.json");
}

pub fn readSpawnedShim(allocator: Allocator, io: Io, dir: Io.Dir) !?SpawnedShim {
    return readSmallJson(SpawnedShim, allocator, io, dir, "spawned.json");
}

pub fn readCancelRequest(allocator: Allocator, io: Io, dir: Io.Dir) !?CancelRequest {
    return readSmallJson(CancelRequest, allocator, io, dir, "cancel.json");
}

/// `T` holds no strings (`assertTextFree`), so the parsed value is copied out and the parse freed
/// here -- and no field of it can be `Stringify`'s integer array on the way in.
fn readSmallJson(comptime T: type, allocator: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8) !?T {
    comptime assertTextFree(T);
    const text = dir.readFileAlloc(io, sub_path, allocator, .limited(1 << 16)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(T, allocator, text, .{});
    defer parsed.deinit();
    return parsed.value;
}

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const StartOptions = struct {
    /// Absolute path to the record root (a cache directory the caller owns).
    root: []const u8,
    /// One path segment identifying the repository/host this run belongs to.
    repo_key: []const u8,
    /// The command this run executes.
    argv: []const []const u8,
    /// Absolute path, or null to inherit.
    cwd: ?[]const u8 = null,
    /// The child's environment. Empty means inherit the shim's own environment unchanged; a
    /// non-empty list REPLACES it (this module does not support adding a handful of vars on top of
    /// an inherited environment -- a caller that wants that composes the full list itself). A name
    /// that is empty or holds `=` or a NUL byte is refused (`error.InvalidEnvName`) before anything
    /// is created.
    env: []const EnvVar = &.{},
    /// The host binary to re-invoke in "run" mode -- an absolute path to the same binary whose
    /// `main` dispatches to `runs_shim.runMain` when given `shim_run_arg` followed by the run
    /// directory.
    shim_exe: []const u8,
    /// Argv entries inserted between `shim_exe` and the run directory path, e.g. `&.{"run"}` for a
    /// host binary whose CLI grammar is `<exe> run <dir>`. May be empty for a dedicated shim binary.
    shim_prefix_args: []const []const u8 = &.{},
};

pub const StartResult = struct {
    run_id: []const u8,
    dir: []const u8,
    /// The SHIM process's own pid -- informational only. Liveness is never derived from this (see
    /// `runs_shim.zig`), and a caller that wants to stop the run uses `runs_cancel.cancel`, which
    /// checks the identity `process.json` records rather than trusting a bare pid.
    pid: platform.Pid,
    /// `pid`'s start time (`platform.startTime`: `/proc/<pid>/stat` field 22 on Linux), read from HERE --
    /// the parent, moments after `spawn` returns -- not from the shim's own later self-report
    /// (`process.json`'s `shim_start_time`, written only after the shim has already taken its lock
    /// and spawned the command). A caller that waits for the shim to lock (`waitShimLocked` family,
    /// Enix `tools/enixdev/supervise.zig`) needs an identity for `pid` from BEFORE its own first
    /// poll, or a shim that dies and whose pid is reused before that first poll hands the wait a
    /// foreign process's identity, which it then waits on forever. Null only if `/proc` could not be
    /// read at this instant (the shim exited or `/proc` was unreadable) -- never treated as a match.
    shim_start_time: ?u64,
};

/// Whether `id` is one path segment a run directory can be named by: not empty, no separator, no
/// NUL, no `..` (and not `.`). Every entry point that joins a caller- or URL-supplied run id into a
/// path checks this first (`checkRunId`).
pub fn validRunId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (std.mem.findAny(u8, id, "/\\\x00") != null) return false;
    if (std.mem.eql(u8, id, ".")) return false;
    return std.mem.find(u8, id, "..") == null;
}

pub fn checkRunId(id: []const u8) error{InvalidRunId}!void {
    if (!validRunId(id)) return error.InvalidRunId;
}

pub fn runDirPath(allocator: Allocator, root: []const u8, repo_key: []const u8, run_id: []const u8) ![]u8 {
    return Io.Dir.path.join(allocator, &.{ root, repo_key, run_id });
}

/// A lexically-sortable, filesystem-safe run id: creation time in milliseconds, then eight hex
/// digits of randomness so two runs started in the same millisecond never collide.
fn generateRunId(allocator: Allocator, io: Io, created_ms: i64) ![]u8 {
    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand = std.mem.readInt(u32, &rand_bytes, .big);
    return allocator.print("{d}-{x:0>8}", .{ created_ms, rand });
}

pub fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}

/// Atomically materializes `value` as JSON at `sub_path` (temp file + rename): the shape
/// `exit.json` needs, since a reader must never observe a half-written file.
///
/// Only for a record that carries NO text -- `ExitInfo`, `ProcessIdentity`, `CancelRequest`, whose
/// fields are integers, enums and bools. `assertTextFree` makes that structural: a string field
/// added to one of them would reach `std.json.Stringify`, which writes bytes that are not valid
/// UTF-8 as an ARRAY OF INTEGERS that the matching `parseFromSlice` cannot read back into a
/// `[]const u8` -- the whole record silently lost. That is the defect `run.json` carried
/// (`encodeRunRecord`); the compile error points a future field at the codec instead.
pub fn writeJsonFileAtomic(allocator: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8, value: anytype) !void {
    comptime assertTextFree(@TypeOf(value));
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);

    // Not `Dir.createFileAtomic`: std's temp-name loop `continue`s on `error.FileBusy` forever. On
    // Windows a directory that was deleted while this process holds it open answers every create in
    // it with DELETE_PENDING, which std surfaces as `FileBusy` after its own bounded retries, so a
    // shim whose run directory was removed under it spun there for ever (holding every handle it had
    // inherited). Only a name collision is retried here, and only a few times.
    var tmp_name: [16 + tmp_suffix.len]u8 = undefined;
    var attempt: u8 = 0;
    const file = while (true) : (attempt += 1) {
        var random_integer: u64 = undefined;
        io.random(@ptrCast(&random_integer));
        _ = std.fmt.bufPrint(&tmp_name, "{x:0>16}{s}", .{ random_integer, tmp_suffix }) catch unreachable;
        break dir.createFile(io, &tmp_name, .{ .exclusive = true }) catch |e| switch (e) {
            error.PathAlreadyExists => if (attempt + 1 < max_tmp_attempts) continue else return e,
            else => return e,
        };
    };
    var published = false;
    defer if (!published) dir.deleteFile(io, &tmp_name) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
    }
    try dir.renamePreserve(&tmp_name, dir, sub_path, io);
    published = true;
}

const tmp_suffix = ".tmp";
const max_tmp_attempts = 8;

/// The key beside a string field that says how its bytes are carried: `"<field>_encoding"`, present
/// only when that field needed base64.
///
/// **An on-disk record carries its EXACT BYTES, never U+FFFD.** This is the deliberate OPPOSITE of
/// the results contract (docs/server.md, "Every string in a result is valid UTF-8"): a result is
/// read by a person or a model, so an unreadable byte is replaced by U+FFFD and the record says
/// `lossy: true`; a run record is read back by this module's own parser and by another program
/// (Enix's `enixdev`) and DRIVES behaviour -- the run's cwd is the tree a gate's verdicts are
/// attributed to -- so the same rewrite would silently change what the record SAYS, and no
/// `lossy` flag can undo it. Refusing is not the alternative either: a path or an argv the OS
/// handed us is not an error.
///
/// The spelling is fixed by the format, not by an import: Enix's `tools/enixdev/supervise.zig`
/// writes and reads its own sidecar under exactly this rule (`encodeRunMeta`/`decodeRunMeta`,
/// tracker 01M2KK69F) and reads these files through `readRunRecord`.
pub const encoding_suffix = "_encoding";

/// The one encoding a discriminator can name; standard RFC 4648 s4 (padded, not URL-safe), the same
/// `base64` `mcp.Encoding` spells on the wire. Anything else -- absent, null, non-string, a
/// spelling this build does not know -- reads as utf8.
pub const base64_discriminator = "base64";

fn base64Encode(allocator: Allocator, bytes: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const buf = try allocator.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(buf, bytes);
}

/// `rec` as the bytes `run.json` holds. A plain `std.json.Stringify` writes a string that is not
/// valid UTF-8 as an ARRAY OF INTEGERS, which `decodeRunRecord` -- this record's only reader --
/// cannot read back into a `[]const u8`, so a run whose argv, cwd, repo key or env name carried
/// non-UTF-8 bytes lost its WHOLE record: `status`/`list` error on it and a consumer deriving a
/// verdict from `cwd` silently sees nothing (tracker 01M2KN4JZ). Every string here is therefore
/// carried as itself when it is valid UTF-8 and as base64 otherwise, with
/// `"<field>_encoding": "base64"` beside it. A record whose strings are all valid UTF-8 is
/// byte-for-byte what the plain `Stringify` wrote: no discriminator is emitted, and nothing already
/// on disk changes shape.
pub fn encodeRunRecord(allocator: Allocator, rec: RunRecord) ![]u8 {
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    inline for (run_record_info.field_names, run_record_info.field_types) |name, F| {
        try js.objectField(name);
        switch (F) {
            []const u8, ?[]const u8 => {
                const maybe: ?[]const u8 = @field(rec, name);
                if (maybe) |s| {
                    if (std.unicode.utf8ValidateSlice(s)) {
                        try js.write(s);
                    } else {
                        try js.write(try base64Encode(scratch, s));
                        try js.objectField(name ++ encoding_suffix);
                        try js.write(base64_discriminator);
                    }
                } else try js.write(null);
            },
            []const []const u8 => {
                // ONE discriminator for the whole list: a single non-UTF-8 element puts every
                // element in base64, so the list reads back under one rule rather than a per-element
                // sidecar array that could disagree with it in length.
                var any_binary = false;
                for (@field(rec, name)) |s| {
                    if (!std.unicode.utf8ValidateSlice(s)) any_binary = true;
                }
                try js.beginArray();
                for (@field(rec, name)) |s| try js.write(if (any_binary) try base64Encode(scratch, s) else s);
                try js.endArray();
                if (any_binary) {
                    try js.objectField(name ++ encoding_suffix);
                    try js.write(base64_discriminator);
                }
            },
            u32, i64 => try js.write(@field(rec, name)),
            // A new `RunRecord` field must state how its bytes travel, rather than silently falling
            // back to the lossy default this codec exists to replace.
            else => @compileError("RunRecord." ++ name ++ ": the byte-exact codec has no rule for " ++ @typeName(F)),
        }
    }
    try js.endObject();
    return out.toOwnedSlice();
}

/// Writes `run.json`. Not atomic: `start` creates the run directory and writes this file before the
/// shim -- the only other party -- exists, so there is no reader to observe a partial write.
pub fn writeRunRecord(allocator: Allocator, io: Io, dir: Io.Dir, rec: RunRecord) !void {
    const bytes = try encodeRunRecord(allocator, rec);
    defer allocator.free(bytes);
    var f = try dir.createFile(io, "run.json", .{});
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
}

pub fn readRunRecord(allocator: Allocator, io: Io, dir: Io.Dir) !std.json.Parsed(RunRecord) {
    const text = try dir.readFileAlloc(io, "run.json", allocator, .limited(1 << 20));
    defer allocator.free(text);
    return decodeRunRecord(allocator, text);
}

/// `encodeRunRecord`'s inverse, returning the same `std.json.Parsed(RunRecord)` the plain
/// `parseFromSlice` did: every string is owned by the returned arena, so it outlives the read buffer
/// (see `Kind`'s doc comment for why that matters), and one `deinit` still frees the lot.
///
/// A field whose `"<field>_encoding"` is missing, or holds anything this build does not know, reads
/// as utf8 -- so every record written before the discriminator existed still parses exactly as it
/// did. A field absent from the object keeps its declared default; a field that HAS no default is
/// still required, as it was before.
pub fn decodeRunRecord(allocator: Allocator, text: []const u8) !std.json.Parsed(RunRecord) {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    // `.alloc_always`: every string must be copied out of `text`, which the caller frees.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always });
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.UnexpectedToken,
    };
    var rec: RunRecord = .{ .repo_key = "", .argv = &.{}, .created_ms = 0 };
    inline for (run_record_info.field_names, run_record_info.field_types, run_record_info.field_attrs) |name, F, attrs| {
        const is_base64 = isBase64(obj.get(name ++ encoding_suffix));
        if (obj.get(name)) |v| switch (F) {
            []const u8 => switch (v) {
                .string => |s| @field(rec, name) = try decodeStringField(a, s, is_base64),
                else => return error.UnexpectedToken,
            },
            ?[]const u8 => switch (v) {
                .string => |s| @field(rec, name) = try decodeStringField(a, s, is_base64),
                .null => @field(rec, name) = null,
                else => return error.UnexpectedToken,
            },
            []const []const u8 => switch (v) {
                .array => |arr| {
                    var list: std.ArrayList([]const u8) = .empty;
                    for (arr.items) |item| switch (item) {
                        .string => |s| try list.append(a, try decodeStringField(a, s, is_base64)),
                        else => return error.UnexpectedToken,
                    };
                    @field(rec, name) = try list.toOwnedSlice(a);
                },
                else => return error.UnexpectedToken,
            },
            u32, i64 => switch (v) {
                .integer => |n| @field(rec, name) = std.math.cast(F, n) orelse return error.Overflow,
                else => return error.UnexpectedToken,
            },
            else => @compileError("RunRecord." ++ name ++ ": the byte-exact codec has no rule for " ++ @typeName(F)),
        } else if (attrs.default_value_ptr == null) return error.MissingField;
    }
    return .{ .arena = arena, .value = rec };
}

/// Whether a `"<field>_encoding"` value says base64. Absent, null, a non-string, or a spelling this
/// build does not know all read as utf8 (`encoding_suffix`).
fn isBase64(v: ?std.json.Value) bool {
    const s = switch (v orelse return false) {
        .string => |s| s,
        else => return false,
    };
    return std.mem.eql(u8, s, base64_discriminator);
}

/// The exact bytes a string field carries: itself under utf8, its base64 decoded under base64.
/// Malformed base64 is an error, never a truncated or silently-empty path.
fn decodeStringField(allocator: Allocator, s: []const u8, is_base64: bool) ![]const u8 {
    if (!is_base64) return s;
    const dec = std.base64.standard.Decoder;
    const out = try allocator.alloc(u8, try dec.calcSizeForSlice(s));
    try dec.decode(out, s);
    return out;
}

/// A compile-time totality check for a record written with a plain `std.json.Stringify`
/// (`writeJsonFileAtomic` here, the `events.jsonl` append in `runs_shim.zig`): every field, at every
/// depth, is a value std.json writes the same way whatever bytes it holds. A `[]const u8` is the one
/// that is not -- see `encodeRunRecord` for the rule a record with text must follow instead.
pub fn assertTextFree(comptime T: type) void {
    switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float, .bool, .void, .null, .@"enum", .enum_literal => {},
        .optional => |o| assertTextFree(o.child),
        .@"struct" => |s| for (s.field_types) |F| assertTextFree(F),
        .array => |arr| assertTextFree(arr.child),
        else => @compileError(@typeName(T) ++ ": a plain Stringify carries only text-free records" ++
            " -- a string written through std.json.Stringify is an integer array whenever its bytes" ++
            " are not valid UTF-8, and its reader cannot parse that back (01M2KN4JZ). Give this" ++
            " record an encode/decode pair like `encodeRunRecord`/`decodeRunRecord`."),
    }
}

/// `exit.json`, or null when the run has not written it. `ExitInfo` holds no text, so nothing is
/// owned past the call.
pub fn readExitInfo(allocator: Allocator, io: Io, dir: Io.Dir) !?ExitInfo {
    return readSmallJson(ExitInfo, allocator, io, dir, "exit.json");
}

/// Creates `<root>/<repo_key>/<run_id>/` (with `logs/`), writes `run.json`, then spawns the shim
/// (`shim_exe shim_prefix_args... <dir>`) DETACHED, in its own new process group (`.pgid =
/// platform.own_group`, where the platform has one) so a signal to the caller's process group -- a
/// shell's Ctrl-C, a build tool's job control -- cannot reach it. Returns as soon as the shim
/// process exists and `spawned.json` names it; it does not wait for the shim to acquire its lock
/// (a window of an exec plus runtime start-up -- see `runs_shim.zig`, and `runs_read.RunState.starting`
/// for what a reader sees in it) or for the run's command to finish.
///
/// Every failure before the spawn removes the run directory it created, so `list` never shows a
/// run that no shim was ever started for. The shim start time is best effort (null reads as "no
/// match"); `spawned.json` is not: when it cannot be written the shim is killed and the start fails
/// with that error and the run directory removed, because a run that nothing names would read
/// `.crashed` while it runs.
///
/// The spawned shim process is reaped by a detached raw thread so it never becomes a zombie; that
/// thread's only job is `Child.wait`, and it discards the result -- the run's true outcome is
/// `exit.json` and the lock, written and released by the shim itself, never this parent's wait.
pub fn start(allocator: Allocator, io: Io, opts: StartOptions) !StartResult {
    for (opts.env) |e| {
        if (e.name.len == 0 or std.mem.findAny(u8, e.name, "=\x00") != null) return error.InvalidEnvName;
    }

    const created_ms = nowMs(io);
    const run_id = try generateRunId(allocator, io, created_ms);
    errdefer allocator.free(run_id);
    const dir_path = try runDirPath(allocator, opts.root, opts.repo_key, run_id);
    errdefer allocator.free(dir_path);

    // One call creates `root` and `repo_key` too.
    try Io.Dir.createDirPath(.cwd(), io, dir_path);
    // Declared before `dir` so it runs after `dir.close`: a handle held open would make the delete
    // fail on Windows.
    errdefer Io.Dir.cwd().deleteTree(io, dir_path) catch {};

    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "logs");

    var env_names = try allocator.alloc([]const u8, opts.env.len);
    defer allocator.free(env_names);
    for (opts.env, 0..) |e, i| env_names[i] = e.name;

    const record: RunRecord = .{
        .repo_key = opts.repo_key,
        .argv = opts.argv,
        .cwd = opts.cwd,
        .env_names = env_names,
        .created_ms = created_ms,
    };
    try writeRunRecord(allocator, io, dir, record);

    var shim_argv: std.ArrayList([]const u8) = .empty;
    defer shim_argv.deinit(allocator);
    try shim_argv.append(allocator, opts.shim_exe);
    try shim_argv.appendSlice(allocator, opts.shim_prefix_args);
    try shim_argv.append(allocator, dir_path);

    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (opts.env.len != 0) {
        env_map = std.process.Environ.Map.init(allocator);
        for (opts.env) |e| try env_map.?.put(e.name, e.value);
    }

    var child = try std.process.spawn(io, .{
        .argv = shim_argv.items,
        .cwd = .inherit,
        .environ_map = if (env_map) |*m| m else null,
        // The announcement pipe: the shim launches its command only on the go-byte below.
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = platform.own_group,
    });
    // From here the shim runs unannounced until `spawned.json` exists. A failure to write it kills the
    // shim (below) and removes the run, so the caller sees a failed start, never a run nothing can find.
    // Past the write nothing can fail, and the `deleteTree` above can no longer run on a directory
    // that is the shim's now (the shim launches nothing until the write is done).

    const pid = platform.childPid(child.id.?);
    // Read BEFORE the reaper thread is even spawned: the tightest this parent can get to the
    // instant `spawn` handed back a live pid, so a caller anchoring identity to this value leaves
    // the smallest possible window for that pid to be reused by an unrelated process before the
    // caller's own first observation of it (see `StartResult.shim_start_time`). A pid already
    // gone, an unreadable `/proc` or an allocator failure all read as null, which the doc above
    // says every caller must treat as "no match".
    const shim_start_time = proc.startTime(allocator, io, pid) catch null;

    const announced = blk: {
        if (comptime builtin.is_test) {
            if (test_fail_spawned_write) {
                // Long enough that a shim which did not wait for the go-byte would have launched.
                Io.sleep(io, .fromMilliseconds(test_announce_delay_ms), .awake) catch {};
                break :blk error.InjectedFault;
            }
        }
        writeJsonFileAtomic(allocator, io, dir, "spawned.json", SpawnedShim{
            .shim_pid = pid,
            .shim_start_time = shim_start_time,
        }) catch |e| break :blk e;
        // The go-byte: the shim launches the command on it.
        child.stdin.?.writeStreamingAll(io, &.{1}) catch |e| break :blk e;
        break :blk {};
    };
    // The pipe closes either way; without the byte the shim records `not_announced` on its own.
    child.stdin.?.close(io);
    child.stdin = null;
    announced catch |e| {
        // Nothing names this shim, so a reader would find the run `.crashed` while it ran. The shim has
        // launched nothing (it needs the go-byte), so killing it orphans nothing; the errdefers then
        // remove the run directory.
        child.kill(io);
        return e;
    };

    const reaper = struct {
        fn run(c: std.process.Child, i: Io) void {
            var child_copy = c;
            _ = child_copy.wait(i) catch {};
        }
    };
    if (std.Thread.spawn(.{}, reaper.run, .{ child, io })) |thread| {
        thread.detach();
    } else |_| {
        // Reaping thread failed to start: fall back to a blocking wait so we never leak a zombie,
        // at the cost of this call taking as long as the run does.
        _ = child.wait(io) catch {};
    }

    return .{ .run_id = run_id, .dir = dir_path, .pid = pid, .shim_start_time = shim_start_time };
}

// ── the run record's byte-exact codec ────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

test "start: a spawned.json that cannot be written fails the start, kills the shim and removes the run directory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    test_fail_spawned_write = true;
    defer test_fail_spawned_write = false;
    // A stand-in shim that outlives the call unless it is killed.
    try testing.expectError(error.InjectedFault, start(gpa, io, .{
        .root = root,
        .repo_key = "k",
        .argv = &.{"true"},
        .shim_exe = ts.sleep_exe_path,
        .shim_prefix_args = &.{"30"},
    }));
    var key_dir = try tmp.dir.openDir(io, "k", .{ .iterate = true });
    defer key_dir.close(io);
    var it = key_dir.iterate();
    try testing.expect(try it.next(io) == null); // no run directory left behind
}

test "run.json: every non-UTF-8 string round-trips byte-identically, carried as standard base64 with its discriminator beside it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Bytes the OS and a caller can hand us and UTF-8 cannot spell: a truncated sequence, a lone
    // continuation byte, a bare 0xff.
    const wild_arg = "--out=/tmp/caf\xe9";
    const wild_cwd = "/home/\x80scott/w\xff\xff\xffrk";
    const wild_key = "repo-\xfe";
    const wild_env = "W\xc3";
    const rec: RunRecord = .{
        .repo_key = wild_key,
        .argv = &.{ "build", wild_arg },
        .cwd = wild_cwd,
        .env_names = &.{ "PATH", wild_env },
        .created_ms = 1700000000123,
    };
    try writeRunRecord(gpa, io, tmp.dir, rec);

    const on_disk = try tmp.dir.readFileAlloc(io, "run.json", gpa, .limited(1 << 16));
    defer gpa.free(on_disk);
    // The record on disk is itself valid UTF-8, and each wild field is a JSON STRING with its
    // discriminator beside it -- never `Stringify`'s integer-array fallback, which is precisely what
    // the reader below could not parse back (01M2KN4JZ).
    try testing.expect(std.unicode.utf8ValidateSlice(on_disk));
    for ([_][]const u8{ "repo_key", "argv", "cwd", "env_names" }) |field| {
        const disc = try gpa.print("\"{s}{s}\":\"{s}\"", .{ field, encoding_suffix, base64_discriminator });
        defer gpa.free(disc);
        try testing.expect(std.mem.find(u8, on_disk, disc) != null);
    }

    // Standard RFC 4648 s4, not the URL-safe variant: no `-`/`_` in the text, and the standard
    // decoder gets the exact bytes back out of it.
    const cwd_start = std.mem.find(u8, on_disk, "\"cwd\":\"").? + "\"cwd\":\"".len;
    const cwd_end = std.mem.findScalarPos(u8, on_disk, cwd_start, '"').?;
    const cwd_text = on_disk[cwd_start..cwd_end];
    try testing.expect(std.mem.findAny(u8, cwd_text, "-_") == null);
    const dec = std.base64.standard.Decoder;
    const decoded = try gpa.alloc(u8, try dec.calcSizeForSlice(cwd_text));
    defer gpa.free(decoded);
    try dec.decode(decoded, cwd_text);
    try testing.expectEqualSlices(u8, wild_cwd, decoded);

    var back = try readRunRecord(gpa, io, tmp.dir);
    defer back.deinit();
    try testing.expectEqualSlices(u8, wild_key, back.value.repo_key);
    try testing.expectEqualSlices(u8, "build", back.value.argv[0]);
    try testing.expectEqualSlices(u8, wild_arg, back.value.argv[1]);
    try testing.expectEqualSlices(u8, wild_cwd, back.value.cwd.?);
    try testing.expectEqualSlices(u8, "PATH", back.value.env_names[0]);
    try testing.expectEqualSlices(u8, wild_env, back.value.env_names[1]);
    try testing.expectEqual(@as(i64, 1700000000123), back.value.created_ms);
    try testing.expectEqual(format_version, back.value.format_version);
}

test "run.json: an all-UTF-8 record is written exactly as the plain Stringify wrote it -- no discriminator on disk -- and reads back unchanged" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const rec: RunRecord = .{
        .repo_key = "enix",
        .argv = &.{ "zig", "build", "test" },
        .cwd = "/home/scott/caf\u{e9}",
        .env_names = &.{ "PATH", "HOME" },
        .created_ms = 1700000000123,
    };
    try writeRunRecord(gpa, io, tmp.dir, rec);

    const on_disk = try tmp.dir.readFileAlloc(io, "run.json", gpa, .limited(1 << 16));
    defer gpa.free(on_disk);
    // The paired positive for the test above: nothing already on disk changes shape, and a reader
    // that predates the discriminator sees the same bytes it always did.
    const plain = try std.json.Stringify.valueAlloc(gpa, rec, .{});
    defer gpa.free(plain);
    try testing.expectEqualStrings(plain, on_disk);
    try testing.expect(std.mem.find(u8, on_disk, encoding_suffix) == null);

    var back = try readRunRecord(gpa, io, tmp.dir);
    defer back.deinit();
    try testing.expectEqualStrings("enix", back.value.repo_key);
    try testing.expectEqualStrings("test", back.value.argv[2]);
    try testing.expectEqualStrings("/home/scott/caf\u{e9}", back.value.cwd.?);
    try testing.expectEqualStrings("HOME", back.value.env_names[1]);
}

test "readRunRecord: a record written in the OLD format, with no discriminator, still parses -- an unknown encoding reads as utf8, and a missing required field is still an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Byte-for-byte what the pre-01M2KN4JZ writer produced.
    const old_format =
        \\{"format_version":1,"repo_key":"enix","argv":["zig","build","test"],"cwd":"/home/scott/dev","env_names":["PATH"],"created_ms":1700000000123}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "run.json", .data = old_format });
    var old = try readRunRecord(gpa, io, tmp.dir);
    defer old.deinit();
    try testing.expectEqualStrings("enix", old.value.repo_key);
    try testing.expectEqual(@as(usize, 3), old.value.argv.len);
    try testing.expectEqualStrings("build", old.value.argv[1]);
    try testing.expectEqualStrings("/home/scott/dev", old.value.cwd.?);
    try testing.expectEqualStrings("PATH", old.value.env_names[0]);
    try testing.expectEqual(@as(i64, 1700000000123), old.value.created_ms);

    // An unknown spelling is not a licence to guess: it reads as utf8, exactly as an absent one
    // does, and a field the record never carried keeps its declared default.
    const unknown_discriminator =
        \\{"repo_key":"enix","argv":["zig"],"cwd":"/home/scott","cwd_encoding":"utf16","created_ms":7}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "run.json", .data = unknown_discriminator });
    var unknown = try readRunRecord(gpa, io, tmp.dir);
    defer unknown.deinit();
    try testing.expectEqualStrings("/home/scott", unknown.value.cwd.?);
    try testing.expectEqual(@as(usize, 0), unknown.value.env_names.len);
    try testing.expectEqual(format_version, unknown.value.format_version);

    // A field with no default is still required, as it was under `parseFromSlice`.
    try tmp.dir.writeFile(io, .{ .sub_path = "run.json", .data =
        \\{"argv":["zig"],"created_ms":7}
    });
    try testing.expectError(error.MissingField, readRunRecord(gpa, io, tmp.dir));
}
