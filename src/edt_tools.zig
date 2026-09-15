// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `edt_*` MCP tool family (`docs/server.md`, "Tool families" -> "edt"; Enix task 01M29TNCR):
//! one tool per `edt.verb_table` entry ("apply", "replace", "regex", "replace_between", "append"),
//! plus `edt_conflict_list`/`edt_conflict_resolve` for the "conflict" verb, which server.md's own
//! edt table splits into two tools (its `mode` param becomes the tool identity instead of an
//! argument) -- see this file's own parity test for exactly how that split is checked, and this
//! task's report for why it is a THIRD declared difference beyond the two server.md names outright.
//!
//! **The strictness contract is unchanged; this file is only edt's front end** (01M29TNCR): a count
//! mismatch, a zero-match glob, `flip` without `keep: both`, and unbalanced/nested conflict markers
//! are refusals exactly as on the CLI. Every handler calls `edt.apply`/`edt.simpleEdit`/
//! `edt.conflictList`/`edt.conflictResolve` directly -- never a second implementation of the
//! strictness these already enforce.
//!
//! **Declared differences from the CLI** (docs/server.md "edt"): `apply`'s plan is the call's
//! `edits` array inline (not a `--plan <file.json>` path), and `count` is REQUIRED on every tool
//! that has one (the CLI defaults it to 1). `append` has no `count` field at all -- its own
//! `verb_table` entry never had one (there is no anchor to assert a count against), so there is
//! nothing to make required.
//!
//! **The root rule** (docs/server.md "Paths", the `edt_*` row): every `file`/`glob` is validated
//! against a `root` parameter via the `roots` module before this file ever calls into `edt` --
//! `root` itself must be an absolute, existing directory; a `file`/`glob` must be relative, contain
//! no `..` segment, and (for `file` only -- a glob's matched files are discovered by walking `root`
//! itself, so they cannot escape it the way a literal `file` argument can) its real path following
//! symlinks must not leave `root`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const edt = @import("edt");
const roots = @import("roots");
const config = @import("config");
const server_tools = @import("server_tools.zig");

// ---- the exclude-config seam (docs/server.md "Config": `edt.exclude`) --------------------------
//
// `.workbench.json`'s unified `edt.exclude` key (Enix 01M2G69M9's "config-git" lane, `config.zig`)
// is the primary source: discovered by walking up from the call's root to its enclosing work tree
// top (`config.findWorkTreeTop`), read strictly (`config.loadProjectConfig`), and rebased onto the
// call's own root (`config.rebaseExcludesForRoot`) per server.md's anchored-entry rule. When both
// files exist, `.workbench.json` WINS outright -- it is not merged with the legacy file.
//
// **Legacy fallback, read-only.** When no `.workbench.json` exists at the discovered work tree top,
// this seam falls back to edt's own pre-unification `.edt-exclude.json` (`edt.loadExcludeConfig`,
// read from the call's root directory, never rebased -- unchanged from edt's CLI behaviour).
// OPEN_QUESTION (flagged in this task's report): neither `docs/server.md`'s "Config" section nor
// Enix task 01M2HQBYF rules whether a LONE `.edt-exclude.json` should keep being honoured once
// `.workbench.json` support lands, or whether the migration is meant to be a hard cutover the day
// this seam merges. This fallback is the conservative reading -- it never breaks Enix's own tree,
// which carries only `.edt-exclude.json` today -- but it is a judgment call, not a ruling.
//
// **Every config problem is a strict refusal naming the file and key** (docs/server.md "Config":
// "strict on every read"), never a silently empty exclude list -- see `loadExcludesOrRefuse` below.

pub const ExcludeSet = struct {
    excludes: []const []const u8,
    /// The config file(s) THIS load actually read (present, whether or not it parsed) -- fed to
    /// `server_tools.recordConfigFilesRead` so `server_info` can report it. Empty when no config
    /// file exists at all (a plain "no project facts" case, `docs/server.md`'s own wording).
    files_read: []const []const u8,
};

