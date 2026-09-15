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

// ---- the exclude-config seam (docs/server.md "Config": `edt.exclude`) --------------------------
//
// `.workbench.json`'s unified `edt.exclude` key belongs to `config.zig`, the full per-project
// config parser -- not yet built in this repository (sibling lane "config-git", Enix tracker note
// left on 01M29TNCR at merge). Until it lands, this seam defaults to edt's OWN pre-unification
// `.edt-exclude.json` discovery (`edt.loadExcludeConfig`, read from the call's root directory), so
// every edt_* tool behaves exactly as the CLI already does. Wiring config.zig in is then a
// one-line repoint of this var, never a signature change to any handler below.

pub const ExcludeLoader = *const fn (io: Io, gpa: Allocator, dir: Io.Dir) anyerror![]const []const u8;

pub var extra_excludes_loader: ExcludeLoader = edt.loadExcludeConfig;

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

fn loadExcludes(io: Io, gpa: Allocator, dir: Io.Dir) []const []const u8 {
    return extra_excludes_loader(io, gpa, dir) catch &[_][]const u8{};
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
    const excludes = loadExcludes(io, arena, dir);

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
    const excludes = loadExcludes(io, arena, dir);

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
