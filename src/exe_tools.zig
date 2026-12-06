// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `exe_run` tool (`docs/server.md`, "Tool families -> exe_run"): the single subagent-callable
//! MCP front end onto `proc.runWindowsExe` (WSL's own direct-exec interop, never a shell). Runs a
//! Windows PE and returns `{exit_code, stdout, stderr, truncated, timed_out, cancelled, duration_ms,
//! env_passed, still_running_windows_pids, lossy}`. `tool_table` is registered by `registry.zig`.
//!
//! **Built through `mcp.def`, so its schema and its parser are one type.** `docs/server.md` rules the
//! wire shape: an `args` element or `env` value is either a bare string (verbatim) or `{path:
//! "<absolute Linux path>"}` (translated via `wslpath -w`). That is `ArgValue`, a `union(enum)` whose
//! `text` variant is `mcp`'s untagged form and whose `path` variant is its keyed form, so the
//! advertised `oneOf` and the strict parser's refusals both come from `ExeRunArgs` itself. What a type
//! cannot say -- an absolute path, a valid env key, the timeout cap -- `validate` refuses after
//! parsing, naming the same JSON path the parser would.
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
//! **Non-PE and allowlist refusals live in `proc.runWindowsExe`, not duplicated here**
//! (`error.NotAWindowsExecutable`, `error.ExeNotAbsolute` -- review finding 10's floor: realpath + an
//! absolute-`exe` requirement).
//!
//! **The allowlist is resolved HERE, from config, and handed down as already-real-path'd data**
//! (RULED 01M2VMXA1N, 2026-09-20, carrier 01M2JQYN8): `exe_run` used to refuse a fixed deny-list of
//! named shell interpreters, which was both incomplete (`forfiles.exe`, `mshta.exe`, Git-for-Windows
//! `sh.exe` were never in it) and structurally unrepairable (a byte-patched PE `OriginalFilename`
//! defeats identity-by-metadata itself). Inverted: `exeRunHandler` resolves `config.exeAllowlistFor`
//! (`.workbench.json`'s project-relative `exe` entries, unioned with the host config's absolute
//! ones -- the same two-layer shape `scratch.zig` already uses for scratch roots, chosen over a new
//! config shape per `known-shape-first.md`) against the caller's raw `exe` path, and passes the
//! resolved, already-realpath'd list to `proc.runWindowsExe` as `allowlist`; `proc.runWindowsExe`
//! itself makes the actual check, against `real_exe`, so a rename/symlink/metadata trick cannot
//! launder an unlisted binary past it. Empty (no config anywhere) is default-deny.
//!
//! **Terminating the WSL-side interop child DOES end the Windows process** -- measured live
//! 2026-09-15 against a real, long-lived `PING.EXE -n 30 127.0.0.1`: `tasklist.exe` showed it
//! running, `child.kill(io)` was called, and two seconds later `tasklist.exe` showed nothing. This
//! tool still fills `still_running_windows_pids` from `tasklist.exe` after a timeout or
//! cancellation, per `docs/server.md`'s exe_run contract, for the case that measurement does not
//! cover (a Windows process that has already spawned a detached child of ITS OWN by the time it is
//! killed).
//!
//! **On native Windows the list is exact**: the child leads a Job Object (`platform_windows.zig`), so
//! `platform.groupMembers` lists the job's own live processes and an unrelated process of the same
//! image is never reported, nor does a settle check wait on one. The rest of this comment is the WSL
//! host, which cannot see a Windows job.
//!
//! **On a WSL host those pids are matched by image name, so they are candidates, not an identity** (wave-2 review
//! A28). WSL interop exposes no Windows pid for the process it launched, and `tasklist.exe` filters
//! by image name only, so any same-named Windows process -- a sibling lane's `enixnet.exe`, another
//! agent's `PING.EXE` -- matches too. The field is therefore a LIST of every same-named process still
//! running, never a single pid presented as this call's own (the single-pid form named an unrelated
//! process as this call's whenever one shared the name -- this file's own timeout test failed that
//! way once while sibling lanes ran the same suite on the host). The settle checks are bounded in
//! total by `settle_budget_ms`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const mcp = @import("mcp");
const proc = @import("proc");
const config = @import("config");
const platform = @import("platform");

/// The home directory is `Ctx.home`, the same seam `scratch_tools.zig` reads (`workbench_main.zig`'s
/// `main` resolves it once from `platform.homeDir`; every test here instead passes a `Ctx` naming a
/// `testing.tmpDir` fixture, so no test run ever resolves against the real
/// `~/.config/workbench/config.json`). Null when the environment names none: `exe_run` then refuses,
/// since the allowlist's host half cannot be located.
const Ctx = @import("ctx").Ctx;

/// Default stdout/stderr capture bound when the caller does not name one -- `proc.runWindowsExe`'s
/// own default.
pub const default_stdout_max_bytes: usize = 1 << 20;
comptime {
    // The description and docs/server.md state it in whole MiB.
    std.debug.assert(default_stdout_max_bytes % (1 << 20) == 0);
}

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
    /// After a `timed_out`/`cancelled` call only: every Windows process whose image name equals
    /// `exe`'s basename that `tasklist.exe` still found running once the settle window ended. Matched
    /// by NAME (this module's doc comment), so it may include unrelated same-named processes. Empty
    /// otherwise -- including the common, measured case where killing the interop child already
    /// ended it.
    still_running_windows_pids: []const i64 = &.{},
    /// `stdout` or `stderr` was not valid UTF-8 -- a Windows console program writes its OEM or ANSI
    /// code page, not UTF-8 -- and has U+FFFD in place of each invalid sequence (`mcp.jsonText`). A
    /// character cut in half by `stdout_max_bytes` is dropped, not replaced, so a cut alone is never
    /// lossy.
    lossy: bool = false,
};

