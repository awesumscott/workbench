// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `exe_run` tool (`docs/server.md`, "Tool families -> exe_run"): the single subagent-callable
//! MCP front end onto `proc.runWindowsExe` (WSL's own direct-exec interop, never a shell). Runs a
//! Windows PE and returns `{exit_code, stdout, stderr, truncated, timed_out, duration_ms,
//! env_passed, still_running_windows_pid}`.
//!
//! **Not wired into any server** (per this task's brief: a sibling lane builds the server binary;
//! the orchestrator adds the registration at merge). `tool_table` is the schema-derivation input a
//! future server reads, mirroring `wait_tools.tool_table`'s role.
//!
//! **Why this tool is built BY HAND, not through `mcp.def`.** `docs/server.md` rules the wire
//! shape: an `args` element or `env` value is either a bare string (verbatim) or `{path: "<absolute
//! Linux path>"}` (translated via `wslpath -w`) -- a caller-visible UNION of two JSON shapes per
//! array element. `mcp.def`'s comptime schema derivation cannot describe a tagged union (its own
//! doc comment: "supported field types are bool, any integer, `[]const u8`, an enum, an optional,
//! a slice, or another such struct" -- a union is none of those), so this tool's schema and its
//! `call` are written directly, the same escape hatch `mcp.schemaFor`'s doc comment names ("build a
//! tool table entry by hand for a shape `def` cannot express") and the one `edt`'s own tools use.
//! `parseExeRunArgs` below walks the raw `std.json.Value` itself rather than reinterpreting the
//! wire contract into something `def` could derive (e.g. `wait_tools.EnvEntry`'s `is_path: bool`
//! flag shape) -- the doc's literal `{path: ...}` tagging is what a caller and this module's own
//! tests were written against, and narrowing it to fit `def` would be redefining the ruled shape to
//! fit the tool rather than building the tool the doc rules (`CLAUDE.md`, "'THIS SLICE' IS A
//! SCOPE-OUT WEARING SEQUENCING'S CLOTHES").
//!
//! **Path translation only through `{path: ...}`.** A bare string is passed to the Windows process
//! completely verbatim, never inspected for whether it "looks like" a path -- the same invariant
//! `proc.runWindowsExe` itself enforces one layer down.
//!
//! **A caller `WSLENV` key is refused**, and every `env` key is validated the same way
//! `proc.runWindowsExe` validates it (empty, or containing `=`, `:`, `/`, or NUL) -- this tool
//! refuses those AS AN ARGUMENT-SHAPE PROBLEM before ever calling into `proc`, so the refusal text
//! names the field directly; `proc.runWindowsExe`'s own checks are what still catches a bypass
//! attempt, if this parsing layer ever drifted from them.
//!
//! **Interpreter and non-PE refusals live in `proc.runWindowsExe`, not duplicated here**
//! (`error.NotAWindowsExecutable`, `error.ShellInterpreterRefused`, `error.ExeNotAbsolute` --
//! review finding 10's floor: realpath + an absolute-`exe` requirement, filed as 01M2JJ2xx's
//! remainder for the fuller PE version-resource identification).
//!
//! **Terminating the WSL-side interop child DOES end the Windows process** -- measured live
//! 2026-09-15 against a real, long-lived `PING.EXE -n 30 127.0.0.1`: `tasklist.exe` showed it
//! running, `child.kill(io)` was called, and two seconds later `tasklist.exe` showed nothing. This
//! tool still fills `still_running_windows_pid` from `tasklist.exe` after a timeout or
//! cancellation, per `docs/server.md`'s exe_run contract ("the result field
//! `still_running_windows_pid` exists either way"), for the case that measurement does not cover
//! (a Windows process that has already spawned a detached child of ITS OWN by the time it is
//! killed).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const mcp = @import("mcp");
const proc = @import("proc");

/// `docs/server.md`: "every `timeout_s` is required, and is capped at 900 s, the measured
/// survivable stdio call (01M2GTT47)".
pub const max_timeout_s: f64 = 900;

/// Default stdout/stderr capture bound when the caller does not name one -- `proc.runWindowsExe`'s
/// own default.
const default_stdout_max_bytes: usize = 1 << 20;

