// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `edt_*` MCP tool family (`docs/server.md`, "Tool families" -> "edt"; Enix task 01M29TNCR):
//! one tool per `edt.verb_table` entry ("apply", "replace", "regex", "replace_between", "append"),
//! plus `edt_conflict_list`/`edt_conflict_resolve` for the "conflict" verb, which server.md's own
//! edt table splits into two tools (its `mode` param becomes the tool identity instead of an
//! argument) -- `tool_parity` in this file's tests holds that split as data.
//!
//! **The strictness contract is unchanged; this file is only edt's front end** (01M29TNCR): a count
//! mismatch, a zero-match glob, `flip` without `keep: both`, and unbalanced/nested conflict markers
//! are refusals exactly as on the CLI. Every handler calls `edt.apply`/`edt.simpleEdit`/
//! `edt.conflictList`/`edt.conflictResolve` directly -- never a second implementation of the
//! strictness these already enforce.
//!
//! **Declared differences from the CLI** (docs/server.md "edt"): `apply`'s plan is the call's
//! `edits` array inline (not a `--plan <file.json>` path), and an edit's `count` is REQUIRED (the
//! CLI defaults it to 1); conflict's `count` stays an optional assertion. `append` has no `count`
//! field at all -- its own `verb_table` entry never had one (there is no anchor to assert a count
//! against). The parity test walks `edt.verb_table` and checks every tool against these as data.
//!
//! **The root rule** (docs/server.md "Paths", the `edt_*` row): every `file`/`glob` is validated
//! against a `root` parameter via the `roots` module before this file ever calls into `edt` --
//! `root` itself must be an absolute, existing directory; a `file`/`glob` must be relative, contain
//! no `..` segment, and (for `file` only) its real path following symlinks -- the final component
//! included, since `edt` opens the file by path and so writes through a final-component link --
//! must not leave `root`. A glob needs no such check: its walk matches regular files only and never
//! enters a symlinked directory, so a symlink is never a glob match.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const edt = @import("edt");
const roots = @import("roots");
const platform = @import("platform");
const config = @import("config");
const Ctx = @import("ctx").Ctx;

// ---- the exclude-config seam (docs/server.md "Config": `edt.exclude`) --------------------------
//
// `.workbench.json`'s unified `edt.exclude` key (Enix 01M2G69M9's "config-git" lane, `config.zig`)
// is the ONLY source: discovered by walking up from the call's root to its enclosing work tree top
// (`config.findWorkTreeTop`), read strictly (`config.loadProjectConfig`), and rebased onto the
// call's own root (`config.rebaseExcludesForRoot`) per server.md's anchored-entry rule.
//
// **Hard cutover, no legacy fallback** (Enix 01M2JMMNH, the orchestrator's ruling built with
// 01M2HQBYF part 2): edt's own pre-unification `.edt-exclude.json` is no longer read anywhere, by
// either the CLI or these MCP tools -- a lone `.edt-exclude.json` with no `.workbench.json` present
// is silently ignored (empty excludes), not honoured. server.md's "Config" already ruled ONE
// per-project file for exactly this reason: two config files for tools shipped from one repository
// is two discovery rules to keep aligned and two places an agent must know to look. Enix's own
// migration off `.edt-exclude.json` lands in the same change as this cutover (01M2HQBYF part 2).
//
// **Every config problem is a strict refusal naming the file and key** (docs/server.md "Config":
// "strict on every read"), never a silently empty exclude list -- see `loadExcludesOrRefuse` below.

pub const ExcludeSet = struct {
    excludes: []const []const u8,
    /// The config file(s) THIS load actually read (present, whether or not it parsed) -- fed to
    /// `config.recordConfigFilesRead` so `server_info` can report it. Empty when no config
    /// file exists at all (a plain "no project facts" case, `docs/server.md`'s own wording).
    files_read: []const []const u8,
};

pub const ExcludeLoadResult = union(enum) {
    ok: ExcludeSet,
    /// A `.workbench.json` that is present but malformed.
    invalid: config.ConfigProblem,
    /// The root's config could not be located or read at all (an I/O error, not a config problem);
    /// carries the error name.
    unreadable: []const u8,
};

pub const ExcludeLoader = *const fn (io: Io, gpa: Allocator, dir: Io.Dir) Allocator.Error!ExcludeLoadResult;

fn oneFile(gpa: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
    const arr = try gpa.alloc([]const u8, 1);
    arr[0] = path;
    return arr;
}

fn configExcludes(io: Io, gpa: Allocator, dir: Io.Dir) Allocator.Error!ExcludeLoadResult {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = dir.realPath(io, &buf) catch |e| return .{ .unreadable = @errorName(e) };
    const root_real = buf[0..n];

    const tree_top = (config.findWorkTreeTop(io, root_real) catch |e|
        return .{ .unreadable = @errorName(e) }) orelse root_real;

    const workbench_path = try Io.Dir.path.join(gpa, &.{ tree_top, config.project_config_filename });

    // No `.workbench.json` at the discovered tree top: no project facts at all (never a fallback to
    // a lone `.edt-exclude.json` -- the hard cutover above).
    if (!platform.fileExists(io, workbench_path)) return .{ .ok = .{ .excludes = &.{}, .files_read = &.{} } };

    const result = config.loadProjectConfig(io, gpa, tree_top) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .unreadable = @errorName(e) },
    };
    switch (result) {
        .invalid => |p| return .{ .invalid = p },
        .ok => |c| {
            const rebased = config.rebaseExcludesForRoot(gpa, c.edt_exclude, tree_top, root_real) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // Both paths come from realPath, so this cannot happen; it is still a refusal, not UB.
                error.RelativePath => return .{ .unreadable = @errorName(e) },
            };
            return .{ .ok = .{ .excludes = rebased, .files_read = try oneFile(gpa, workbench_path) } };
        },
    }
}

pub const extra_excludes_loader: ExcludeLoader = configExcludes;

// ---- shared plumbing ----------------------------------------------------------------------------

// A preview is the file's own bytes and a glob-expanded name is the directory's, so results go through
// `mcp.jsonText` (`edt.ApplyResult.lossy`, `edt.HunkPreview.lossy`).
const jsonOk = mcp.jsonOk;
const jsonErr = mcp.jsonErr;

fn errFmt(arena: Allocator, comptime fmt: []const u8, args: anytype) mcp.Outcome {
    const text = arena.print(fmt, args) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.err(text);
}