/// The JSON text of one finished run: `ExeRunResult` through `mcp.jsonText`, with a stream its byte
/// limit cut short first losing the partial character at its end (`mcp.utf8CutTail`).
fn resultText(arena: Allocator, result: proc.WindowsRunResult, stdout_max_bytes: usize, duration_ms: i64, still_running: []const i64) Allocator.Error![]const u8 {
    const cut = struct {
        fn stream(bytes: []const u8, truncated: bool, limit: usize) []const u8 {
            return if (truncated and bytes.len >= limit) mcp.utf8CutTail(bytes) else bytes;
        }
    };
    return mcp.jsonText(arena, ExeRunResult{
        .exit_code = if (result.term) |t| switch (t) {
            .exited => |c| c,
            else => null,
        } else null,
        .stdout = cut.stream(result.stdout, result.truncated, stdout_max_bytes),
        .stderr = cut.stream(result.stderr, result.truncated, stdout_max_bytes),
        .truncated = result.truncated,
        .timed_out = result.timed_out,
        .cancelled = result.cancelled,
        .duration_ms = duration_ms,
        .env_passed = result.env_passed,
        .still_running_windows_pids = still_running,
    });
}

// ---- arguments: shape from `ExeRunArgs` (via `mcp.def`), then what a type cannot say (`validate`) --

/// One `args` element or `env` value (`docs/server.md` exe_run): a bare JSON string, passed verbatim,
/// or `{"path": "<absolute Linux path>"}`, translated by `wslpath -w`.
pub const ArgValue = union(enum) {
    /// Passed to the Windows process byte for byte, never inspected for looking like a path.
    text: []const u8,
    path: []const u8,

    pub const mcp_untagged = .text;
};

pub const EnvEntry = struct {
    key: []const u8,
    value: ArgValue,
};

pub const ExeRunArgs = struct {
    exe: []const u8,
    args: []const ArgValue = &.{},
    cwd: ?[]const u8 = null,
    env: []const EnvEntry = &.{},
    timeout_s: f64,
    stdout_max_bytes: usize = default_stdout_max_bytes,
};

/// `ExeRunArgs` in `proc.runWindowsExe`'s own shapes, every check `validate` makes already passed.
const Validated = struct {
    exe: []const u8,
    args: []const proc.PathArg,
    cwd: ?[]const u8,
    env: []const proc.EnvEntry,
    timeout_s: f64,
    stdout_max_bytes: usize,
};

const ValidateOutcome = union(enum) { ok: Validated, refused: []const u8 };

/// What this host calls a native absolute path: refusals name it so a Windows host is not told to
/// supply a Linux path.
const abs_path_noun = if (builtin.os.tag == .windows) "an absolute Windows path" else "an absolute Linux path";