pub const ExeRunResult = struct {
    /// Null when the process never actually exited within this call (`timed_out`, `cancelled`, or
    /// a byte limit cut the read short -- `proc.WindowsRunResult.term`'s own doc comment).
    exit_code: ?i64,
    stdout: []const u8,
    stderr: []const u8,
    truncated: bool,
    timed_out: bool,
    cancelled: bool,
    duration_ms: i64,
    env_passed: []const []const u8,
    /// Filled from `tasklist.exe` only after a `timed_out`/`cancelled` call, when the Windows
    /// process was STILL found running (the case `docs/server.md` names this field for). Null
    /// otherwise -- including the common, measured case where killing the interop child already
    /// ended it.
    still_running_windows_pid: ?i64 = null,
};

// ---- manual JSON parsing (the union-shaped args/env values `mcp.def` cannot derive) --------------

const ParsedArgs = struct {
    exe: []const u8,
    args: []const proc.PathArg,
    cwd: ?[]const u8,
    env: []const proc.EnvEntry,
    timeout_s: f64,
    stdout_max_bytes: usize,
};

const ParseOutcome = union(enum) { ok: ParsedArgs, refused: []const u8 };

fn asObject(v: Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}
fn asString(v: Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}
fn asArray(v: Value) ?std.json.Array {
    return switch (v) {
        .array => |a| a,
        else => null,
    };
}
fn asNumber(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}
fn asInt(v: Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

/// True if `key` is safe to cross into the Windows environment -- the SAME shape
/// `proc.runWindowsExe` itself enforces (review finding 9); checked again here, as an
/// argument-shape refusal, so the message can name the field directly.
fn validEnvKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| switch (c) {
        '=', ':', '/', 0 => return false,
        else => {},
    };
    return true;
}

fn parseArgsArray(arena: Allocator, v: Value) !union(enum) { ok: []const proc.PathArg, refused: []const u8 } {
    const arr = asArray(v) orelse return .{ .refused = "args must be an array" };
    var out: std.ArrayList(proc.PathArg) = .empty;
    for (arr.items) |item| {
        switch (item) {
            .string => |s| try out.append(arena, .{ .text = s }),
            .object => |o| {
                if (o.count() != 1) return .{ .refused = "an args object entry must have exactly one key, `path`" };
                const p = o.get("path") orelse return .{ .refused = "an args object entry must have a `path` key -- path translation via `{path: ...}` values only" };
                const ps = asString(p) orelse return .{ .refused = "an args entry's `path` must be a string" };
                if (!std.fs.path.isAbsolute(ps)) return .{ .refused = "an args `path` entry must be an absolute Linux path" };
                try out.append(arena, .{ .path = ps });
            },
            else => return .{ .refused = "each args entry must be a string or {path: \"<absolute Linux path>\"}" },
        }
    }
    return .{ .ok = try out.toOwnedSlice(arena) };
}

fn parseEnvArray(arena: Allocator, v: Value) !union(enum) { ok: []const proc.EnvEntry, refused: []const u8 } {
    const arr = asArray(v) orelse return .{ .refused = "env must be an array" };
    var out: std.ArrayList(proc.EnvEntry) = .empty;
    for (arr.items) |item| {
        const eo = asObject(item) orelse return .{ .refused = "each env entry must be an object" };
        const key_v = eo.get("key") orelse return .{ .refused = "an env entry requires a `key`" };
        const key = asString(key_v) orelse return .{ .refused = "an env entry's `key` must be a string" };
        if (std.ascii.eqlIgnoreCase(key, "WSLENV")) return .{ .refused = "WSLENV is reserved; the server composes it itself from every env key" };
        if (!validEnvKey(key)) return .{ .refused = "an env `key` must be non-empty and free of '=', ':', '/', and NUL" };

        const has_value = eo.get("value") != null;
        const has_path = eo.get("path") != null;
        if (has_value == has_path) return .{ .refused = "an env entry requires EXACTLY ONE of `value` or `path`" };
        if (has_value) {
            const val = asString(eo.get("value").?) orelse return .{ .refused = "an env entry's `value` must be a string" };
            try out.append(arena, .{ .key = key, .value = val, .is_path = false });
        } else {
            const val = asString(eo.get("path").?) orelse return .{ .refused = "an env entry's `path` must be a string" };
            if (!std.fs.path.isAbsolute(val)) return .{ .refused = "an env `path` entry must be an absolute Linux path" };
            try out.append(arena, .{ .key = key, .value = val, .is_path = true });
        }
    }
    return .{ .ok = try out.toOwnedSlice(arena) };
}