/// `root` must be absolute (docs/server.md's edt_* row: "any directory"); `roots.resolveRoot`
/// answers `error.RelativePath` for one that is not, which the callers map to `RootNotAbsolute`.
fn resolveEdtRoot(io: Io, gpa: Allocator, root: []const u8) ![]const u8 {
    return roots.resolveRoot(io, gpa, root) catch |e| switch (e) {
        error.RelativePath => error.RootNotAbsolute,
        else => e,
    };
}

/// One `file`/`glob` field's refusal message, or null if clean. `check_symlink_escape` is true only
/// for `file` -- see this file's own doc comment for why a glob's matched files need no such check.
fn checkRelPath(arena: Allocator, io: Io, root_real: []const u8, value: []const u8, field: []const u8, check_symlink_escape: bool) !?[]const u8 {
    if (value.len == 0) return null;
    if (Io.Dir.path.isAbsolute(value))
        return try arena.print("{s}: an absolute path is refused; it must be relative to root", .{field});
    // A `file` is opened through the OS, which splits on the platform's separators; a `glob` is
    // matched by edt's own splitter, which treats `\` as a separator on every platform.
    if (check_symlink_escape) {
        var it = std.mem.splitAny(u8, value, roots.path_seps);
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return try arena.print("{s}: a '..' segment is refused", .{field});
        }
    } else {
        var it: edt.edit.SegIter = .{ .rest = value };
        while (it.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) return try arena.print("{s}: a '..' segment is refused", .{field});
        }
    }
    if (!check_symlink_escape) return null;
    const joined = try Io.Dir.path.join(arena, &.{ root_real, value });
    // `resolveForWriteThrough`, never `resolveForContainment` (review-2 finding A5): `edt` reads and
    // writes `file` by path, which follows a symlink at the FINAL component too, so the check must
    // follow it as well or `docs/x.md -> /elsewhere/CLAUDE.md` is judged inside root and written
    // outside it.
    const resolved = roots.resolveForWriteThrough(io, arena, joined) catch |e| switch (e) {
        error.DotDotSegment => return try arena.print("{s}: a '..' segment is refused", .{field}),
        error.DanglingSymlink => return try arena.print("{s}: a symlink whose target does not exist is refused (its real path cannot be checked against root)", .{field}),
        else => |other| return other,
    };
    const one_root = [_][]const u8{root_real};
    if (try roots.containingRoot(arena, resolved, &one_root) == null)
        return try arena.print("{s}: its real path (following symlinks) leaves root", .{field});
    return null;
}

fn openRootDir(io: Io, root_real: []const u8) !Io.Dir {
    return Io.Dir.openDirAbsolute(io, root_real, .{});
}