fn refuse(arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!ValidateOutcome {
    return .{ .refused = try arena.print(fmt, args) };
}

/// Every refusal the `ExeRunArgs` type cannot express, each naming the JSON path it is about in the
/// strict parser's own `<path>: <message>` form: an absolute `exe`, `cwd` and `path` value; an env
/// key that is valid and not `WSLENV`; `timeout_s` within 0..`proc.max_timeout_s`; a positive `stdout_max_bytes`.
fn validate(arena: Allocator, a: ExeRunArgs) Allocator.Error!ValidateOutcome {
    if (!Io.Dir.path.isAbsolute(a.exe)) return refuse(arena, "exe: must be {s}", .{abs_path_noun});

    const args = try arena.alloc(proc.PathArg, a.args.len);
    for (a.args, args, 0..) |in, *out, i| switch (in) {
        .text => |t| out.* = .{ .text = t },
        .path => |p| {
            if (!Io.Dir.path.isAbsolute(p)) return refuse(arena, "args[{d}].path: must be {s}", .{ i, abs_path_noun });
            out.* = .{ .path = p };
        },
    };

    if (a.cwd) |c| if (!Io.Dir.path.isAbsolute(c)) return refuse(arena, "cwd: must be {s}", .{abs_path_noun});

    const env = try arena.alloc(proc.EnvEntry, a.env.len);
    for (a.env, env, 0..) |in, *out, i| {
        if (std.ascii.eqlIgnoreCase(in.key, "WSLENV")) return refuse(arena, "env[{d}].key: WSLENV is reserved; the server composes it itself from every env key", .{i});
        if (!proc.validEnvKey(in.key)) return refuse(arena, "env[{d}].key: must be non-empty and free of '=', ':', '/', and NUL", .{i});
        switch (in.value) {
            .text => |t| out.* = .{ .key = in.key, .value = t, .is_path = false },
            .path => |p| {
                if (!Io.Dir.path.isAbsolute(p)) return refuse(arena, "env[{d}].value.path: must be {s}", .{ i, abs_path_noun });
                out.* = .{ .key = in.key, .value = p, .is_path = true };
            },
        }
    }

    if (!(a.timeout_s >= 0)) return refuse(arena, "timeout_s: must not be negative", .{});
    if (a.timeout_s > proc.max_timeout_s) return refuse(arena, "timeout_s: exceeds the {d} s cap", .{proc.max_timeout_s});
    if (a.stdout_max_bytes == 0) return refuse(arena, "stdout_max_bytes: must be positive", .{});

    return .{ .ok = .{ .exe = a.exe, .args = args, .cwd = a.cwd, .env = env, .timeout_s = a.timeout_s, .stdout_max_bytes = a.stdout_max_bytes } };
}

// ---- still_running_windows_pids (the run's own job natively; tasklist.exe on a WSL host) ----------

/// The whole settle window's budget: every `tasklist.exe` run and every pause between them fits
/// inside it, so a timed-out or cancelled call returns at most this long after its own bound
/// (wave-2 review A28: five checks of up to 10 s each could add ~51 s past the `proc.max_timeout_s` cap).
pub const settle_budget_ms: i64 = 5000;
const settle_attempts: usize = 5;
const settle_pause_ms: i64 = 200;

/// The query's context for a run: the group its child led.
const GroupQuery = struct { leader: platform.GroupLeader };

/// The run's own group when the platform can list one (native Windows: the child's Job Object, so an
/// unrelated process of the same image is never reported); else `tasklistQuery` by image name, the
/// only view a WSL host has of a Windows process (`ctx` is a `*const GroupQuery`).
fn groupOrImageQuery(ctx: ?*anyopaque, gpa: Allocator, io: Io, image_name: []const u8, timeout_ms: i64) ?[]i64 {
    const g: *const GroupQuery = @ptrCast(@alignCast(ctx.?));
    const members = (platform.groupMembers(gpa, g.leader) catch return null) orelse
        return tasklistQuery(null, gpa, io, image_name, timeout_ms);
    defer gpa.free(members);
    const out = gpa.alloc(i64, members.len) catch return null;
    for (out, members) |*o, m| o.* = m;
    return out;
}

/// One `tasklist.exe` image-name query: the pids it found, or null when it could not be run or
/// read within `timeout_ms` (caller-owned slice).
const TasklistQuery = *const fn (ctx: ?*anyopaque, gpa: Allocator, io: Io, image_name: []const u8, timeout_ms: i64) ?[]i64;

/// `query` retried over a short window: killing the WSL-side interop child ends the real Windows
/// process (measured, this file's module doc comment), but Windows' own teardown is not necessarily
/// complete the INSTANT `child.kill(io)` returns, so a single immediate check can catch it
/// mid-teardown. Reports the matches of the LAST check, and stops early at the first check that
/// finds none. Every check and pause is bounded by what is left of `settle_budget_ms`; a check that
/// cannot run is "no evidence", never a failure of the call.
fn stillRunningWindowsPidsSettled(gpa: Allocator, io: Io, image_name: []const u8, query: TasklistQuery, ctx: ?*anyopaque, budget_ms: i64) []i64 {
    const start = Io.Timestamp.now(io, .awake);
    var last: []i64 = &.{};
    var i: usize = 0;
    while (i < settle_attempts) : (i += 1) {
        const remaining = budget_ms - start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        if (remaining <= 0) break;
        const found = query(ctx, gpa, io, image_name, remaining) orelse break;
        gpa.free(last);
        last = found;
        if (found.len == 0 or i + 1 == settle_attempts) break;
        const left = budget_ms - start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        if (left <= settle_pause_ms) break;
        Io.sleep(io, .fromMilliseconds(settle_pause_ms), .awake) catch {};
    }
    return last;
}

/// Every pid in `tasklist.exe /FO CSV /NH` output (`"PING.EXE","29072","Console","1","5,460 K"`;
/// the pid is the second field). Lines that do not parse are skipped. Caller-owned.
fn parseTasklistPids(gpa: Allocator, csv: []const u8) ![]i64 {
    var out: std.ArrayList(i64) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.tokenizeAny(u8, csv, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ',');
        _ = fields.next() orelse continue; // image name
        const pid_field = fields.next() orelse continue;
        const pid = std.fmt.parseInt(i64, std.mem.trim(u8, pid_field, "\" "), 10) catch continue;
        try out.append(gpa, pid);
    }
    return out.toOwnedSlice(gpa);
}

/// `tasklist.exe` as the host reaches it: through WSL's `/mnt/c` mount from Linux, directly on Windows.
const tasklist_exe = if (builtin.os.tag == .windows) "C:\\Windows\\System32\\tasklist.exe" else "/mnt/c/Windows/System32/tasklist.exe";