fn parseExeRunArgs(arena: Allocator, v: Value) !ParseOutcome {
    const obj = asObject(v) orelse return .{ .refused = "arguments must be a JSON object" };

    const exe_v = obj.get("exe") orelse return .{ .refused = "exe is required" };
    const exe = asString(exe_v) orelse return .{ .refused = "exe must be a string" };
    if (!std.fs.path.isAbsolute(exe)) return .{ .refused = "exe must be an absolute Linux path" };

    var args: []const proc.PathArg = &.{};
    if (obj.get("args")) |av| {
        switch (try parseArgsArray(arena, av)) {
            .refused => |r| return .{ .refused = r },
            .ok => |a| args = a,
        }
    }

    var cwd: ?[]const u8 = null;
    if (obj.get("cwd")) |cv| {
        cwd = switch (cv) {
            .null => null,
            .string => |s| s,
            else => return .{ .refused = "cwd must be a string" },
        };
        if (cwd) |c| if (!std.fs.path.isAbsolute(c)) return .{ .refused = "cwd must be an absolute Linux path" };
    }

    var env: []const proc.EnvEntry = &.{};
    if (obj.get("env")) |ev| {
        switch (try parseEnvArray(arena, ev)) {
            .refused => |r| return .{ .refused = r },
            .ok => |e| env = e,
        }
    }

    const timeout_v = obj.get("timeout_s") orelse return .{ .refused = "timeout_s is required" };
    const timeout_s = asNumber(timeout_v) orelse return .{ .refused = "timeout_s must be a number" };
    if (timeout_s < 0) return .{ .refused = "timeout_s must not be negative" };
    if (timeout_s > max_timeout_s) return .{ .refused = "timeout_s exceeds the 900s cap" };

    var stdout_max_bytes: usize = default_stdout_max_bytes;
    if (obj.get("stdout_max_bytes")) |smb| {
        const n = asInt(smb) orelse return .{ .refused = "stdout_max_bytes must be an integer" };
        if (n <= 0) return .{ .refused = "stdout_max_bytes must be positive" };
        stdout_max_bytes = @intCast(n);
    }

    return .{ .ok = .{ .exe = exe, .args = args, .cwd = cwd, .env = env, .timeout_s = timeout_s, .stdout_max_bytes = stdout_max_bytes } };
}

// ---- still_running_windows_pid (tasklist.exe, argv, never a shell) -------------------------------

/// `stillRunningWindowsPid` (below), retried a few times over a short window: killing the WSL-side
/// interop child ends the real Windows process (measured, this file's module doc comment), but
/// Windows' own process teardown is not necessarily complete the INSTANT `child.kill(io)` returns,
/// so a single immediate `tasklist.exe` check can catch it mid-teardown and report a false
/// positive. Reports "still running" only if EVERY retry over ~1s still finds it; any retry that
/// finds it gone settles the answer immediately.
fn stillRunningWindowsPidSettled(gpa: Allocator, io: Io, exe_basename: []const u8) ?i64 {
    const attempts = 5;
    var i: usize = 0;
    while (i < attempts) : (i += 1) {
        const pid = stillRunningWindowsPid(gpa, io, exe_basename) orelse return null;
        if (i + 1 == attempts) return pid;
        Io.sleep(io, .fromMilliseconds(200), .awake) catch {};
    }
    unreachable;
}