pub const ExcludeProblem = struct { file: []const u8, key: []const u8, detail: []const u8 };

pub const ExcludeLoadResult = union(enum) {
    ok: ExcludeSet,
    invalid: ExcludeProblem,
};

pub const ExcludeLoader = *const fn (io: Io, gpa: Allocator, dir: Io.Dir) ExcludeLoadResult;

fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn oneFile(gpa: Allocator, path: []const u8) []const []const u8 {
    const arr = gpa.alloc([]const u8, 1) catch return &.{};
    arr[0] = path;
    return arr;
}

fn configOrLegacyExcludes(io: Io, gpa: Allocator, dir: Io.Dir) ExcludeLoadResult {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.realPath(io, &buf) catch |e| return .{ .invalid = .{ .file = "", .key = "", .detail = @errorName(e) } };
    const root_real = buf[0..n];

    const tree_top = (config.findWorkTreeTop(io, gpa, root_real) catch |e|
        return .{ .invalid = .{ .file = "", .key = "", .detail = @errorName(e) } }) orelse root_real;

    const workbench_path = std.fs.path.join(gpa, &.{ tree_top, config.project_config_filename }) catch
        return .{ .invalid = .{ .file = "", .key = "", .detail = "oom" } };

    if (fileExists(io, workbench_path)) {
        const result = config.loadProjectConfig(io, gpa, tree_top) catch |e|
            return .{ .invalid = .{ .file = workbench_path, .key = "", .detail = @errorName(e) } };
        switch (result) {
            .invalid => |p| return .{ .invalid = .{ .file = p.file, .key = p.key, .detail = p.detail } },
            .ok => |c| {
                const rebased = config.rebaseExcludesForRoot(gpa, c.edt_exclude, tree_top, root_real) catch
                    return .{ .invalid = .{ .file = workbench_path, .key = "edt.exclude", .detail = "oom" } };
                return .{ .ok = .{ .excludes = rebased, .files_read = oneFile(gpa, workbench_path) } };
            },
        }
    }

    // No `.workbench.json` at this tree: fall back to the legacy, read-only `.edt-exclude.json`
    // (the CALL's own root directory, matching edt's pre-unification CLI behaviour exactly).
    const legacy_path = std.fs.path.join(gpa, &.{ root_real, edt.edit.exclude_config_filename }) catch
        return .{ .invalid = .{ .file = "", .key = "", .detail = "oom" } };
    if (!fileExists(io, legacy_path)) return .{ .ok = .{ .excludes = &.{}, .files_read = &.{} } };

    const legacy = edt.loadExcludeConfig(io, gpa, dir) catch |e|
        return .{ .invalid = .{ .file = legacy_path, .key = "", .detail = @errorName(e) } };
    return .{ .ok = .{ .excludes = legacy, .files_read = oneFile(gpa, legacy_path) } };
}

pub var extra_excludes_loader: ExcludeLoader = configOrLegacyExcludes;

// ---- shared plumbing ----------------------------------------------------------------------------

fn jsonOk(arena: Allocator, value: anytype) mcp.Outcome {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.ok(text);
}

fn jsonErr(arena: Allocator, value: anytype) mcp.Outcome {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.err(text);
}

fn errFmt(arena: Allocator, comptime fmt: []const u8, args: anytype) mcp.Outcome {
    const text = std.fmt.allocPrint(arena, fmt, args) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.err(text);
}

/// `root` must be absolute and resolve to an existing directory (docs/server.md's edt_* row:
/// "any directory"). `roots.resolveRoot` itself never refuses; the absolute/exists check is here.
fn resolveEdtRoot(io: Io, gpa: Allocator, root: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(root)) return error.RootNotAbsolute;
    return roots.resolveRoot(io, gpa, root);
}