/// Runs `tasklist.exe /FI "IMAGENAME eq <name>" /FO CSV /NH` by argv, bounded by `timeout_ms`.
fn tasklistQuery(_: ?*anyopaque, gpa: Allocator, io: Io, image_name: []const u8, timeout_ms: i64) ?[]i64 {
    const filter = gpa.print("IMAGENAME eq {s}", .{image_name}) catch return null;
    defer gpa.free(filter);
    const run = std.process.run(gpa, io, .{
        .argv = &.{ tasklist_exe, "/FI", filter, "/FO", "CSV", "/NH" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
    }) catch return null;
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    const ok = switch (run.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return null;
    return parseTasklistPids(gpa, run.stdout) catch null;
}

// ---- the tool ------------------------------------------------------------------------------------

fn elapsedMs(from: Io.Timestamp, io: Io) i64 {
    return from.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
}

fn exeRunHandler(ctx: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ExeRunArgs, cancel: *const mcp.Cancel) mcp.Outcome {
    const validated = validate(arena, args) catch return mcp.Outcome.err("oom");
    const pa = switch (validated) {
        .refused => |msg| return mcp.Outcome.err(msg),
        .ok => |p| p,
    };

    // RULED 01M2VMXA1N: the allowlist is config, resolved fresh on every call (docs/server.md's "no
    // restart needed after an edit" rule, the same one `config.scratchRootsFor` already follows) --
    // never a caller-facing parameter, exactly as `scratch.zig`'s scratch roots are config, not an
    // argument, so an unlisted `exe` cannot be walked around by simply asking for it differently.
    const home = ctx.home orelse return mcp.Outcome.err("exe_run: " ++ platform.no_home_detail ++ "; the host allowlist ~/.config/workbench/config.json cannot be located");
    const allowlist = switch (config.exeAllowlistFor(io, gpa, pa.exe, home) catch |e| switch (e) {
        error.OutOfMemory => return mcp.Outcome.err("oom"),
        else => return mcp.Outcome.err(arena.print("exe_run: could not read config: {s}", .{@errorName(e)}) catch return mcp.Outcome.err("oom")),
    }) {
        .ok => |list| list,
        .invalid => |p| {
            defer p.deinit(gpa);
            return mcp.Outcome.err(arena.print("exe_run: {f}", .{p}) catch return mcp.Outcome.err("oom"));
        },
    };
    defer config.freeStrings(gpa, allowlist);

    const start = Io.Timestamp.now(io, .awake);
    const timeout_ms: i64 = @intFromFloat(@round(pa.timeout_s * 1000.0));
    const result = proc.runWindowsExe(gpa, io, .{
        .exe = pa.exe,
        .args = pa.args,
        .cwd = pa.cwd,
        .env = pa.env,
        .allowlist = allowlist,
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
        .stdout_limit = .limited(pa.stdout_max_bytes),
        .stderr_limit = .limited(pa.stdout_max_bytes),
        .cancel = .of(cancel),
    }) catch |e| switch (e) {
        error.OutOfMemory => return mcp.Outcome.err("oom"),
        error.ExeNotAbsolute => return mcp.Outcome.err("exe must be an absolute path"),
        error.NotAWindowsExecutable => return mcp.Outcome.err("exe is not a Windows executable (no MZ header)"),
        error.ExeNotAllowlisted => return mcp.Outcome.err("exe is not on the configured allowlist -- exe_run launches only a program the config explicitly names"),
        error.EnvKeyWslenvReserved => return mcp.Outcome.err("WSLENV is reserved"),
        error.EnvKeyInvalid => return mcp.Outcome.err("an env key is empty or contains '=', ':', '/', or NUL"),
        error.EnvKeyDuplicate => return mcp.Outcome.err("two env entries name the same key"),
        error.PathTranslationFailed => return mcp.Outcome.err("wslpath -w failed to translate a `path` value"),
        error.UserEnvironmentUnavailable => return mcp.Outcome.err("exe_run: the user's default Windows environment could not be read (CreateEnvironmentBlock failed)"),
        else => return mcp.Outcome.err("exe_run failed"),
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    defer gpa.free(result.env_passed);
    defer gpa.free(result.image_name);

    var still_running: []i64 = &.{};
    defer gpa.free(still_running);
    if (result.timed_out or result.cancelled) {
        var group: GroupQuery = .{ .leader = result.group_leader };
        still_running = stillRunningWindowsPidsSettled(gpa, io, result.image_name, groupOrImageQuery, &group, settle_budget_ms);
    }

    const text = resultText(arena, result, pa.stdout_max_bytes, elapsedMs(start, io), still_running) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.ok(text);
}

pub const tool_table = [_]mcp.Tool(Ctx){
    mcp.def(
        Ctx,
        ExeRunArgs,
        "exe_run",
        std.fmt.comptimePrint("Runs a Windows PE directly through WSL interop (never a shell) and returns its exit_code, stdout, stderr, and timing. `exe` and `cwd` are absolute Linux paths. Each `args` element, and each `env` entry's `value`, is a string passed verbatim or {{\"path\": \"<absolute Linux path>\"}} translated by wslpath -w; nothing else is ever translated. The program starts from the user's default Windows environment with `env` ([{{key, value}}]) layered on top; the server's own environment never crosses. `timeout_s` is required and capped at {d}; `stdout_max_bytes` caps stdout and stderr each (default {d} MiB).", .{ proc.max_timeout_s, default_stdout_max_bytes >> 20 }),
        .{ .read_only = false, .destructive = false },
        exeRunHandler,
    ),
};

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const ts = @import("test_support");

fn parseObj(arena: Allocator, json_text: []const u8) !Value {
    const parsed = try std.json.parseFromSlice(Value, arena, json_text, .{});
    return parsed.value;
}

test "tool_table: one entry, matching docs/server.md's exe_run row" {
    try testing.expectEqual(@as(usize, 1), tool_table.len);
    try testing.expectEqualStrings("exe_run", tool_table[0].name);
}

test "exe_run's schema is exactly mcp.schemaFor(ExeRunArgs): valid JSON with no raw newline byte (mcp.zig splices it into one JSON-RPC line), additionalProperties:false at the top and in every env entry, args elements a string-or-{path} oneOf" {
    const schema = tool_table[0].schema;
    try testing.expectEqualStrings(mcp.schemaFor(ExeRunArgs), schema);
    try testing.expect(std.mem.findScalar(u8, schema, '\n') == null);
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, schema, .{});
    defer parsed.deinit();
    const top = parsed.value.object;
    try testing.expectEqualStrings("object", top.get("type").?.string);
    try testing.expect(!top.get("additionalProperties").?.bool);
    const required = top.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 2), required.len);
    try testing.expectEqualStrings("exe", required[0].string);
    try testing.expectEqualStrings("timeout_s", required[1].string);

    const props = top.get("properties").?.object;
    const arg_forms = props.get("args").?.object.get("items").?.object.get("oneOf").?.array.items;
    try testing.expectEqual(@as(usize, 2), arg_forms.len);
    try testing.expectEqualStrings("string", arg_forms[0].object.get("type").?.string);
    try testing.expectEqualStrings("path", arg_forms[1].object.get("required").?.array.items[0].string);
    try testing.expect(!arg_forms[1].object.get("additionalProperties").?.bool);

    const env_entry = props.get("env").?.object.get("items").?.object;
    try testing.expect(!env_entry.get("additionalProperties").?.bool);
    try testing.expectEqual(@as(usize, 2), env_entry.get("required").?.array.items.len);
}