/// Loads the exclude set for `dir` (a root already opened by the caller) and records which config
/// file(s) it read against `root_real` (`config.recordConfigFilesRead`, its own fixed
/// allocator -- this record outlives any one call, so it is never `arena`- or `gpa`-owned by a
/// particular handler invocation). A config PROBLEM (a `.workbench.json` present but malformed)
/// comes back as `.refused`, a ready-to-return tool refusal naming the file and key (docs/server.md
/// "Config": "a hard error naming the file and the key") -- never silently treated as "no excludes".
fn loadExcludesOrRefuse(io: Io, arena: Allocator, root_real: []const u8, dir: Io.Dir) union(enum) { ok: []const []const u8, refused: mcp.Outcome } {
    const loaded = extra_excludes_loader(io, arena, dir) catch return .{ .refused = mcp.Outcome.err("oom") };
    return switch (loaded) {
        .ok => |set| blk: {
            config.recordConfigFilesRead(io, root_real, set.files_read);
            break :blk .{ .ok = set.excludes };
        },
        .invalid => |p| .{ .refused = errFmt(arena, "{f}", .{p}) },
        .unreadable => |name| .{ .refused = errFmt(arena, "cannot read the project config for root '{s}': {s}", .{ root_real, name }) },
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

fn edtApplyHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ApplyArgs, _: *const mcp.Cancel) mcp.Outcome {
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
    for (args.edits, edits) |e, *out| {
        out.* = edt.edit.editOf(.{ .file = e.file, .glob = e.glob, .op = e.op, .find = e.find, .until = e.until, .replace = e.replace, .count = e.count }) catch |err| return errFmt(arena, "edt_apply: {s}", .{@errorName(err)});
    }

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

fn simpleHandler(comptime op: edt.SimpleOp) fn (Ctx, Allocator, Io, Allocator, SimpleArgs, *const mcp.Cancel) mcp.Outcome {
    return struct {
        fn call(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: SimpleArgs, _: *const mcp.Cancel) mcp.Outcome {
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

fn edtReplaceBetweenHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ReplaceBetweenArgs, _: *const mcp.Cancel) mcp.Outcome {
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

fn edtAppendHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: AppendArgs, _: *const mcp.Cancel) mcp.Outcome {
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

fn edtConflictListHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ConflictListArgs, _: *const mcp.Cancel) mcp.Outcome {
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
    keep: ?edt.KeepSide = null,
    flip: bool = false,
    /// Only with `keep: text` (required there): the hunk's replacement, verbatim. The CLI's `to_file`
    /// has no tool counterpart: content is inline over MCP.
    to: ?[]const u8 = null,
    count: ?usize = null,
    dry_run: bool = false,
};

fn edtConflictResolveHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ConflictResolveArgs, _: *const mcp.Cancel) mcp.Outcome {
    _ = gpa;
    const root_real = resolveEdtRoot(io, arena, args.root) catch |e| return errFmt(arena, "root: {s}", .{@errorName(e)});
    const msg = checkRelPath(arena, io, root_real, args.file, "file", true) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
    if (msg) |m| return mcp.Outcome.err(m);

    // `flip` only means something under `keep: both`; the typed API makes that unrepresentable, so the
    // refusal is made here, where the two arguments are still separate.
    const keep = edt.edit.keepOf(args.keep, args.flip, args.to) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});

    var dir = openRootDir(io, root_real) catch return mcp.Outcome.err("cannot open root directory");
    defer dir.close(io);

    const res = edt.conflictResolve(io, arena, dir, .{
        .file = args.file,
        .hunk = args.hunk,
        .keep = keep,
        .count = args.count,
        .dry_run = args.dry_run,
    }) catch |err| return errFmt(arena, "{s}", .{@errorName(err)});
    return switch (res) {
        .resolved => |r| jsonOk(arena, r),
        .count_mismatch => |cm| jsonErr(arena, cm),
        .hunk_out_of_range => |ho| jsonErr(arena, ho),
        .ending_refused => |er| jsonErr(arena, er),
        .write_failed => |wf| jsonErr(arena, wf),
    };
}

// ---- the tool table -------------------------------------------------------------------------

pub const tool_table = [_]mcp.Tool(Ctx){
    mcp.def(Ctx, ApplyArgs, "edt_apply", edt.helpFor("apply").?, .{ .cancel = .runs_to_completion, .lock = .root }, edtApplyHandler),
    mcp.def(Ctx, SimpleArgs, "edt_replace", edt.helpFor("replace").?, .{ .cancel = .runs_to_completion, .lock = .root }, simpleHandler(.replace)),
    mcp.def(Ctx, SimpleArgs, "edt_regex", edt.helpFor("regex").?, .{ .cancel = .runs_to_completion, .lock = .root }, simpleHandler(.regex)),
    mcp.def(Ctx, ReplaceBetweenArgs, "edt_replace_between", edt.helpFor("replace_between").?, .{ .cancel = .runs_to_completion, .lock = .root }, edtReplaceBetweenHandler),
    mcp.def(Ctx, AppendArgs, "edt_append", edt.helpFor("append").?, .{ .cancel = .runs_to_completion, .lock = .root }, edtAppendHandler),
    mcp.def(Ctx, ConflictListArgs, "edt_conflict_list", edt.helpFor("conflict").?, .{ .read_only = true }, edtConflictListHandler),
    mcp.def(Ctx, ConflictResolveArgs, "edt_conflict_resolve", edt.helpFor("conflict").?, .{ .cancel = .runs_to_completion, .lock = .root }, edtConflictResolveHandler),
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

// ---- verb/tool parity (docs/server.md "edt": "a new verb cannot ship without its tool") ----------
//
// Driven by `edt.verb_table` itself, never a hand-listed copy of it (review-2 finding A30: the
// pre-fix test hard-coded 7 names and hand-picked fields, so a new verb or param shipped without
// failing it). `tool_parity` is the ONLY hand-written part, and it holds nothing but the mapping
// from verb to tool and the declared differences, as data:
//   * every tool adds `root` (docs/server.md "Paths": the explicit-root rule);
//   * `apply`'s `plan` (a file path) is `edits` (the plan's edit objects inline), and each
//     `EditIn` carries `edt.PlanEdit`'s fields exactly, with `count` required;
//   * `count` is required over MCP where the verb has it optional -- except `conflict`, whose
//     `count` is an optional assertion on both surfaces;
//   * `conflict` splits into `edt_conflict_list`/`edt_conflict_resolve`: `mode` becomes the tool's
//     identity, and the list tool omits the resolve-only params.

const ParityDiff = struct {
    /// Verb params this tool does not carry.
    omit: []const []const u8 = &.{},
    /// A verb param carried under another name, with a different shape (only `plan` -> `edits`).
    rename_from: ?[]const u8 = null,
    rename_to: ?[]const u8 = null,
    /// Verb params that are optional on the CLI and required over MCP.
    make_required: []const []const u8 = &.{},
};

const ToolParity = struct {
    verb: []const u8,
    tool: []const u8,
    Args: type,
    diff: ParityDiff = .{},
};

const tool_parity = [_]ToolParity{
    .{ .verb = "apply", .tool = "edt_apply", .Args = ApplyArgs, .diff = .{ .rename_from = "plan", .rename_to = "edits" } },
    .{ .verb = "replace", .tool = "edt_replace", .Args = SimpleArgs, .diff = .{ .make_required = &.{"count"} } },
    .{ .verb = "regex", .tool = "edt_regex", .Args = SimpleArgs, .diff = .{ .make_required = &.{"count"} } },
    .{ .verb = "replace_between", .tool = "edt_replace_between", .Args = ReplaceBetweenArgs, .diff = .{ .make_required = &.{"count"} } },
    .{ .verb = "append", .tool = "edt_append", .Args = AppendArgs },
    .{ .verb = "conflict", .tool = "edt_conflict_list", .Args = ConflictListArgs, .diff = .{ .omit = &.{ "mode", "hunk", "keep", "flip", "to", "to_file", "dry_run" } } },
    .{ .verb = "conflict", .tool = "edt_conflict_resolve", .Args = ConflictResolveArgs, .diff = .{ .omit = &.{ "mode", "to_file" } } },
};

fn nameIn(list: []const []const u8, name: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn verbSpec(name: []const u8) ?edt.edit.VerbSpec {
    for (edt.verb_table) |v| if (std.mem.eql(u8, v.name, name)) return v;
    return null;
}

fn paramIn(spec: edt.edit.VerbSpec, name: []const u8) ?edt.edit.Param {
    for (spec.params) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// Does an Args field of type `T` carry a verb param of `kind`? Optionality is requiredness, which
/// is checked separately, so an optional wrapper is looked through.
fn kindMatches(kind: edt.edit.ParamKind, comptime T: type) bool {
    const Inner = switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
    return switch (kind) {
        .string => Inner == []const u8,
        .usize => Inner == usize,
        .bool => Inner == bool,
        .keep_enum => Inner == edt.KeepSide,
        .conflict_mode => false, // never a field: it is the tool identity
    };
}

/// Set only by the checker's own negative test, whose failures are expected and need no report.
var parity_quiet = false;

fn parityFail(comptime fmt: []const u8, args: anytype) error{ParityMismatch} {
    if (!parity_quiet) std.debug.print("edt parity: " ++ fmt ++ "\n", args);
    return error.ParityMismatch;
}

/// One tool against its verb: every verb param present (renamed/omitted only as declared), with
/// matching kind and requiredness; every Args field accounted for; every declared difference
/// naming a real param, so stale difference data fails too.
fn checkToolParity(comptime p: ToolParity) !void {
    const spec = verbSpec(p.verb) orelse return parityFail("{s}: verb {s} is not in verb_table", .{ p.tool, p.verb });
    const info = @typeInfo(p.Args).@"struct";

    for (spec.params) |param| {
        const omitted = nameIn(p.diff.omit, param.name);
        const renamed = p.diff.rename_from != null and std.mem.eql(u8, p.diff.rename_from.?, param.name);
        const want_name = if (renamed) p.diff.rename_to.? else param.name;
        var found = false;
        inline for (info.field_names, info.field_types, info.field_attrs) |f_name, F, f_attrs| {
            if (std.mem.eql(u8, f_name, want_name)) {
                found = true;
                if (omitted) return parityFail("{s}: carries {s}, which its declared differences omit", .{ p.tool, f_name });
                const required = f_attrs.default_value_ptr == null;
                const want_required = param.required or nameIn(p.diff.make_required, param.name);
                if (required != want_required) return parityFail("{s}.{s}: required={} but the verb and declared differences say {}", .{ p.tool, f_name, required, want_required });
                if (!renamed and !kindMatches(param.kind, F)) return parityFail("{s}.{s}: type {s} does not carry verb param kind {s}", .{ p.tool, f_name, @typeName(F), @tagName(param.kind) });
            }
        }
        if (!found and !omitted) return parityFail("{s}: missing verb {s}'s param {s}", .{ p.tool, p.verb, want_name });
    }

    inline for (info.field_names, info.field_types, info.field_attrs) |f_name, F, f_attrs| {
        const is_root = std.mem.eql(u8, f_name, "root");
        const is_rename_target = p.diff.rename_to != null and std.mem.eql(u8, p.diff.rename_to.?, f_name);
        const is_param = paramIn(spec, f_name) != null;
        if (!is_root and !is_rename_target and !is_param) return parityFail("{s}.{s}: not a param of verb {s} and not a declared difference", .{ p.tool, f_name, p.verb });
        if (is_root and (F != []const u8 or f_attrs.default_value_ptr != null)) return parityFail("{s}.root must be a required string", .{p.tool});
    }
    if (!@hasField(p.Args, "root")) return parityFail("{s}: has no root", .{p.tool});

    for (p.diff.omit) |o| if (paramIn(spec, o) == null) return parityFail("{s}: declared omission {s} is not a param of {s}", .{ p.tool, o, p.verb });
    for (p.diff.make_required) |r| {
        const param = paramIn(spec, r) orelse return parityFail("{s}: declared make_required {s} is not a param of {s}", .{ p.tool, r, p.verb });
        if (param.required) return parityFail("{s}: declared make_required {s} is already required on the CLI", .{ p.tool, r });
    }
    if (p.diff.rename_from) |from| if (paramIn(spec, from) == null) return parityFail("{s}: declared rename {s} is not a param of {s}", .{ p.tool, from, p.verb });
}

test "configExcludes: invalid JSON in .workbench.json renders without an empty-key clause" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = config.project_config_filename, .data = "{ not json" });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try configExcludes(io, arena, tmp.dir);
    try testing.expect(res == .invalid);
    try testing.expect(res.invalid.key == null);
    const text = try arena.print("{f}", .{res.invalid});
    try testing.expect(std.mem.find(u8, text, "(key") == null);
    try testing.expect(std.mem.find(u8, text, "invalid JSON") != null);
}

test "configExcludes: a .workbench.json that cannot be read is unreadable (AccessDenied), never read as no project file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (platform.selfUid() == 0) return error.SkipZigTest; // root reads a 000 file
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = config.project_config_filename, .data = "{\"edt\": {\"exclude\": [\"build/\"]}}" });
    try tmp.dir.setFilePermissions(io, config.project_config_filename, @fromBackingInt(@intCast(0)), .{});
    defer tmp.dir.setFilePermissions(io, config.project_config_filename, @fromBackingInt(@intCast(0o644)), .{}) catch {};
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const res = try configExcludes(io, arena_state.allocator(), tmp.dir);
    try testing.expect(res == .unreadable);
    try testing.expectEqualStrings("AccessDenied", res.unreadable);
}