/// Runs `tasklist.exe /FI "IMAGENAME eq <basename>" /FO CSV /NH` and returns the pid of the first
/// still-running match, or null if none. Best-effort: any failure to run or parse `tasklist.exe`
/// itself is treated as "no evidence it is still running", never a hard error -- this field exists
/// only to surface a residual `docs/server.md` names, not to gate the call's own result.
fn stillRunningWindowsPid(gpa: Allocator, io: Io, exe_basename: []const u8) ?i64 {
    const filter = std.fmt.allocPrint(gpa, "IMAGENAME eq {s}", .{exe_basename}) catch return null;
    defer gpa.free(filter);
    const run = std.process.run(gpa, io, .{
        .argv = &.{ "/mnt/c/Windows/System32/tasklist.exe", "/FI", filter, "/FO", "CSV", "/NH" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch return null;
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    const ok = switch (run.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return null;

    // CSV, no header: "PING.EXE","29072","Console","1","5,460 K". The pid is the second field.
    var lines = std.mem.tokenizeAny(u8, run.stdout, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ',');
        _ = fields.next() orelse continue; // image name
        const pid_field = fields.next() orelse continue;
        const trimmed = std.mem.trim(u8, pid_field, "\" ");
        const pid = std.fmt.parseInt(i64, trimmed, 10) catch continue;
        return pid;
    }
    return null;
}

// ---- the tool ------------------------------------------------------------------------------------

const CancelAdapter = struct {
    fn isRequested(ctx: ?*anyopaque) bool {
        const c: *const mcp.Cancel = @ptrCast(@alignCast(ctx.?));
        return c.isRequested();
    }
};

fn elapsedMs(from: Io.Timestamp, io: Io) i64 {
    return from.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
}

fn exeRunHandler(gpa: Allocator, io: Io, arena: Allocator, args_json: Value, cancel: *const mcp.Cancel) mcp.Outcome {
    const parsed = parseExeRunArgs(arena, args_json) catch return mcp.Outcome.err("oom");
    const pa = switch (parsed) {
        .refused => |msg| return mcp.Outcome.err(msg),
        .ok => |p| p,
    };

    const start = Io.Timestamp.now(io, .awake);
    const timeout_ms: i64 = @intFromFloat(@round(pa.timeout_s * 1000.0));
    const result = proc.runWindowsExe(gpa, io, .{
        .exe = pa.exe,
        .args = pa.args,
        .cwd = pa.cwd,
        .env = pa.env,
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
        .stdout_limit = .limited(pa.stdout_max_bytes),
        .stderr_limit = .limited(pa.stdout_max_bytes),
        .cancel = .{ .ctx = @constCast(cancel), .isRequested = CancelAdapter.isRequested },
    }) catch |e| switch (e) {
        error.OutOfMemory => return mcp.Outcome.err("oom"),
        error.ExeNotAbsolute => return mcp.Outcome.err("exe must be an absolute path"),
        error.NotAWindowsExecutable => return mcp.Outcome.err("exe is not a Windows executable (no MZ header)"),
        error.ShellInterpreterRefused => return mcp.Outcome.err("exe is a shell interpreter -- exe_run refuses a generic command runner one interop hop away"),
        error.EnvKeyWslenvReserved => return mcp.Outcome.err("WSLENV is reserved"),
        error.EnvKeyInvalid => return mcp.Outcome.err("an env key is empty or contains '=', ':', '/', or NUL"),
        error.EnvKeyDuplicate => return mcp.Outcome.err("two env entries name the same key"),
        error.PathTranslationFailed => return mcp.Outcome.err("wslpath -w failed to translate a `path` value"),
        else => return mcp.Outcome.err("exe_run failed"),
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    defer gpa.free(result.env_passed);

    var still_running: ?i64 = null;
    if (result.timed_out or result.cancelled) {
        still_running = stillRunningWindowsPidSettled(gpa, io, std.fs.path.basename(pa.exe));
    }

    const out_val = ExeRunResult{
        .exit_code = if (result.term) |t| switch (t) {
            .exited => |c| c,
            else => null,
        } else null,
        .stdout = result.stdout,
        .stderr = result.stderr,
        .truncated = result.truncated,
        .timed_out = result.timed_out,
        .cancelled = result.cancelled,
        .duration_ms = elapsedMs(start, io),
        .env_passed = result.env_passed,
        .still_running_windows_pid = still_running,
    };
    const text = std.json.Stringify.valueAlloc(arena, out_val, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.ok(text);
}

fn call(_: void, gpa: Allocator, io: Io, arena: Allocator, args: Value, out: *std.ArrayList(u8), cancel: *const mcp.Cancel) Allocator.Error!bool {
    const outcome = exeRunHandler(gpa, io, arena, args, cancel);
    try out.appendSlice(gpa, outcome.text);
    return outcome.is_error;
}

/// The exact schema `docs/server.md`'s "Tool families -> exe_run" and "Paths" tables rule: `exe`
/// and `timeout_s` required, everything else optional, `args`/`env` elements the union shape
/// `mcp.def` cannot derive (this file's own module doc comment).
///
/// **Built from `++`-joined double-quoted literals, never a multi-line `\\` string.** `mcp.zig`'s
/// `tools/list` splices `Tool.schema` bytes straight into the response line (`resp.appendSlice(gpa,
/// t.schema)`, no re-encoding) -- a raw literal `\n` inside the schema (which Zig's `\\` multi-line
/// string syntax inserts BETWEEN each continued line) becomes a raw newline byte in that line,
/// breaking the newline-delimited JSON-RPC framing every response otherwise guarantees. Caught only
/// once this tool was actually wired into a live `serve` dispatch (its own standalone tests never
/// drove it through `mcp.Server`): registering `exe_run` here turned this from a latent defect into
/// a `selftest` failure (`tools/list` response split across 9 lines instead of the expected 2).
const exe_run_schema = "{\"type\":\"object\",\"properties\":{" ++
    "\"exe\":{\"type\":\"string\",\"description\":\"Absolute Linux path to the .exe.\"}," ++
    "\"args\":{\"type\":\"array\",\"items\":{},\"description\":\"Each entry is a string (passed verbatim) or {\\\"path\\\":\\\"<absolute Linux path>\\\"} (translated via wslpath -w).\"}," ++
    "\"cwd\":{\"type\":\"string\",\"description\":\"Absolute Linux path.\"}," ++
    "\"env\":{\"type\":\"array\",\"items\":{\"type\":\"object\"},\"description\":\"Each entry is {key, value} or {key, path} (path values are translated via wslpath -w).\"}," ++
    "\"timeout_s\":{\"type\":\"number\",\"description\":\"Required; capped at 900.\"}," ++
    "\"stdout_max_bytes\":{\"type\":\"integer\",\"description\":\"Caps stdout and stderr capture; default 1 MiB.\"}" ++
    "},\"required\":[\"exe\",\"timeout_s\"],\"additionalProperties\":false}";

pub const tool_table = [_]mcp.Tool(void){
    .{
        .name = "exe_run",
        .description = "Runs a Windows PE directly through WSL interop (never a shell) and returns its exit_code, stdout, stderr, and timing. The environment is exactly `env`; path translation is explicit via {path: ...} values only.",
        .annotations = .{ .read_only = false, .destructive = false, .is_write = false },
        .schema = exe_run_schema,
        .call = call,
    },
};

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

fn parseObj(arena: Allocator, json_text: []const u8) !Value {
    const parsed = try std.json.parseFromSlice(Value, arena, json_text, .{});
    return parsed.value;
}

test "tool_table: one entry, matching docs/server.md's exe_run row" {
    try testing.expectEqual(@as(usize, 1), tool_table.len);
    try testing.expectEqualStrings("exe_run", tool_table[0].name);
}

test "exe_run_schema: valid JSON, and -- unlike a multi-line `\\` string -- carries no raw newline byte, since mcp.zig splices it straight into one JSON-RPC response line" {
    try testing.expect(std.mem.indexOfScalar(u8, exe_run_schema, '\n') == null);
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, exe_run_schema, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("object", parsed.value.object.get("type").?.string);
    const required = parsed.value.object.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 2), required.len);
}

test "parseExeRunArgs: exe and timeout_s are required" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const missing_exe = try parseObj(arena, "{\"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, missing_exe)) == .refused);

    const missing_timeout = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\"}");
    try testing.expect((try parseExeRunArgs(arena, missing_timeout)) == .refused);
}

test "parseExeRunArgs: exe and cwd must be absolute" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rel_exe = try parseObj(arena, "{\"exe\": \"x.exe\", \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, rel_exe)) == .refused);

    const rel_cwd = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"cwd\": \"rel\", \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, rel_cwd)) == .refused);
}

test "parseExeRunArgs: an args entry is a string or {path: ...} only -- never a bare-looking-like-a-path string inferred" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ok = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"args\": [\"/looks/like/a/path\", {\"path\": \"/tmp\"}], \"timeout_s\": 5}");
    const res = try parseExeRunArgs(arena, ok);
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 2), res.ok.args.len);
    try testing.expect(res.ok.args[0] == .text);
    try testing.expectEqualStrings("/looks/like/a/path", res.ok.args[0].text);
    try testing.expect(res.ok.args[1] == .path);
    try testing.expectEqualStrings("/tmp", res.ok.args[1].path);

    // A number, bool, or an object with the wrong key are all refused, never coerced.
    const bad_number = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"args\": [42], \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, bad_number)) == .refused);

    const bad_key = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"args\": [{\"file\": \"/tmp\"}], \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, bad_key)) == .refused);

    const relative_path_tag = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"args\": [{\"path\": \"relative\"}], \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, relative_path_tag)) == .refused);
}