/// What runs before `exeRunHandler` touches `proc`: `def`'s strict parse, then `validate`. A refusal
/// from either comes back as its message.
fn resolveArgs(arena: Allocator, json_text: []const u8) !ValidateOutcome {
    const v = try parseObj(arena, json_text);
    const parsed = switch (try mcp.parseArgsStrict(ExeRunArgs, arena, v)) {
        .ok => |p| p,
        .err => |e| return .{ .refused = e },
    };
    return validate(arena, parsed);
}

fn expectRefused(json_text: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try resolveArgs(arena_state.allocator(), json_text)) {
        .ok => {
            std.debug.print("accepted, expected refusal \"{s}\": {s}\n", .{ expected, json_text });
            return error.TestUnexpectedResult;
        },
        .refused => |msg| try testing.expectEqualStrings(expected, msg),
    }
}

test "exe_run args: exe and timeout_s are required" {
    try expectRefused("{\"timeout_s\": 5}", "exe: missing required field");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\"}", "timeout_s: missing required field");
}

test "exe_run args: exe and cwd must be absolute" {
    try expectRefused("{\"exe\": \"x.exe\", \"timeout_s\": 5}", "exe: must be " ++ abs_path_noun);
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"cwd\": \"rel\", \"timeout_s\": 5}", "cwd: must be " ++ abs_path_noun);
}

test "exe_run args: an args entry is a string or {path: ...} only -- never a bare-looking-like-a-path string inferred" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try resolveArgs(arena, "{\"exe\": \"/mnt/c/x.exe\", \"args\": [\"/looks/like/a/path\", {\"path\": \"/tmp\"}], \"timeout_s\": 5}");
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 2), res.ok.args.len);
    try testing.expect(res.ok.args[0] == .text);
    try testing.expectEqualStrings("/looks/like/a/path", res.ok.args[0].text);
    try testing.expect(res.ok.args[1] == .path);
    try testing.expectEqualStrings("/tmp", res.ok.args[1].path);

    // A number, an object with the wrong key, a second key, or a relative path are all refused,
    // never coerced -- each naming the element.
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"args\": [42], \"timeout_s\": 5}", "args[0]: expected a string, or an object with exactly one key, one of \"path\", got 42");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"args\": [{\"file\": \"/tmp\"}], \"timeout_s\": 5}", "args[0].file: unknown variant tag; expected one of \"path\"");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"args\": [\"a\", {\"path\": \"/tmp\", \"x\": 1}], \"timeout_s\": 5}", "args[1]: expected exactly one variant key, one of \"path\", got 2 keys");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"args\": [{\"path\": \"relative\"}], \"timeout_s\": 5}", "args[0].path: must be " ++ abs_path_noun);
}

test "exe_run args: a caller WSLENV key is refused, in any case" {
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"WSLENV\", \"value\": \"FOO\"}], \"timeout_s\": 5}", "env[0].key: WSLENV is reserved; the server composes it itself from every env key");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"A\", \"value\": \"b\"}, {\"key\": \"wslenv\", \"value\": \"FOO\"}], \"timeout_s\": 5}", "env[1].key: WSLENV is reserved; the server composes it itself from every env key");
}

test "exe_run args: an env entry's value is a string or {path: ...}, required, and an invalid key is refused" {
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"FOO\"}], \"timeout_s\": 5}", "env[0].value: missing required field");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"A=B\", \"value\": \"v\"}], \"timeout_s\": 5}", "env[0].key: must be non-empty and free of '=', ':', '/', and NUL");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"P\", \"value\": {\"path\": \"rel\"}}], \"timeout_s\": 5}", "env[0].value.path: must be " ++ abs_path_noun);
    // The pre-union shape, {key, path}, is refused by name rather than read as a missing value.
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"BAZ\", \"path\": \"/tmp\"}], \"timeout_s\": 5}", "env[0].path: unknown field");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try resolveArgs(arena_state.allocator(), "{\"exe\": \"/mnt/c/x.exe\", \"env\": [{\"key\": \"FOO\", \"value\": \"/looks/like/a/path\"}, {\"key\": \"BAZ\", \"value\": {\"path\": \"/tmp\"}}], \"timeout_s\": 5}");
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 2), res.ok.env.len);
    try testing.expect(!res.ok.env[0].is_path);
    try testing.expectEqualStrings("/looks/like/a/path", res.ok.env[0].value);
    try testing.expect(res.ok.env[1].is_path);
    try testing.expectEqualStrings("/tmp", res.ok.env[1].value);
}

test "exe_run args: timeout_s bounds and stdout_max_bytes validation" {
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": -1}", "timeout_s: must not be negative");
    try expectRefused(std.fmt.comptimePrint("{{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": {d}}}", .{proc.max_timeout_s + 1}), std.fmt.comptimePrint("timeout_s: exceeds the {d} s cap", .{proc.max_timeout_s}));
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": \"5\"}", "timeout_s: expected a number, got \"5\"");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"stdout_max_bytes\": 0}", "stdout_max_bytes: must be positive");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"stdout_max_bytes\": -1}", "stdout_max_bytes: out of range for usize: got -1");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"stdout_max_bytes\": 1.5}", "stdout_max_bytes: expected an integer, got 1.5");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try resolveArgs(arena, std.fmt.comptimePrint("{{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": {d}, \"stdout_max_bytes\": 4096}}", .{proc.max_timeout_s}));
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 4096), res.ok.stdout_max_bytes);
    const defaulted = try resolveArgs(arena, "{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 0}");
    try testing.expect(defaulted == .ok);
    try testing.expectEqual(default_stdout_max_bytes, defaulted.ok.stdout_max_bytes);
}