test "edt_tools: every verb_table verb has a tool, every tool is a verb's, and each tool's params equal its verb's apart from the declared differences (review-2 A30)" {
    // Every verb has at least one tool.
    for (edt.verb_table) |v| {
        var has = false;
        inline for (tool_parity) |p| {
            if (std.mem.eql(u8, p.verb, v.name)) has = true;
        }
        if (!has) return parityFail("verb {s} has no tool", .{v.name});
    }
    // `tool_parity` and the real `tool_table` name the same tools, once each, with the same Args
    // (compared through the schema `mcp.def` derived from them).
    try testing.expectEqual(tool_parity.len, tool_table.len);
    inline for (tool_parity) |p| {
        var hits: usize = 0;
        for (tool_table) |t| {
            if (std.mem.eql(u8, t.name, p.tool)) {
                hits += 1;
                try testing.expectEqualStrings(mcp.schemaFor(p.Args), t.schema);
            }
        }
        if (hits != 1) return parityFail("{s} appears {d} times in tool_table", .{ p.tool, hits });
        try checkToolParity(p);
    }
}

test "edt_tools: EditIn carries edt.PlanEdit's fields exactly, with count made required (the declared inline-plan difference)" {
    const edit_info = @typeInfo(edt.PlanEdit).@"struct";
    const in_info = @typeInfo(EditIn).@"struct";
    try testing.expectEqual(edit_info.field_names.len, in_info.field_names.len);
    inline for (edit_info.field_names, edit_info.field_types, edit_info.field_attrs, in_info.field_names, in_info.field_types, in_info.field_attrs) |ef_name, EF, ef_attrs, inf_name, INF, inf_attrs| {
        try testing.expectEqualStrings(ef_name, inf_name);
        try testing.expect(EF == INF);
        const edit_required = ef_attrs.default_value_ptr == null;
        const in_required = inf_attrs.default_value_ptr == null;
        if (std.mem.eql(u8, ef_name, "count")) {
            try testing.expect(!edit_required and in_required);
        } else {
            try testing.expectEqual(edit_required, in_required);
        }
    }
}