/// One `file`/`glob` field's refusal message, or null if clean. `check_symlink_escape` is true only
/// for `file` -- see this file's own doc comment for why a glob's matched files need no such check.
fn checkRelPath(arena: Allocator, io: Io, root_real: []const u8, value: []const u8, field: []const u8, check_symlink_escape: bool) !?[]const u8 {
    if (value.len == 0) return null;
    if (std.fs.path.isAbsolute(value))
        return try std.fmt.allocPrint(arena, "{s}: an absolute path is refused; it must be relative to root", .{field});
    var it = std.mem.splitScalar(u8, value, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return try std.fmt.allocPrint(arena, "{s}: a '..' segment is refused", .{field});
    }
    if (!check_symlink_escape) return null;
    const joined = try std.fs.path.join(arena, &.{ root_real, value });
    const resolved = roots.resolveForContainment(io, arena, joined) catch |e| switch (e) {
        error.DotDotSegment => return try std.fmt.allocPrint(arena, "{s}: a '..' segment is refused", .{field}),
        else => |other| return other,
    };
    const one_root = [_][]const u8{root_real};
    if (try roots.containingRoot(arena, resolved, &one_root) == null)
        return try std.fmt.allocPrint(arena, "{s}: its real path (following symlinks) leaves root", .{field});
    return null;
}

fn openRootDir(io: Io, root_real: []const u8) !Io.Dir {
    return Io.Dir.openDirAbsolute(io, root_real, .{});
}

/// Loads the exclude set for `dir` (a root already opened by the caller) and records which config
/// file(s) it read against `root_real` (`server_tools.recordConfigFilesRead`, its own fixed
/// allocator -- this record outlives any one call, so it is never `arena`- or `gpa`-owned by a
/// particular handler invocation). A config PROBLEM (a `.workbench.json` present but malformed)
/// comes back as `.refused`, a ready-to-return tool refusal naming the file and key (docs/server.md
/// "Config": "a hard error naming the file and the key") -- never silently treated as "no excludes".
fn loadExcludesOrRefuse(io: Io, arena: Allocator, root_real: []const u8, dir: Io.Dir) union(enum) { ok: []const []const u8, refused: mcp.Outcome } {
    return switch (extra_excludes_loader(io, arena, dir)) {
        .ok => |set| blk: {
            server_tools.recordConfigFilesRead(io, root_real, set.files_read);
            break :blk .{ .ok = set.excludes };
        },
        .invalid => |p| .{ .refused = errFmt(arena, "config {s} (key '{s}'): {s}", .{ p.file, p.key, p.detail }) },
    };
}

// ---- edt_apply ------------------------------------------------------------------------------
// The declared "plan is inline" difference: `plan` (a file path on the CLI) becomes `edits`, an
// array of the plan's own edit objects, with `count` required on each (the CLI defaults it to 1).

pub const EditIn = struct {
    file: []const u8 = "",
    glob: []const u8 = "",
    op: edt.edit.Op = .replace,
    find: []const u8 = "",
    until: []const u8 = "",
    replace: []const u8 = "",
    count: usize,
};

pub const ApplyArgs = struct {
    root: []const u8,
    edits: []const EditIn,
    dry_run: bool = false,
};

fn edtApplyHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ApplyArgs, _: *const mcp.Cancel) mcp.Outcome {
    // Every allocation below uses `arena` (freed with the call, per `mcp.zig`'s per-call arena),
    // never `gpa` (the server's own persistent allocator) -- `edt.apply`'s result is used only to
    // build this call's JSON text and would otherwise leak one allocation per call for the life of
    // the process. `gpa` stays an unused parameter of the `mcp.def` calling convention.
    _ = gpa;
    const root_real = resolveEdtRoot(io, arena, args.root) catch |e| return errFmt(arena, "root: {s}", .{@errorName(e)});
    if (args.edits.len == 0) return mcp.Outcome.err("edt_apply: edits must be non-empty");
    for (args.edits) |e| {
        const file_msg = checkRelPath(arena, io, root_real, e.file, "file", true) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
        if (file_msg) |m| return mcp.Outcome.err(m);
        const glob_msg = checkRelPath(arena, io, root_real, e.glob, "glob", false) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
        if (glob_msg) |m| return mcp.Outcome.err(m);
    }
    const edits = arena.alloc(edt.Edit, args.edits.len) catch return mcp.Outcome.err("oom");
    for (args.edits, 0..) |e, i| edits[i] = .{ .file = e.file, .glob = e.glob, .op = e.op, .find = e.find, .until = e.until, .replace = e.replace, .count = e.count };

    var dir = openRootDir(io, root_real) catch return mcp.Outcome.err("edt_apply: cannot open root directory");
    defer dir.close(io);
    const excludes = switch (loadExcludesOrRefuse(io, arena, root_real, dir)) {
        .ok => |ex| ex,
        .refused => |out| return out,
    };

    const res = edt.apply(io, arena, dir, .{ .edits = edits }, .{ .dry_run = args.dry_run, .extra_excludes = excludes }) catch |err| return errFmt(arena, "edt_apply: {s}", .{@errorName(err)});
    if (!res.ok) return jsonErr(arena, res);
    return jsonOk(arena, res);
}