test "parseExeRunArgs: a caller WSLENV key is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"WSLENV\", \"value\": \"FOO\"}], \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, v)) == .refused);
}

test "parseExeRunArgs: an env entry needs exactly one of value or path, and an invalid key is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const neither = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"FOO\"}], \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, neither)) == .refused);

    const both = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"FOO\", \"value\": \"a\", \"path\": \"/tmp\"}], \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, both)) == .refused);

    const bad_key = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"A=B\", \"value\": \"v\"}], \"timeout_s\": 5}");
    try testing.expect((try parseExeRunArgs(arena, bad_key)) == .refused);

    const ok = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"FOO\", \"value\": \"bar\"}, {\"key\": \"BAZ\", \"path\": \"/tmp\"}], \"timeout_s\": 5}");
    const res = try parseExeRunArgs(arena, ok);
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 2), res.ok.env.len);
    try testing.expect(!res.ok.env[0].is_path);
    try testing.expect(res.ok.env[1].is_path);
}

test "parseExeRunArgs: timeout_s bounds and stdout_max_bytes validation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const negative = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": -1}");
    try testing.expect((try parseExeRunArgs(arena, negative)) == .refused);

    const too_long = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 901}");
    try testing.expect((try parseExeRunArgs(arena, too_long)) == .refused);

    const bad_bytes = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"stdout_max_bytes\": 0}");
    try testing.expect((try parseExeRunArgs(arena, bad_bytes)) == .refused);

    const ok = try parseObj(arena, "{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"stdout_max_bytes\": 4096}");
    const res = try parseExeRunArgs(arena, ok);
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 4096), res.ok.stdout_max_bytes);
}