test "edt_tools: the parity checker fails a tool that drifts from its verb (its own paired negative)" {
    // A30's rule 5: the check must be ABLE to fail. Each fixture is one realistic drift.
    parity_quiet = true;
    defer parity_quiet = false;
    const MissingCount = struct { root: []const u8, file: ?[]const u8 = null, glob: ?[]const u8 = null, find: []const u8, to: []const u8 = "", dry_run: bool = false };
    const OptionalCount = struct { root: []const u8, file: ?[]const u8 = null, glob: ?[]const u8 = null, find: []const u8, to: []const u8 = "", count: ?usize = null, dry_run: bool = false };
    const ExtraField = struct { root: []const u8, file: ?[]const u8 = null, glob: ?[]const u8 = null, to: []const u8 = "", dry_run: bool = false, force: bool = false };
    const WrongKind = struct { root: []const u8, file: ?[]const u8 = null, glob: ?[]const u8 = null, to: usize = 0, dry_run: bool = false };
    const NoRoot = struct { file: ?[]const u8 = null, glob: ?[]const u8 = null, to: []const u8 = "", dry_run: bool = false };
    try testing.expectError(error.ParityMismatch, checkToolParity(.{ .verb = "replace", .tool = "t", .Args = MissingCount, .diff = .{ .make_required = &.{"count"} } }));
    try testing.expectError(error.ParityMismatch, checkToolParity(.{ .verb = "replace", .tool = "t", .Args = OptionalCount, .diff = .{ .make_required = &.{"count"} } }));
    try testing.expectError(error.ParityMismatch, checkToolParity(.{ .verb = "append", .tool = "t", .Args = ExtraField }));
    try testing.expectError(error.ParityMismatch, checkToolParity(.{ .verb = "append", .tool = "t", .Args = WrongKind }));
    try testing.expectError(error.ParityMismatch, checkToolParity(.{ .verb = "append", .tool = "t", .Args = NoRoot }));
    // Stale difference data: omitting a param the verb does not have.
    try testing.expectError(error.ParityMismatch, checkToolParity(.{ .verb = "append", .tool = "t", .Args = AppendArgs, .diff = .{ .omit = &.{"count"} } }));
    // A verb with no tool at all.
    try testing.expectError(error.ParityMismatch, checkToolParity(.{ .verb = "no_such_verb", .tool = "t", .Args = AppendArgs }));
    // Paired positive: the real append tool passes.
    try checkToolParity(.{ .verb = "append", .tool = "edt_append", .Args = AppendArgs });
}

// ---- tool/doc parity (docs/server.md's edt table names each tool's inputs) -----------------------
//
// The table drifted from the landed tools once (01M2JS5XC: `edt_append` listed a `count` it never
// had, `edt_conflict_resolve` omitted `dry_run`), so the Inputs cell is checked against the same
// `tool_parity` Args the verb parity test uses. The cell's grammar: every backticked span OUTSIDE
// parentheses names one input by its leading identifier (`keep: head \| incoming \| both` is
// `keep`); a parenthetical is commentary, except that one opening with "required" or "optional"
// right after an input asserts that input's requiredness. Every tool is in exactly one row, and
// every row names only real tools.

/// The shipped `docs/server.md` (an anonymous import `build.zig` adds to the test module only).
const server_md = @embedFile("server_md");

const DocMarker = enum { none, required, optional };
const DocField = struct { name: []const u8, marker: DocMarker };
const DocRow = struct { tools: []const []const u8, fields: []const DocField };

/// A row's cells, split on every `|` not escaped as `\|`, trimmed, without the empty outer ends.
fn docCells(arena: Allocator, line: []const u8) ![]const []const u8 {
    var cells: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    for (line, 0..) |c, i| {
        if (c == '|' and (i == 0 or line[i - 1] != '\\')) {
            if (i > start) try cells.append(arena, std.mem.trim(u8, line[start..i], " "));
            start = i + 1;
        }
    }
    return cells.toOwnedSlice(arena);
}

fn identPrefix(s: []const u8) []const u8 {
    var n: usize = 0;
    while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or s[n] == '_')) n += 1;
    return s[0..n];
}

/// Every backticked span of `cell` outside parentheses, by its leading identifier, with the
/// requiredness marker of a parenthetical that directly follows it.
fn docFields(arena: Allocator, cell: []const u8) ![]const DocField {
    var out: std.ArrayList(DocField) = .empty;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < cell.len) : (i += 1) {
        switch (cell[i]) {
            '`' => {
                const close = std.mem.findScalarPos(u8, cell, i + 1, '`') orelse return error.DocUnclosedBacktick;
                if (depth == 0) {
                    var marker: DocMarker = .none;
                    const rest = std.mem.trimStart(u8, cell[close + 1 ..], " ");
                    if (std.mem.startsWith(u8, rest, "(required")) marker = .required;
                    if (std.mem.startsWith(u8, rest, "(optional")) marker = .optional;
                    try out.append(arena, .{ .name = identPrefix(cell[i + 1 .. close]), .marker = marker });
                }
                i = close;
            },
            '(' => depth += 1,
            ')' => depth -|= 1,
            else => {},
        }
    }
    return out.toOwnedSlice(arena);
}

/// The lines of `md` under the heading line `heading` (compared whole, CR-tolerant: a Windows
/// checkout with `core.autocrlf` ends every line `\r\n`), up to the next line that starts a heading.
/// Null when no line is that heading. The returned span is a slice of `md`.
fn docSection(md: []const u8, heading: []const u8) ?[]const u8 {
    var pos: usize = 0;
    var start: ?usize = null;
    while (pos < md.len) {
        const nl = std.mem.findScalarPos(u8, md, pos, '\n') orelse md.len;
        const line = std.mem.trimEnd(u8, md[pos..nl], "\r");
        if (start) |s| {
            if (std.mem.startsWith(u8, line, "#")) return md[s..pos];
        } else if (std.mem.eql(u8, line, heading)) start = @min(nl + 1, md.len);
        pos = nl + 1;
    }
    return if (start) |s| md[s..] else null;
}

/// The table rows under `md`'s `#### edt` heading, up to the next heading.
fn docEdtRows(arena: Allocator, md: []const u8) ![]const DocRow {
    const section = docSection(md, "#### edt") orelse return error.DocSectionMissing;
    var rows: std.ArrayList(DocRow) = .empty;
    var lines = std.mem.splitScalar(u8, section, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "| `")) continue;
        const cells = try docCells(arena, line);
        if (cells.len < 2) return error.DocRowMalformed;
        var tools: std.ArrayList([]const u8) = .empty;
        for (try docFields(arena, cells[0])) |f| try tools.append(arena, f.name);
        try rows.append(arena, .{ .tools = try tools.toOwnedSlice(arena), .fields = try docFields(arena, cells[1]) });
    }
    return rows.toOwnedSlice(arena);
}

fn docMismatch(comptime fmt: []const u8, args: anytype) error{DocMismatch} {
    if (!parity_quiet) std.debug.print("edt doc parity: " ++ fmt ++ "\n", args);
    return error.DocMismatch;
}