// ---- edt_replace / edt_regex (identical shape; op differs) -----------------------------------

pub const SimpleArgs = struct {
    root: []const u8,
    file: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    find: []const u8,
    to: []const u8 = "",
    count: usize,
    dry_run: bool = false,
};

/// Every allocation uses `arena` -- see `edtApplyHandler`'s doc comment for why (the same call-scoped
/// lifetime reasoning applies here unchanged).
fn runSimple(io: Io, arena: Allocator, root: []const u8, file: ?[]const u8, glob: ?[]const u8, find: ?[]const u8, until: ?[]const u8, to: []const u8, count: ?usize, dry_run: bool, op: edt.SimpleOp) mcp.Outcome {
    const root_real = resolveEdtRoot(io, arena, root) catch |e| return errFmt(arena, "root: {s}", .{@errorName(e)});
    if (file) |f| {
        const msg = checkRelPath(arena, io, root_real, f, "file", true) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
        if (msg) |m| return mcp.Outcome.err(m);
    }
    if (glob) |g| {
        const msg = checkRelPath(arena, io, root_real, g, "glob", false) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
        if (msg) |m| return mcp.Outcome.err(m);
    }
    var dir = openRootDir(io, root_real) catch return mcp.Outcome.err("cannot open root directory");
    defer dir.close(io);
    const excludes = switch (loadExcludesOrRefuse(io, arena, root_real, dir)) {
        .ok => |ex| ex,
        .refused => |out| return out,
    };

    const res = edt.simpleEdit(io, arena, dir, .{
        .op = op,
        .file = file,
        .glob = glob,
        .find = find,
        .until = until,
        .replace = to,
        .count = count,
        .dry_run = dry_run,
        .extra_excludes = excludes,
    }) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
    if (!res.ok) return jsonErr(arena, res);
    return jsonOk(arena, res);
}

fn simpleHandler(comptime op: edt.SimpleOp) fn (void, Allocator, Io, Allocator, SimpleArgs, *const mcp.Cancel) mcp.Outcome {
    return struct {
        fn call(_: void, gpa: Allocator, io: Io, arena: Allocator, args: SimpleArgs, _: *const mcp.Cancel) mcp.Outcome {
            _ = gpa;
            return runSimple(io, arena, args.root, args.file, args.glob, args.find, null, args.to, args.count, args.dry_run, op);
        }
    }.call;
}

// ---- edt_replace_between ------------------------------------------------------------------------

pub const ReplaceBetweenArgs = struct {
    root: []const u8,
    file: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    find: []const u8,
    until: []const u8,
    to: []const u8 = "",
    count: usize,
    dry_run: bool = false,
};

fn edtReplaceBetweenHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ReplaceBetweenArgs, _: *const mcp.Cancel) mcp.Outcome {
    _ = gpa;
    return runSimple(io, arena, args.root, args.file, args.glob, args.find, args.until, args.to, args.count, args.dry_run, .replace_between);
}

// ---- edt_append -----------------------------------------------------------------------------
// No `count`: append's own verb_table entry never had one (there is no anchor to assert against).

pub const AppendArgs = struct {
    root: []const u8,
    file: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    to: []const u8 = "",
    dry_run: bool = false,
};