fn realWindowsExe(io: Io) ?[]const u8 {
    const p = ts.system32("whoami.exe");
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

/// A fixture `$HOME` whose `~/.config/workbench/config.json` allowlists exactly `entries` (absolute
/// paths) for `exe_run` -- the same host-config shape `scratch.zig`'s own `setupTestEnv` uses for
/// scratch roots (`config.zig`, "Config"). Every test that drives the handler needs SOME absolute
/// `Ctx.home` even when it does not care about the allowlist result: with none (`null`) the handler
/// refuses before reaching anything the test is about. Caller passes the returned `home` in its `Ctx`,
/// frees `home`, and `cleanup()`s the returned tmp dir.
fn allowlistHome(gpa: Allocator, io: Io, entries: []const []const u8) !struct { tmp: std.testing.TmpDir, home: []const u8 } {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home = try gpa.dupe(u8, buf[0..n]);
    errdefer gpa.free(home);
    try tmp.dir.createDirPath(io, ".config/workbench");

    const cfg = try std.json.Stringify.valueAlloc(gpa, .{ .exe = entries }, .{});
    defer gpa.free(cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = cfg });

    return .{ .tmp = tmp, .home = home };
}

test "exe_run end-to-end: runs a real Windows PE through the handler and returns valid JSON" {
    const gpa = testing.allocator;
    const io = testing.io;
    const exe = realWindowsExe(io) orelse return error.SkipZigTest;

    var fx = try allowlistHome(gpa, io, &.{exe});
    defer fx.tmp.cleanup();
    defer gpa.free(fx.home);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const json_text = try arena.print("{{\"exe\": {f}, \"timeout_s\": 15}}", .{std.json.fmt(exe, .{})});
    const args_json = try parseObj(arena, json_text);

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try tool_table[0].call(.{ .home = fx.home }, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(!is_error);

    const parsed = try std.json.parseFromSlice(ExeRunResult, arena, out.items, .{ .ignore_unknown_fields = true });
    try testing.expect(parsed.value.exit_code.? == 0);
    try testing.expect(parsed.value.stdout.len > 0);
    try testing.expect(!parsed.value.timed_out);
    try testing.expect(!parsed.value.truncated);
}

test "01M2JST7B: exe_run's code-page stdout is a lossy JSON string; UTF-8 output is not lossy; a limit's cut character is dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env_names = [_][]const u8{"FOO"};
    const Run = struct {
        fn make(stdout: []const u8, stderr: []const u8, truncated: bool, env: [][]const u8) proc.WindowsRunResult {
            return .{ .term = .{ .exited = 0 }, .stdout = @constCast(stdout), .stderr = @constCast(stderr), .timed_out = false, .truncated = truncated, .env_passed = env, .image_name = @constCast("x.exe"), .group_leader = platform.GroupLeader.fromPid(1234).? };
        }
    };

    // CP850 "Répertoire de C:\" as a French `dir` prints it: 0x82 is not UTF-8.
    const lossy_text = try resultText(arena, Run.make("R\x82pertoire de C:\\\r\n", "", false, &env_names), 1 << 20, 5, &.{});
    const lossy = try std.json.parseFromSliceLeaky(Value, arena, lossy_text, .{});
    try testing.expect(lossy.object.get("stdout").? == .string);
    try testing.expectEqualStrings("R\u{FFFD}pertoire de C:\\\r\n", lossy.object.get("stdout").?.string);
    try testing.expect(lossy.object.get("lossy").?.bool);

    const clean_text = try resultText(arena, Run.make("caf\xc3\xa9\r\n", "warn \xe2\x82\xac", false, &env_names), 1 << 20, 5, &.{});
    const clean = try std.json.parseFromSliceLeaky(Value, arena, clean_text, .{});
    try testing.expectEqualStrings("caf\xc3\xa9\r\n", clean.object.get("stdout").?.string);
    try testing.expect(!clean.object.get("lossy").?.bool);

    // A 4-byte limit that cut the euro sign after its second byte: the half character is dropped.
    const cut_text = try resultText(arena, Run.make("ab\xe2\x82", "", true, &env_names), 4, 5, &.{});
    const cut = try std.json.parseFromSliceLeaky(Value, arena, cut_text, .{});
    try testing.expectEqualStrings("ab", cut.object.get("stdout").?.string);
    try testing.expect(!cut.object.get("lossy").?.bool);
}

test "exe_run: refuses a caller-supplied non-PE exe with a plain error string, never a crash" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try allowlistHome(gpa, io, &.{});
    defer fx.tmp.cleanup();
    defer gpa.free(fx.home);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notreally.exe", .data = "not a PE" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const not_pe = try Io.Dir.path.join(gpa, &.{ dir_path, "notreally.exe" });
    defer gpa.free(not_pe);

    const json_text = try arena.print("{{\"exe\": {f}, \"timeout_s\": 5}}", .{std.json.fmt(not_pe, .{})});
    const args_json = try parseObj(arena, json_text);

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try tool_table[0].call(.{ .home = fx.home }, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(is_error);
    try testing.expect(out.items.len > 0);
}

test "exe_run: refuses an exe that is not on the allowlist, whatever it is named -- RULED 01M2VMXA1N inverted the old shell-interpreter deny-list to this" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try allowlistHome(gpa, io, &.{});
    defer fx.tmp.cleanup();
    defer gpa.free(fx.home);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cmd.exe", .data = "MZ fake header" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const fake_cmd = try Io.Dir.path.join(gpa, &.{ dir_path, "cmd.exe" });
    defer gpa.free(fake_cmd);

    const json_text = try arena.print("{{\"exe\": {f}, \"timeout_s\": 5}}", .{std.json.fmt(fake_cmd, .{})});
    const args_json = try parseObj(arena, json_text);

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try tool_table[0].call(.{ .home = fx.home }, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(is_error);
    try testing.expect(std.mem.find(u8, out.items, "not on the configured allowlist") != null);
}