/// `md`'s edt table against `tool_parity`: each tool in exactly one row, whose inputs are exactly
/// the tool's Args fields, each marked requiredness matching; no row naming a tool that is not one.
fn checkDocParity(arena: Allocator, md: []const u8) !void {
    const rows = try docEdtRows(arena, md);
    for (rows) |row| for (row.tools) |t| {
        var known = false;
        inline for (tool_parity) |p| {
            if (std.mem.eql(u8, p.tool, t)) known = true;
        }
        if (!known) return docMismatch("row names {s}, which is not an edt tool", .{t});
    };
    inline for (tool_parity) |p| {
        var row: ?DocRow = null;
        for (rows) |r| if (nameIn(r.tools, p.tool)) {
            if (row != null) return docMismatch("{s} appears in more than one row", .{p.tool});
            row = r;
        };
        const fields = (row orelse return docMismatch("{s} has no row", .{p.tool})).fields;
        const arg_info = @typeInfo(p.Args).@"struct";
        for (fields) |df| {
            var found = false;
            inline for (arg_info.field_names, arg_info.field_attrs) |f_name, f_attrs| {
                if (std.mem.eql(u8, f_name, df.name)) {
                    found = true;
                    const required = f_attrs.default_value_ptr == null;
                    if ((df.marker == .required and !required) or (df.marker == .optional and required))
                        return docMismatch("{s}.{s}: the doc marks it {s}, the tool has required={}", .{ p.tool, df.name, @tagName(df.marker), required });
                }
            }
            if (!found) return docMismatch("{s}: the doc lists {s}, which the tool does not take", .{ p.tool, df.name });
        }
        inline for (arg_info.field_names) |f_name| {
            var listed = false;
            for (fields) |df| {
                if (std.mem.eql(u8, df.name, f_name)) listed = true;
            }
            if (!listed) return docMismatch("{s}: takes {s}, which the doc does not list", .{ p.tool, f_name });
        }
    }
}

test "edt_tools: the doc parity parser reads a CRLF checkout of docs/server.md the same as an LF one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const crlf = try std.mem.replaceOwned(u8, arena, server_md, "\n", "\r\n");
    try testing.expect(std.mem.find(u8, crlf, "\r\n#### edt\r\n") != null);
    try checkDocParity(arena, crlf);
    const lf_rows = try docEdtRows(arena, server_md);
    const crlf_rows = try docEdtRows(arena, crlf);
    try testing.expectEqual(lf_rows.len, crlf_rows.len);
    for (lf_rows, crlf_rows) |a, b| {
        try testing.expectEqual(a.tools.len, b.tools.len);
        try testing.expectEqual(a.fields.len, b.fields.len);
    }
    try testing.expectError(error.DocSectionMissing, docEdtRows(arena, "# x\r\n#### edtx\r\n"));
}

test "edt_tools: docs/server.md's edt table lists exactly each tool's inputs, with matching requiredness (01M2JS5XC)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try checkDocParity(arena_state.allocator(), server_md);
}

test "edt_tools: the doc parity checker fails a table that drifts from the tools (its own paired negative)" {
    parity_quiet = true;
    defer parity_quiet = false;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Each fixture is the real doc with ONE realistic drift, so a failure is that drift's.
    const drifts = [_]struct { from: []const u8, to: []const u8 }{
        // An input the tool does not take (the original edt_append drift).
        .{ .from = "| `edt_append` | `root`, `file` or `glob`, `to`, `dry_run`", .to = "| `edt_append` | `root`, `file` or `glob`, `to`, `count` (required), `dry_run`" },
        // An input the tool takes, missing (the original edt_conflict_resolve drift).
        .{ .from = "`count` (optional assertion), `dry_run` |", .to = "`count` (optional assertion) |" },
        // Requiredness contradicting the tool.
        .{ .from = "| `edt_replace`, `edt_regex` | `root`, `file` or `glob`, `find`, `to`, `count` (required)", .to = "| `edt_replace`, `edt_regex` | `root`, `file` or `glob`, `find`, `to`, `count` (optional)" },
        // A tool with no row.
        .{ .from = "| `edt_replace`, `edt_regex` |", .to = "| `edt_replace` |" },
        // A row for a tool that does not exist.
        .{ .from = "| `edt_replace_between` | `root`", .to = "| `edt_replace_between`, `edt_frobnicate` | `root`" },
        // A tool in two rows.
        .{ .from = "| `edt_conflict_list` | `root`", .to = "| `edt_conflict_list`, `edt_append` | `root`" },
    };
    for (drifts) |d| {
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, server_md, d.from));
        const drifted = try std.mem.replaceOwned(u8, arena, server_md, d.from, d.to);
        try testing.expectError(error.DocMismatch, checkDocParity(arena, drifted));
    }
    // A backticked span inside a parenthetical is commentary, not an input.
    const fields = try docFields(arena, "`root`, `edits` (the plan's edit objects inline, `count` required on each), `keep: head \\| both`");
    try testing.expectEqual(@as(usize, 3), fields.len);
    try testing.expectEqualStrings("keep", fields[2].name);
}