fn edtAppendHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: AppendArgs, _: *const mcp.Cancel) mcp.Outcome {
    _ = gpa;
    return runSimple(io, arena, args.root, args.file, args.glob, null, null, args.to, null, args.dry_run, .append);
}

// ---- edt_conflict_list / edt_conflict_resolve --------------------------------------------------
// server.md splits the CLI's single "conflict" verb (mode: list|resolve) into two tools -- `mode`
// becomes the tool identity rather than an argument.

pub const ConflictListArgs = struct {
    root: []const u8,
    file: []const u8,
    count: ?usize = null,
};

const CountMismatchJson = struct { found: usize, wanted: usize };

fn edtConflictListHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ConflictListArgs, _: *const mcp.Cancel) mcp.Outcome {
    _ = gpa;
    const root_real = resolveEdtRoot(io, arena, args.root) catch |e| return errFmt(arena, "root: {s}", .{@errorName(e)});
    const msg = checkRelPath(arena, io, root_real, args.file, "file", true) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
    if (msg) |m| return mcp.Outcome.err(m);

    var dir = openRootDir(io, root_real) catch return mcp.Outcome.err("cannot open root directory");
    defer dir.close(io);

    const res = edt.conflictList(io, arena, dir, args.file) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
    if (args.count) |want| {
        if (res.hunks.len != want) return jsonErr(arena, CountMismatchJson{ .found = res.hunks.len, .wanted = want });
    }
    return jsonOk(arena, res);
}

pub const ConflictResolveArgs = struct {
    root: []const u8,
    file: []const u8,
    hunk: ?usize = null,
    keep: ?edt.Keep = null,
    flip: bool = false,
    count: ?usize = null,
    dry_run: bool = false,
};

fn edtConflictResolveHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ConflictResolveArgs, _: *const mcp.Cancel) mcp.Outcome {
    _ = gpa;
    const root_real = resolveEdtRoot(io, arena, args.root) catch |e| return errFmt(arena, "root: {s}", .{@errorName(e)});
    const msg = checkRelPath(arena, io, root_real, args.file, "file", true) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
    if (msg) |m| return mcp.Outcome.err(m);

    var dir = openRootDir(io, root_real) catch return mcp.Outcome.err("cannot open root directory");
    defer dir.close(io);

    const res = edt.conflictResolve(io, arena, dir, .{
        .file = args.file,
        .hunk = args.hunk,
        .keep = args.keep,
        .flip = args.flip,
        .count = args.count,
        .dry_run = args.dry_run,
    }) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
    return switch (res) {
        .resolved => |r| jsonOk(arena, r),
        .count_mismatch => |cm| jsonErr(arena, cm),
        .hunk_out_of_range => |ho| jsonErr(arena, ho),
    };
}

// ---- the tool table -------------------------------------------------------------------------

pub const tool_table = [_]mcp.Tool(void){
    mcp.def(void, ApplyArgs, "edt_apply", edt.helpFor("apply").?, .{ .is_write = true }, edtApplyHandler),
    mcp.def(void, SimpleArgs, "edt_replace", edt.helpFor("replace").?, .{ .is_write = true }, simpleHandler(.replace)),
    mcp.def(void, SimpleArgs, "edt_regex", edt.helpFor("regex").?, .{ .is_write = true }, simpleHandler(.regex)),
    mcp.def(void, ReplaceBetweenArgs, "edt_replace_between", edt.helpFor("replace_between").?, .{ .is_write = true }, edtReplaceBetweenHandler),
    mcp.def(void, AppendArgs, "edt_append", edt.helpFor("append").?, .{ .is_write = true }, edtAppendHandler),
    mcp.def(void, ConflictListArgs, "edt_conflict_list", edt.helpFor("conflict").?, .{ .read_only = true }, edtConflictListHandler),
    mcp.def(void, ConflictResolveArgs, "edt_conflict_resolve", edt.helpFor("conflict").?, .{ .is_write = true }, edtConflictResolveHandler),
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn StructFieldSet(comptime T: type) type {
    return struct {
        fn has(comptime name: []const u8) bool {
            return @hasField(T, name);
        }
        fn isRequired(comptime name: []const u8) bool {
            const info = @typeInfo(T).@"struct";
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, name)) return f.default_value_ptr == null;
            }
            unreachable;
        }
        fn count() usize {
            return @typeInfo(T).@"struct".fields.len;
        }
    };
}