fn realWindowsExe(io: Io) ?[]const u8 {
    const p = "/mnt/c/Windows/System32/whoami.exe";
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

test "exe_run end-to-end: runs a real Windows PE through the handler and returns valid JSON" {
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const json_text = try std.fmt.allocPrint(arena, "{{\"exe\": \"{s}\", \"timeout_s\": 15}}", .{exe});
    const args_json = try parseObj(arena, json_text);

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try call({}, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(!is_error);

    const parsed = try std.json.parseFromSlice(ExeRunResult, arena, out.items, .{ .ignore_unknown_fields = true });
    try testing.expect(parsed.value.exit_code.? == 0);
    try testing.expect(parsed.value.stdout.len > 0);
    try testing.expect(!parsed.value.timed_out);
    try testing.expect(!parsed.value.truncated);
}

test "exe_run: refuses a caller-supplied non-PE exe with a plain error string, never a crash" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notreally.exe", .data = "not a PE" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const not_pe = try std.fs.path.join(gpa, &.{ dir_path, "notreally.exe" });
    defer gpa.free(not_pe);

    const json_text = try std.fmt.allocPrint(arena, "{{\"exe\": \"{s}\", \"timeout_s\": 5}}", .{not_pe});
    const args_json = try parseObj(arena, json_text);

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try call({}, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(is_error);
    try testing.expect(out.items.len > 0);
}

test "exe_run: refuses a shell-interpreter exe" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cmd.exe", .data = "MZ fake header" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const fake_cmd = try std.fs.path.join(gpa, &.{ dir_path, "cmd.exe" });
    defer gpa.free(fake_cmd);

    const json_text = try std.fmt.allocPrint(arena, "{{\"exe\": \"{s}\", \"timeout_s\": 5}}", .{fake_cmd});
    const args_json = try parseObj(arena, json_text);

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try call({}, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(is_error);
}

test "exe_run: bounded with timed_out, and the underlying Windows process is confirmed gone (measured, not assumed)" {
    const gpa = testing.allocator;
    const io = testing.io;
    Io.Dir.accessAbsolute(io, "/mnt/c/Windows/System32/PING.EXE", .{}) catch return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args_json = try parseObj(arena,
        \\{"exe": "/mnt/c/Windows/System32/PING.EXE", "args": ["-n", "30", "127.0.0.1"], "timeout_s": 2}
    );

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try call({}, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(!is_error);

    const parsed = try std.json.parseFromSlice(ExeRunResult, arena, out.items, .{ .ignore_unknown_fields = true });
    try testing.expect(parsed.value.timed_out);
    try testing.expect(parsed.value.exit_code == null);
    // The measured mechanism (this file's module doc comment): killing the interop child ends the
    // real Windows process, so `still_running_windows_pid` reads null here, not merely by luck.
    try testing.expect(parsed.value.still_running_windows_pid == null);
}