test "edt_tools: a final-component symlink leaving root is refused and its target untouched; an in-root link still edits (review-2 A5)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = buf[0..n];
    try tmp.dir.createDirPath(io, "root/docs");
    try tmp.dir.createDirPath(io, "outside");
    const victim_body = "before\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch\nafter\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/CLAUDE.md", .data = victim_body });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/real.md", .data = "hello world" });
    const root = try Io.Dir.path.join(gpa, &.{ base, "root" });
    defer gpa.free(root);
    const victim = try Io.Dir.path.join(gpa, &.{ base, "outside", "CLAUDE.md" });
    defer gpa.free(victim);
    const out_link = try Io.Dir.path.join(gpa, &.{ root, "docs", "x.md" });
    defer gpa.free(out_link);
    try ts.symLinkAbsolute(io, victim, out_link, .{});
    const in_link = try Io.Dir.path.join(gpa, &.{ root, "docs", "in.md" });
    defer gpa.free(in_link);
    try ts.symLink(io, "../real.md", in_link, .{});
    const dangling = try Io.Dir.path.join(gpa, &.{ root, "docs", "dangling.md" });
    defer gpa.free(dangling);
    try ts.symLink(io, "../../outside/not-yet.md", dangling, .{});

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Every file-taking write tool refuses the escaping link before `edt` ever opens it.
    const outs = [_]mcp.Outcome{
        edtApplyHandler(.{}, gpa, io, arena, .{ .root = root, .edits = &.{.{ .file = "docs/x.md", .find = "ours", .replace = "PWNED", .count = 1 }} }, undefined),
        runSimple(io, arena, root, "docs/x.md", null, "ours", null, "PWNED", 1, false, .replace),
        runSimple(io, arena, root, "docs/x.md", null, null, null, "PWNED", null, false, .append),
        edtConflictResolveHandler(.{}, gpa, io, arena, .{ .root = root, .file = "docs/x.md", .hunk = 0, .keep = .head }, undefined),
    };
    for (outs) |out| {
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.text, "leaves root") != null);
    }
    // A dangling link is refused too: writing through it would create its target wherever it points.
    {
        const out = runSimple(io, arena, root, "docs/dangling.md", null, null, null, "PWNED", null, false, .append);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.text, "does not exist") != null);
    }
    // A glob never matches a symlink, so `**/*.md` reaches only the regular file real.md.
    {
        const out = runSimple(io, arena, root, null, "**/*.md", "o", null, "0", 2, false, .replace);
        try testing.expect(!out.is_error);
    }
    const victim_now = try Io.Dir.cwd().readFileAlloc(io, victim, gpa, .limited(4096));
    defer gpa.free(victim_now);
    try testing.expectEqualStrings(victim_body, victim_now);
    try testing.expect(!try existsNoFollowAbs(io, base, "outside/not-yet.md"));

    // Paired positive: a link whose real path stays inside root still edits (its target).
    {
        const out = runSimple(io, arena, root, "docs/in.md", null, "w0rld", null, "there", 1, false, .replace);
        try testing.expect(!out.is_error);
        const content = try tmp.dir.readFileAlloc(io, "root/real.md", gpa, .limited(4096));
        defer gpa.free(content);
        try testing.expectEqualStrings("hell0 there", content);
    }
}

fn existsNoFollowAbs(io: Io, base: []const u8, rel: []const u8) !bool {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const p = try std.mem.print(&buf, "{s}/{s}", .{ base, rel });
    _ = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

test "edt_tools: a glob with a '..' segment (either separator on Windows) or an absolute glob is refused, and a relative root is RootNotAbsolute" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });

    const sep = Io.Dir.path.sep_str;
    const abs_glob = if (ts.is_windows) "C:\\Windows\\*.ini" else "/etc/*.conf";
    for ([_]struct { glob: []const u8, says: []const u8 }{
        .{ .glob = "../*.txt", .says = ".." },
        .{ .glob = "sub/../../*.txt", .says = ".." },
        .{ .glob = ".." ++ sep ++ "*.txt", .says = ".." },
        .{ .glob = "sub" ++ sep ++ ".." ++ sep ++ ".." ++ sep ++ "*.txt", .says = ".." },
        .{ .glob = abs_glob, .says = "absolute" },
        // `\` separates a glob's segments on every platform, so these are `..` on Linux too.
        .{ .glob = "..\\x\\*.md", .says = ".." },
        .{ .glob = "sub\\..\\..\\*.md", .says = ".." },
    }) |c| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler(.{}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .glob = c.glob, .find = "hello", .replace = "bye", .count = 1 }} }, undefined);
        try testing.expect(out.is_error);
        if (std.mem.find(u8, out.text, c.says) == null) {
            std.debug.print("glob '{s}' refused with: {s}\n", .{ c.glob, out.text });
            return error.TestUnexpectedResult;
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const out = edtApplyHandler(.{}, gpa, io, arena_state.allocator(), .{ .root = "rel/dir", .edits = &.{.{ .file = "a.txt", .find = "hello", .replace = "bye", .count = 1 }} }, undefined);
    try testing.expect(out.is_error);
    try testing.expect(std.mem.find(u8, out.text, "RootNotAbsolute") != null);
}

test "edt_tools: root rule refuses an absolute file and a '..' segment; a clean call under testing.tmpDir applies" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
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
        const out = edtApplyHandler(.{}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "/etc/passwd", .find = "x", .replace = "y", .count = 1 }} }, undefined);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.text, "absolute") != null);
    }
    // A '..' segment is refused.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler(.{}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "../escape.txt", .find = "x", .replace = "y", .count = 1 }} }, undefined);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.text, "..") != null);
    }
    // A clean edit applies for real.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler(.{}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "a.txt", .find = "world", .replace = "there", .count = 1 }} }, undefined);
        try testing.expect(!out.is_error);
        const content = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(4096));
        defer gpa.free(content);
        try testing.expectEqualStrings("hello there", content);
    }
    // A count mismatch refuses and writes nothing.
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const out = edtApplyHandler(.{}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "a.txt", .find = "nonexistent", .replace = "y", .count = 1 }} }, undefined);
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
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "before\n<<<<<<< HEAD\nours\n=======\ntheirs\n>>>>>>> branch\nafter\n" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list_out = edtConflictListHandler(.{}, gpa, io, arena, .{ .root = root, .file = "c.txt" }, undefined);
    try testing.expect(!list_out.is_error);
    try testing.expect(std.mem.find(u8, list_out.text, "\"hunks\"") != null);

    // Wrong count assertion is refused.
    const mismatch = edtConflictListHandler(.{}, gpa, io, arena, .{ .root = root, .file = "c.txt", .count = 2 }, undefined);
    try testing.expect(mismatch.is_error);

    const resolve_out = edtConflictResolveHandler(.{}, gpa, io, arena, .{ .root = root, .file = "c.txt", .hunk = 0, .keep = .head }, undefined);
    try testing.expect(!resolve_out.is_error);
    const content = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(content);
    try testing.expectEqualStrings("before\nours\nafter\n", content);
}