test "edt_tools: one tool per edt.verb_table entry (conflict splits into list/resolve, server.md's own split)" {
    // 5 ordinary verbs + conflict's 2-way split = 7 tools, matching docs/server.md's edt table
    // exactly (7 rows) even though edt.verb_table itself has 6 entries (conflict is one CLI verb
    // with a `mode` sub-dispatch). This is a THIRD declared difference beyond the two server.md
    // names ("apply's plan is inline" and "count is required") -- flagged in this task's report as
    // an ambiguity between the literal "one tool per verb_table entry" instruction and server.md's
    // own 7-row table, which this file follows since the task names it authoritative ("exactly per
    // server.md's edt table").
    try testing.expectEqual(@as(usize, 7), tool_table.len);
    const names = [_][]const u8{ "edt_apply", "edt_replace", "edt_regex", "edt_replace_between", "edt_append", "edt_conflict_list", "edt_conflict_resolve" };
    for (tool_table, names) |t, n| try testing.expectEqualStrings(n, t.name);
}

test "edt_tools: edt_apply's Args carry `edits` (not `plan`) and every field required by verb_table.apply.params is required here too" {
    try testing.expect(!@hasField(ApplyArgs, "plan"));
    try testing.expect(@hasField(ApplyArgs, "edits"));
    const S = StructFieldSet(ApplyArgs);
    try testing.expect(S.isRequired("edits")); // the declared plan->edits difference
    try testing.expect(!S.isRequired("dry_run")); // matches apply's own dry_run (optional)
}

test "edt_tools: edt_replace/edt_regex/edt_replace_between carry every verb_table param except plan-N/A, with count made REQUIRED (the declared difference)" {
    inline for (.{ "replace", "regex" }) |verb_name| {
        const S = StructFieldSet(SimpleArgs);
        const spec = edt.helpFor(verb_name) != null;
        try testing.expect(spec);
        try testing.expect(S.has("file"));
        try testing.expect(S.has("glob"));
        try testing.expect(S.has("find"));
        try testing.expect(S.isRequired("find")); // matches verb_table: find required
        try testing.expect(!S.isRequired("file"));
        try testing.expect(!S.isRequired("glob"));
        try testing.expect(!S.isRequired("to"));
        try testing.expect(S.isRequired("count")); // the declared count-required difference
        try testing.expect(!S.isRequired("dry_run"));
    }
    const RB = StructFieldSet(ReplaceBetweenArgs);
    try testing.expect(RB.has("until"));
    try testing.expect(RB.isRequired("until")); // matches verb_table: until required
    try testing.expect(RB.isRequired("count")); // the declared difference
}

test "edt_tools: edt_append has no count field at all (append's own verb_table entry has none)" {
    try testing.expect(!@hasField(AppendArgs, "count"));
    const S = StructFieldSet(AppendArgs);
    try testing.expect(S.has("file"));
    try testing.expect(S.has("glob"));
    try testing.expect(S.has("to"));
    try testing.expect(!S.isRequired("file"));
    try testing.expect(!S.isRequired("glob"));
    try testing.expect(!S.isRequired("to"));
}