test "exe_run: a typo'd key in the host or the project config is refused naming the file and the key, never a bare could-not-read" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { in_host: bool, body: []const u8, key: []const u8 };
    const cases = [_]Case{
        .{ .in_host = true, .body = "{\"exes\": [\"/x.exe\"]}", .key = "exes" },
        .{ .in_host = false, .body = "{\"exes\": [\"x.exe\"]}", .key = "exes" },
    };
    for (cases) |c| {
        var fx = try allowlistHome(gpa, io, &.{});
        defer fx.tmp.cleanup();
        defer gpa.free(fx.home);
        try fx.tmp.dir.createDir(io, ".git", .default_dir);
        try fx.tmp.dir.writeFile(io, .{ .sub_path = if (c.in_host) ".config/workbench/config.json" else ".workbench.json", .data = c.body });

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const exe = try Io.Dir.path.join(arena, &.{ fx.home, "x.exe" });
        const json_text = try arena.print("{{\"exe\": {f}, \"timeout_s\": 5}}", .{std.json.fmt(exe, .{})});
        const args_json = try parseObj(arena, json_text);

        var cancel: mcp.Cancel = .{};
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const is_error = try tool_table[0].call(.{ .home = fx.home }, gpa, io, arena, args_json, &out, &cancel);
        try testing.expect(is_error);
        try testing.expect(std.mem.find(u8, out.items, if (c.in_host) "config.json" else ".workbench.json") != null);
        try testing.expect(std.mem.find(u8, out.items, "(key 'exes')") != null);
    }
}

test "exe_run: an allocation failure while reading the config is reported as oom, never as a config problem" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try allowlistHome(gpa, io, &.{});
    defer fx.tmp.cleanup();
    defer gpa.free(fx.home);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = try Io.Dir.path.join(arena, &.{ fx.home, "x.exe" });
    const args: ExeRunArgs = .{ .exe = exe, .timeout_s = 5 };

    var cancel: mcp.Cancel = .{};
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const out = exeRunHandler(.{ .home = fx.home }, failing.allocator(), io, arena, args, &cancel);
    try testing.expect(out.is_error);
    try testing.expectEqualStrings("oom", out.text);
}

test "exe_run: bounded with timed_out, and the underlying Windows process is confirmed gone (measured, not assumed)" {
    const gpa = testing.allocator;
    const io = testing.io;
    Io.Dir.accessAbsolute(io, ts.system32("PING.EXE"), .{}) catch return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A uniquely-named copy: `still_running_windows_pids` matches by image name, so the system name
    // would also match any other PING.EXE on the host (a sibling lane running this same test).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = (try proc.readWholeFile(gpa, io, ts.system32("PING.EXE"), 16 << 20)) orelse return error.SkipZigTest;
    defer gpa.free(bytes);
    const name = try arena.print("wbping{d}x{d}.exe", .{ proc.selfPid(), @as(u64, @intCast(Io.Timestamp.now(io, .awake).nanoseconds)) % 1_000_000 });
    {
        var f = try tmp.dir.createFile(io, name, .{ .permissions = .executable_file });
        defer f.close(io);
        try f.writeStreamingAll(io, bytes);
    }
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const exe = try Io.Dir.path.join(arena, &.{ dir_path, name });

    // The generated copy's path is known only now, at runtime -- a SEPARATE fixture home allowlists
    // exactly it (the ping-copy's own tmpDir is unrelated to this one and holds no config of its own).
    var fx = try allowlistHome(gpa, io, &.{exe});
    defer fx.tmp.cleanup();
    defer gpa.free(fx.home);

    const json_text = try arena.print("{{\"exe\": {f}, \"args\": [\"-n\", \"30\", \"127.0.0.1\"], \"timeout_s\": 2}}", .{std.json.fmt(exe, .{})});
    const args_json = try parseObj(arena, json_text);

    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const is_error = try tool_table[0].call(.{ .home = fx.home }, gpa, io, arena, args_json, &out, &cancel);
    try testing.expect(!is_error);

    const parsed = try std.json.parseFromSlice(ExeRunResult, arena, out.items, .{ .ignore_unknown_fields = true });
    try testing.expect(parsed.value.timed_out);
    try testing.expect(parsed.value.exit_code == null);
    // The measured mechanism (this file's module doc comment): killing the interop child ends the
    // real Windows process, so no process of this unique name is still running.
    try testing.expectEqual(@as(usize, 0), parsed.value.still_running_windows_pids.len);
}