test "01M2JST7B: a Latin-1 conflict preview and a Latin-1 glob-expanded file name are lossy JSON strings; UTF-8 ones are not; a preview never ends in half a character" {
    // POSIX-only: needs a glob-expanded file name that is not valid Unicode, which NTFS
    // refuses.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Hunk 0 is Latin-1; hunk 1 is UTF-8 and long enough that the 72-byte teaser cuts it, with the
    // cut landing inside a euro sign.
    const long_side = &(@as([67]u8, @splat('x')) ++ "\xe2\x82\xac".* ++ @as([10]u8, @splat('y')));
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "<<<<<<< HEAD\ncaf\xe9\n=======\ntheirs\n>>>>>>> b\nmid\n<<<<<<< HEAD\n" ++ long_side ++ "\n=======\ncaf\xc3\xa9\n>>>>>>> b\n" });
    const list = try std.json.parseFromSliceLeaky(std.json.Value, arena, edtConflictListHandler(.{}, gpa, io, arena, .{ .root = root, .file = "c.txt" }, undefined).text, .{});
    const hunks = list.object.get("hunks").?.array.items;
    // (A preview collapses each newline run to one space, so a one-line side ends in a space.)
    try testing.expectEqualStrings("caf\u{FFFD} ", hunks[0].object.get("head_preview").?.string);
    try testing.expect(hunks[0].object.get("lossy").?.bool);
    try testing.expectEqualStrings(&(@as([67]u8, @splat('x')) ++ "...".*), hunks[1].object.get("head_preview").?.string);
    try testing.expectEqualStrings("caf\xc3\xa9 ", hunks[1].object.get("incoming_preview").?.string);
    try testing.expect(!hunks[1].object.get("lossy").?.bool);

    try tmp.dir.writeFile(io, .{ .sub_path = "lat\xe9.md", .data = "old\n" });
    const latin = try std.json.parseFromSliceLeaky(std.json.Value, arena, runSimple(io, arena, root, null, "*.md", "old", null, "new", 1, true, .replace).text, .{});
    try testing.expectEqualStrings("lat\u{FFFD}.md", latin.object.get("outcomes").?.array.items[0].object.get("file").?.string);
    try testing.expect(latin.object.get("lossy").?.bool);
    try tmp.dir.deleteFile(io, "lat\xe9.md");

    try tmp.dir.writeFile(io, .{ .sub_path = "caf\xc3\xa9.md", .data = "old\n" });
    const utf8 = try std.json.parseFromSliceLeaky(std.json.Value, arena, runSimple(io, arena, root, null, "*.md", "old", null, "new", 1, true, .replace).text, .{});
    try testing.expectEqualStrings("caf\xc3\xa9.md", utf8.object.get("outcomes").?.array.items[0].object.get("file").?.string);
    try testing.expect(!utf8.object.get("lossy").?.bool);
}

test "edt_replace: a count-mismatch refusal carries the sites (line, col, previews)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo\n  foo\n" });
    const out = runSimple(io, arena, root, "a.txt", null, "foo", null, "bar", 1, false, .replace);
    try testing.expect(out.is_error);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.text, .{});
    const o = v.object.get("outcomes").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 2), o.get("matches").?.integer);
    const sites = o.get("sites").?.array.items;
    try testing.expectEqual(@as(usize, 2), sites.len);
    try testing.expectEqual(@as(i64, 2), sites[1].object.get("line").?.integer);
    try testing.expectEqual(@as(i64, 3), sites[1].object.get("col").?.integer);
    try testing.expectEqualStrings("foo", sites[1].object.get("before").?.string);
    try testing.expectEqualStrings("bar", sites[1].object.get("after").?.string);
    try testing.expectEqual(@as(i64, 0), o.get("sites_truncated").?.integer);
}

test "edt_conflict_resolve keep text: writes the given text, refuses `to` with another keep and text without `to`" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "a\n<<<<<<< HEAD\nh\n=======\ni\n>>>>>>> b\nz\n" });
    const bad_to = edtConflictResolveHandler(.{}, gpa, io, arena, .{ .root = root, .file = "c.txt", .hunk = 0, .keep = .head, .to = "x" }, undefined);
    try testing.expect(bad_to.is_error);
    try testing.expect(std.mem.find(u8, bad_to.text, "ArgNotApplicable") != null);
    const no_to = edtConflictResolveHandler(.{}, gpa, io, arena, .{ .root = root, .file = "c.txt", .hunk = 0, .keep = .text }, undefined);
    try testing.expect(no_to.is_error);
    const ok = edtConflictResolveHandler(.{}, gpa, io, arena, .{ .root = root, .file = "c.txt", .hunk = 0, .keep = .text, .to = "h+i\n" }, undefined);
    try testing.expect(!ok.is_error);
    const got = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(got);
    try testing.expectEqualStrings("a\nh+i\nz\n", got);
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
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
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

test "edt_tools: a LONE legacy .edt-exclude.json is NOT honoured -- the hard cutover (01M2JMMNH)" {
    // NOTE on `count`: per `edit.zig`'s own doc comment, a glob edit's `count` is asserted PER FILE
    // matched, never as a total-files-matched count -- both fixture files carry exactly one "old"
    // each, so `count: 1` always SUCCEEDS regardless of how many files the glob actually reaches.
    // Whether a file was reached at all is checked directly, by its CONTENT after the call --
    // "old" unchanged means the walk never reached it; "new" means it did.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);
    try writeExcludeFixture(io, &tmp);
    // ONLY the legacy file exists, naming the exact filename edt's own pre-unification format used
    // (".edt-exclude.json") -- never read again by either the CLI or these MCP tools post-cutover.
    try tmp.dir.writeFile(io, .{ .sub_path = ".edt-exclude.json", .data = "{\"exclude\":[\"excluded_dir\"]}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const out = runSimple(io, arena_state.allocator(), root, null, "**/*.zig", "old", null, "new", 1, false, .replace);
    try testing.expect(!out.is_error);

    const kept = try tmp.dir.readFileAlloc(io, "keep/a.zig", gpa, .limited(64));
    defer gpa.free(kept);
    try testing.expectEqualStrings("new", kept);
    // The legacy file's exclusion did NOT apply: both files were reached, proving the cutover --
    // pre-cutover this same fixture left `excluded_dir/b.zig` at "old" (never walked).
    const formerly_excluded = try tmp.dir.readFileAlloc(io, "excluded_dir/b.zig", gpa, .limited(64));
    defer gpa.free(formerly_excluded);
    try testing.expectEqualStrings("new", formerly_excluded);
}

test "edt_tools: a malformed .workbench.json refuses the call, naming the file and the offending key" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });
    // `edt.exclude` must be an array of strings; a number is a wrong-shaped value, refused by
    // `config.loadProjectConfig` naming the dotted key "edt.exclude".
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"edt\":{\"exclude\":5}}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const out = edtApplyHandler(.{}, gpa, io, arena_state.allocator(), .{ .root = root, .edits = &.{.{ .file = "a.txt", .find = "hello", .replace = "hi", .count = 1 }} }, undefined);
    try testing.expect(out.is_error);
    try testing.expect(std.mem.find(u8, out.text, ".workbench.json") != null);
    try testing.expect(std.mem.find(u8, out.text, "edt.exclude") != null);
    // The file was never touched.
    const content = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(64));
    defer gpa.free(content);
    try testing.expectEqualStrings("hello", content);
}