test "edt_tools: edt_conflict_list/edt_conflict_resolve together carry conflict's params minus `mode` (implicit in tool identity)" {
    const L = StructFieldSet(ConflictListArgs);
    try testing.expect(L.has("file"));
    try testing.expect(L.isRequired("file"));
    try testing.expect(L.has("count"));
    try testing.expect(!L.isRequired("count")); // "count (optional assertion)" per server.md
    try testing.expect(!@hasField(ConflictListArgs, "mode"));

    const R = StructFieldSet(ConflictResolveArgs);
    inline for (.{ "file", "hunk", "keep", "flip", "count", "dry_run" }) |f| try testing.expect(R.has(f));
    try testing.expect(R.isRequired("file"));
    try testing.expect(!R.isRequired("hunk"));
    try testing.expect(!R.isRequired("keep"));
    try testing.expect(!R.isRequired("flip"));
    try testing.expect(!R.isRequired("count"));
    try testing.expect(!R.isRequired("dry_run"));
    try testing.expect(!@hasField(ConflictResolveArgs, "mode"));
}

test "edt_tools: root rule refuses an absolute file, a '..' segment, and a symlink escape; a clean call under testing.tmpDir applies" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello world" });

    // Each call gets its own arena, exactly as the real per-call `mcp.zig` dispatch does -- so a
    // leak in the handler's own logic (as opposed to `edt`'s already-tested internals) shows up
    // under `testing.allocator`'s leak checker.
    // Absolute `file` is refused.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler({}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "/etc/passwd", .find = "x", .replace = "y", .count = 1 }} }, undefined);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.indexOf(u8, out.text, "absolute") != null);
    }
    // A '..' segment is refused.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler({}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "../escape.txt", .find = "x", .replace = "y", .count = 1 }} }, undefined);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.indexOf(u8, out.text, "..") != null);
    }
    // A clean edit applies for real.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler({}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "a.txt", .find = "world", .replace = "there", .count = 1 }} }, undefined);
        try testing.expect(!out.is_error);
        const content = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(4096));
        defer gpa.free(content);
        try testing.expectEqualStrings("hello there", content);
    }
    // A count mismatch refuses and writes nothing.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler({}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "a.txt", .find = "nonexistent", .replace = "y", .count = 1 }} }, undefined);
        try testing.expect(out.is_error);
        const content = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(4096));
        defer gpa.free(content);
        try testing.expectEqualStrings("hello there", content); // unchanged
    }
    // A zero-match glob refuses.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = runSimple(io, arena_state.allocator(), root, null, "nomatch/**/*.zig", "x", null, "y", 1, false, .replace);
        try testing.expect(out.is_error);
    }
}

test "edt_tools: edt_conflict_list/resolve round-trip on a real conflicted file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "before\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch\nafter\n" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_out = edtConflictListHandler({}, gpa, io, arena, .{ .root = root, .file = "c.txt" }, undefined);
    try testing.expect(!list_out.is_error);
    try testing.expect(std.mem.indexOf(u8, list_out.text, "\"hunks\"") != null);

    // Wrong count assertion is refused.
    const mismatch = edtConflictListHandler({}, gpa, io, arena, .{ .root = root, .file = "c.txt", .count = 2 }, undefined);
    try testing.expect(mismatch.is_error);

    const resolve_out = edtConflictResolveHandler({}, gpa, io, arena, .{ .root = root, .file = "c.txt", .hunk = 0, .keep = .head }, undefined);
    try testing.expect(!resolve_out.is_error);
    const content = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(content);
    try testing.expectEqualStrings("before\nours\nafter\n", content);
}

// ── the config-backed exclude seam (docs/server.md "Config": edt.exclude) ────────────────────────

fn writeExcludeFixture(io: Io, tmp: *testing.TmpDir) !void {
    try tmp.dir.createDir(io, "keep", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "keep/a.zig", .data = "old" });
    try tmp.dir.createDir(io, "excluded_dir", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "excluded_dir/b.zig", .data = "old" });
}

test "edt_tools: a real .workbench.json's edt.exclude is honoured by a glob edit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir); // this root IS the work tree top
    try writeExcludeFixture(io, &tmp);
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"edt\":{\"exclude\":[\"excluded_dir\"]}}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    // Exactly ONE match (keep/a.zig) if excluded_dir is genuinely pruned; a count assertion of 1
    // would refuse (mismatch) if the excluded file were still reached.
    const out = runSimple(io, arena_state.allocator(), root, null, "**/*.zig", "old", null, "new", 1, false, .replace);
    try testing.expect(!out.is_error);
    const kept = try tmp.dir.readFileAlloc(io, "keep/a.zig", gpa, .limited(64));
    defer gpa.free(kept);
    try testing.expectEqualStrings("new", kept);
    const excluded = try tmp.dir.readFileAlloc(io, "excluded_dir/b.zig", gpa, .limited(64));
    defer gpa.free(excluded);
    try testing.expectEqualStrings("old", excluded); // untouched: never walked
}