test "exe_run natively: an unrelated process of the same image is never listed as still running, and the call returns promptly" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // a WSL host can only match by image name
    const gpa = testing.allocator;
    const io = testing.io;
    const ping = ts.system32("PING.EXE");
    Io.Dir.accessAbsolute(io, ping, .{}) catch return error.SkipZigTest;
    const real = try Io.Dir.cwd().realPathFileAlloc(io, ping, gpa);
    defer gpa.free(real);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try allowlistHome(gpa, io, &.{real});
    defer fx.tmp.cleanup();
    defer gpa.free(fx.home);

    // The stranger: the very same image, alive for the whole call, in no job of ours.
    var stranger = try std.process.spawn(io, .{ .argv = &.{ ping, "-n", "30", "127.0.0.1" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer stranger.kill(io);

    const json_text = try arena.print("{{\"exe\": {f}, \"args\": [\"-n\", \"30\", \"127.0.0.1\"], \"timeout_s\": 1}}", .{std.json.fmt(ping, .{})});
    const args_json = try parseObj(arena, json_text);
    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const start = Io.Timestamp.now(io, .awake);
    const is_error = try tool_table[0].call(.{ .home = fx.home }, gpa, io, arena, args_json, &out, &cancel);
    const wall_ms = elapsedMs(start, io);
    try testing.expect(!is_error);
    const parsed = try std.json.parseFromSlice(ExeRunResult, arena, out.items, .{ .ignore_unknown_fields = true });
    try testing.expect(parsed.value.timed_out);
    try testing.expectEqual(@as(usize, 0), parsed.value.still_running_windows_pids.len);
    // The 1 s bound plus the process teardown; the old image-name settle loop added ~2 s here.
    try testing.expect(wall_ms < 2500);
}

test "groupOrImageQuery natively answers from the run's job: exactly its own process, with a same-image stranger alive, and confirmed-empty once it is killed" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // a WSL host has no job to list
    const gpa = testing.allocator;
    const io = testing.io;
    const ping = ts.system32("PING.EXE");
    Io.Dir.accessAbsolute(io, ping, .{}) catch return error.SkipZigTest;
    const argv = [_][]const u8{ ping, "-n", "30", "127.0.0.1" };
    var stranger = try std.process.spawn(io, .{ .argv = &argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer stranger.kill(io);
    var spawned = try platform.spawnGroupLeader(io, .{ .argv = &argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer spawned.child.kill(io);
    var group: GroupQuery = .{ .leader = spawned.leader };

    // By image name this would list both pings; the job lists only ours.
    const live = groupOrImageQuery(&group, gpa, io, "PING.EXE", 5000).?;
    defer gpa.free(live);
    try testing.expectEqualSlices(i64, &.{group.leader.pid()}, live);

    platform.killGroup(group.leader);
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const now = groupOrImageQuery(&group, gpa, io, "PING.EXE", 5000).?;
        defer gpa.free(now);
        if (now.len == 0) return;
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.TestUnexpectedResult;
}

test "exe_run args: an unknown top-level, env-entry or path-object key is refused, naming its path; every known key still parses (A27)" {
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"stdout_max_byte\": 100}", "stdout_max_byte: unknown field");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"env\": [{\"key\": \"A\", \"value\": \"b\", \"is_path\": true}]}", "env[0].is_path: unknown field");
    try expectRefused("{\"exe\": \"/mnt/c/x.exe\", \"timeout_s\": 5, \"env\": [{\"key\": \"A\", \"value\": {\"pathh\": \"/tmp\"}}]}", "env[0].value.pathh: unknown variant tag; expected one of \"path\"");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const every_key = try resolveArgs(arena_state.allocator(), "{\"exe\": \"/mnt/c/x.exe\", \"args\": [\"a\", {\"path\": \"/tmp\"}], \"cwd\": \"/tmp\", \"env\": [{\"key\": \"A\", \"value\": \"b\"}, {\"key\": \"P\", \"value\": {\"path\": \"/tmp\"}}], \"timeout_s\": 5, \"stdout_max_bytes\": 10}");
    try testing.expect(every_key == .ok);
}

test "parseTasklistPids: every same-named process is reported, not just the first" {
    const gpa = testing.allocator;
    const pids = try parseTasklistPids(gpa, "\"PING.EXE\",\"29072\",\"Console\",\"1\",\"5,460 K\"\r\n\"PING.EXE\",\"31337\",\"Console\",\"1\",\"5,500 K\"\r\nINFO: garbage\r\n");
    defer gpa.free(pids);
    try testing.expectEqualSlices(i64, &.{ 29072, 31337 }, pids);

    const none = try parseTasklistPids(gpa, "INFO: No tasks are running which match the specified criteria.\r\n");
    defer gpa.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

const StubQuery = struct {
    calls: usize = 0,
    delay_ms: i64,
    /// Report a match on every call through this one (1-based); none after it.
    found_until: usize,

    fn query(ctx: ?*anyopaque, gpa: Allocator, io: Io, _: []const u8, timeout_ms: i64) ?[]i64 {
        const self: *StubQuery = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        Io.sleep(io, .fromMilliseconds(@min(self.delay_ms, timeout_ms)), .awake) catch {};
        if (self.calls > self.found_until) return gpa.alloc(i64, 0) catch null;
        return gpa.dupe(i64, &.{ 7, 8 }) catch null;
    }
};

test "stillRunningWindowsPidsSettled: every check and pause fits inside the budget, however slow tasklist is (A28)" {
    const gpa = testing.allocator;
    const io = testing.io;

    // Always found, 300 ms per check: unbounded, five checks plus four pauses take ~2.3 s.
    var slow: StubQuery = .{ .delay_ms = 300, .found_until = 99 };
    const start = Io.Timestamp.now(io, .awake);
    const pids = stillRunningWindowsPidsSettled(gpa, io, "x.exe", StubQuery.query, &slow, 700);
    defer gpa.free(pids);
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try testing.expect(elapsed < 1100);
    try testing.expectEqualSlices(i64, &.{ 7, 8 }, pids);

    // Paired positive: a process that goes away settles to empty at the first check that misses it.
    var goes: StubQuery = .{ .delay_ms = 1, .found_until = 1 };
    const gone = stillRunningWindowsPidsSettled(gpa, io, "x.exe", StubQuery.query, &goes, 5000);
    defer gpa.free(gone);
    try testing.expectEqual(@as(usize, 0), gone.len);
    try testing.expectEqual(@as(usize, 2), goes.calls);
}