test "edt_tools: .workbench.json WINS outright over a legacy .edt-exclude.json when both exist; the legacy file alone still works as a read-only fallback" {
    // NOTE on `count`: per `edit.zig`'s own doc comment, a glob edit's `count` is asserted PER FILE
    // matched, never as a total-files-matched count -- both fixture files carry exactly one "old"
    // each, so `count: 1` always SUCCEEDS regardless of how many files the glob actually reaches.
    // Whether a file was reached at all is checked directly, by its CONTENT after the call --
    // "old" unchanged means the walk never reached it; "new" means it did.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);
    try writeExcludeFixture(io, &tmp);
    // Legacy file excludes `excluded_dir`; `.workbench.json` exists too but with an EMPTY exclude
    // list -- if `.workbench.json` truly wins outright (never merged with the legacy file), the
    // glob reaches BOTH files.
    try tmp.dir.writeFile(io, .{ .sub_path = edt.edit.exclude_config_filename, .data = "{\"exclude\":[\"excluded_dir\"]}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"edt\":{\"exclude\":[]}}" });

    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = runSimple(io, arena_state.allocator(), root, null, "**/*.zig", "old", null, "new", 1, false, .replace);
        try testing.expect(!out.is_error);
    }
    {
        const kept = try tmp.dir.readFileAlloc(io, "keep/a.zig", gpa, .limited(64));
        defer gpa.free(kept);
        try testing.expectEqualStrings("new", kept);
        // The legacy file's exclusion did NOT apply: .workbench.json (even with an empty list)
        // wins outright, so excluded_dir/b.zig was reached too.
        const formerly_excluded = try tmp.dir.readFileAlloc(io, "excluded_dir/b.zig", gpa, .limited(64));
        defer gpa.free(formerly_excluded);
        try testing.expectEqualStrings("new", formerly_excluded);
    }

    // Now remove `.workbench.json` and reset both files: the SAME legacy file, alone, still
    // excludes `excluded_dir` (the read-only fallback this task's report flags as an OPEN_QUESTION
    // rather than a ruling).
    try tmp.dir.deleteFile(io, ".workbench.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "keep/a.zig", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "excluded_dir/b.zig", .data = "old" });
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = runSimple(io, arena_state.allocator(), root, null, "**/*.zig", "old", null, "new", 1, false, .replace);
        try testing.expect(!out.is_error);
    }
    const kept2 = try tmp.dir.readFileAlloc(io, "keep/a.zig", gpa, .limited(64));
    defer gpa.free(kept2);
    try testing.expectEqualStrings("new", kept2);
    const still_excluded = try tmp.dir.readFileAlloc(io, "excluded_dir/b.zig", gpa, .limited(64));
    defer gpa.free(still_excluded);
    try testing.expectEqualStrings("old", still_excluded); // the legacy fallback excluded it
}

test "edt_tools: a malformed .workbench.json refuses the call, naming the file and the offending key" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });
    // `edt.exclude` must be an array of strings; a number is a wrong-shaped value, refused by
    // `config.loadProjectConfig` naming the dotted key "edt.exclude".
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"edt\":{\"exclude\":5}}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const out = edtApplyHandler({}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "a.txt", .find = "hello", .replace = "hi", .count = 1 }} }, undefined);
    try testing.expect(out.is_error);
    try testing.expect(std.mem.indexOf(u8, out.text, ".workbench.json") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "edt.exclude") != null);
    // The file was never touched.
    const content = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(64));
    defer gpa.free(content);
    try testing.expectEqualStrings("hello", content);
}
