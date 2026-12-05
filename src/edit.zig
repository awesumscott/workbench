//! edt's verb logic, as an importable module -- the bulk edits `Edit` structurally cannot do
//! (docs/design.md, tracker 01M0ZT0WJ). `main.zig` is a thin CLI shell over this
//! file: argv parsing, calling into the functions below, and rendering their typed results/errors as
//! today's stdout/stderr text and exit codes. This split exists FOR a consumer that is not the CLI --
//! the cross-project core MCP server (01M2G69M9) -- so every verb here takes typed inputs and returns
//! a typed result or a typed error with enough detail to render a message; nothing in this file prints
//! or calls `std.process.exit`.
//!
//! SCOPE, deliberately narrow: multi-file, regex-driven and programmatic edits, plus per-hunk merge
//! conflict resolution. It is NOT for single-site edits -- the harness's own `Edit` does those with no
//! shell, no quoting and no heredoc, and 543 of the 721 measured shell-routed edits were exactly that
//! shape. Building a CLI for them would institutionalise the detour instead of removing it.
//!
//! TRANSPORT RULING (docs/design.md): only a file, or an fd the shell did not populate from text, gets
//! bytes past the shell untouched. So: single-line args for the simple verbs, a JSON plan for the
//! compound case, and NO heredoc path at all. The simple verbs desugar to a one-edit plan so there is
//! exactly one execution path.
//!
//! STRICTNESS IS THE PRODUCT. A permissive bulk editor is MORE dangerous than the inline Python it
//! replaces, because it will be trusted more. An anchor matching a number of times other than `count`
//! is a refusal, never a guess -- that is precisely what `str.replace` gets wrong in both directions
//! (silently rewriting every occurrence, or silently doing nothing). The extraction into this module
//! changes NOTHING about that contract: `apply`/`simpleEdit` below run the exact same
//! validate-before-write path `main.zig` used to run inline.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const rx = @import("rx.zig");

pub const Op = enum { replace, insert_after, insert_before, delete, append, regex, replace_between };

/// One edit against one file (or, with `glob` set, against every file the glob discovers -- see
/// `glob`'s doc comment). `count` is the REQUIRED number of matches: the run fails unless the anchor
/// matches exactly this many times. Default 1. `count = 0` is not "any" -- it is a genuine assertion
/// that the anchor is absent, which makes an idempotence check expressible.
pub const Edit = struct {
    /// Target file. Exactly one of `file` / `glob` is set on the plan JSON an agent writes; `glob`
    /// is expanded into one concrete `Edit` per matched file (with `file` filled in and `glob`
    /// cleared) BEFORE validation runs -- see `glob`'s doc comment for why that makes `count`
    /// per-file automatically, with no separate code path.
    file: []const u8 = "",
    /// A file-discovery glob in place of a literal `file` (docs/design.md's
    /// `--glob`). Supports `*` within one path segment and `**` matching zero or more whole
    /// segments (so it crosses directories); no `?`, no classes, no brace expansion -- the same
    /// evidence-minimal-subset stance as the regex op. RULING: `count` is enforced PER FILE, not
    /// aggregated. Expansion turns one glob-edit into N ordinary file-edits sharing the same
    /// op/find/until/replace/count, and the EXISTING whole-plan atomicity (one edit's count wrong
    /// fails everything, nothing written) then makes per-file strictness fall out for free -- an
    /// aggregate count would let a zero-match file hide behind a two-match file, which is exactly
    /// the silent-wrong `count` exists to prevent. A glob matching zero files is itself a refusal
    /// (the "silently doing nothing" failure class), never a silent no-op.
    glob: []const u8 = "",
    op: Op = .replace,
    /// Literal anchor text, or a pattern when `op == .regex`, or the START anchor when
    /// `op == .replace_between`. Ignored by `.append`.
    find: []const u8 = "",
    /// The END anchor, used only when `op == .replace_between` (docs/design.md's
    /// `replace_between`). RULING: the end anchor is searched FORWARD FROM the start anchor and
    /// paired with the NEAREST following match -- nesting-naive, not "first start .. last end". The
    /// rejected shape silently swallows everything between two regions as if it were one, which is
    /// exactly the over-broad rewrite this tool exists to refuse; see `regionsOf`'s doc comment.
    until: []const u8 = "",
    /// Replacement / inserted / appended text. Empty for `.delete`. For `op == .replace_between`
    /// this replaces ONLY the interior between the two anchors -- both anchors themselves are left
    /// byte-identical in the output, so a caller can chain regions (the end anchor of one region can
    /// be the start anchor text of the next).
    replace: []const u8 = "",
    count: usize = 1,
};

pub const Plan = struct { edits: []const Edit };

pub const Outcome = struct {
    file: []const u8,
    matches: usize,
    required: usize,
    ok: bool,
    note: []const u8 = "",
};

/// Count non-overlapping occurrences. An empty needle matches nothing: the alternative (matching at
/// every position) would make a typo'd plan silently rewrite the file at every byte boundary, which
/// is the exact class of silent-wrong this tool exists to refuse.
pub fn countOccurrences(hay: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.findPos(u8, hay, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// How many times this edit's anchor matches `src`. `.append` has no anchor, so its count is
/// definitionally 1. `.replace_between`'s count is the number of (start, end) REGIONS `regionsOf`
/// finds, not a byte-anchor count.
/// `re` is the edit's compiled pattern, required (and used) only for `.regex`: `validate` compiles
/// each regex once and hands it to both this and `applyToBuf`.
fn matchCount(gpa: Allocator, src: []const u8, e: Edit, re: ?rx.Regex) !usize {
    return switch (e.op) {
        .append => 1,
        .regex => try rx.count(re.?, src),
        .replace_between => blk: {
            var regions = try regionsOf(gpa, src, e.find, e.until);
            defer regions.deinit(gpa);
            break :blk regions.items.len;
        },
        else => countOccurrences(src, e.find),
    };
}

// ---- replace_between: paired-anchor regions ------------------------------------------------------

const Region = struct { start: usize, s_end: usize, e_start: usize, e_end: usize };

/// Every (start, end) region of `find .. until` in `src`, RULED nesting-naive: scan left to right,
/// pair each `find` match with the NEAREST following `until` match, then resume scanning immediately
/// after that `until` for the next region.
///
/// This is the deliberate alternative to "first `find` .. LAST `until`", which was rejected because
/// it silently treats N separate regions as one giant region spanning everything between the first
/// start and the last end -- swallowing the content BETWEEN regions, which is exactly the over-broad
/// silent rewrite this whole tool exists to refuse. Nesting-naive means a `find` match that falls
/// INSIDE an already-open region is not treated as a separate region -- this op serves the corpus's
/// "scan lines, rewrite the block between two headings" shape, not bracket-matching, and a state
/// machine for the latter is deliberately out of scope (docs/design.md "Not built, and why").
///
/// A `find` match with no `until` anywhere after it is simply not counted -- that surfaces as an
/// ordinary `count` mismatch (a REFUSAL) rather than a distinct error, the same policy as every other
/// anchor in this file. An empty `find` or `until` matches nothing, same policy as `countOccurrences`.
fn regionsOf(gpa: Allocator, src: []const u8, find: []const u8, until: []const u8) !std.ArrayList(Region) {
    var out: std.ArrayList(Region) = .empty;
    errdefer out.deinit(gpa);
    if (find.len == 0 or until.len == 0) return out;
    var i: usize = 0;
    while (std.mem.findPos(u8, src, i, find)) |s| {
        const s_end = s + find.len;
        const e_start = std.mem.findPos(u8, src, s_end, until) orelse break;
        const e_end = e_start + until.len;
        try out.append(gpa, .{ .start = s, .s_end = s_end, .e_start = e_start, .e_end = e_end });
        i = e_end;
    }
    return out;
}

/// Apply one edit to `src`, returning freshly-allocated content. Caller frees. Assumes the count has
/// ALREADY been verified against `src` specifically -- `validate` calls this only once its own
/// `matchCount` check on the SAME buffer it is about to fold has already passed. Nothing this
/// buffer feeds ever reaches disk until the whole plan has validated (a failed run leaves the tree
/// byte-identical) -- see `validate`'s doc comment for how N edits on the SAME file chain through
/// this function in sequence rather than each reading a stale on-disk snapshot.
fn applyToBuf(gpa: Allocator, src: []const u8, e: Edit, re: ?rx.Regex) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (e.op == .append) {
        try out.appendSlice(gpa, src);
        try out.appendSlice(gpa, e.replace);
        return out.toOwnedSlice(gpa);
    }
    if (e.op == .replace_between) {
        var regions = try regionsOf(gpa, src, e.find, e.until);
        defer regions.deinit(gpa);
        var i: usize = 0;
        for (regions.items) |r| {
            // Both anchors are copied through byte-identical; only the interior is replaced.
            try out.appendSlice(gpa, src[i..r.s_end]);
            try out.appendSlice(gpa, e.replace);
            try out.appendSlice(gpa, src[r.e_start..r.e_end]);
            i = r.e_end;
        }
        try out.appendSlice(gpa, src[i..]);
        return out.toOwnedSlice(gpa);
    }
    if (e.op == .regex) {
        var budget: rx.Budget = .{};
        var i: usize = 0;
        while (i <= src.len) {
            const m = (try rx.findWithin(re.?, src, i, &budget)) orelse break;
            try out.appendSlice(gpa, src[i..m.start]);
            try out.appendSlice(gpa, e.replace);
            if (m.end > m.start) {
                i = m.end;
            } else {
                if (m.start < src.len) try out.append(gpa, src[m.start]);
                i = m.start + 1;
            }
        }
        if (i <= src.len) try out.appendSlice(gpa, src[i..]);
        return out.toOwnedSlice(gpa);
    }

    var i: usize = 0;
    while (std.mem.findPos(u8, src, i, e.find)) |at| {
        try out.appendSlice(gpa, src[i..at]);
        switch (e.op) {
            .replace => try out.appendSlice(gpa, e.replace),
            .delete => {},
            .insert_after => {
                try out.appendSlice(gpa, e.find);
                try out.appendSlice(gpa, e.replace);
            },
            .insert_before => {
                try out.appendSlice(gpa, e.replace);
                try out.appendSlice(gpa, e.find);
            },
            .append, .regex, .replace_between => unreachable, // handled above
        }
        i = at + e.find.len;
    }
    try out.appendSlice(gpa, src[i..]);
    return out.toOwnedSlice(gpa);
}

/// One file's content, as folded from every edit in the plan that targeted it. Returned by
/// `validate` (see `ValidateResult`); the caller frees `.data`.
pub const FileResult = struct { file: []const u8, data: []u8 };

pub const ValidateResult = struct {
    ok: bool,
    /// Final content for every distinct file the plan touched, one entry per file, in first-seen
    /// order. Only meaningful -- and the only thing `apply` ever writes to disk -- when `ok`. The
    /// caller frees each `.data` and then `files.deinit(gpa)`.
    files: std.ArrayList(FileResult),
};

/// The refusal note for a pattern-level failure, or null for anything else (OutOfMemory, I/O), which
/// must propagate rather than be dressed up as a bad pattern.
fn patternNote(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.UnsupportedPattern => "pattern uses groups/alternation/{m,n}/backreferences/unknown escapes -- unsupported, refused not guessed",
        error.BadPattern => "malformed pattern",
        error.TooComplex => "pattern too complex for this input (search step budget exhausted) -- refused",
        else => null,
    };
}

/// Validate EVERY edit's anchor count, folding each into a PER-FILE in-memory buffer chained in
/// plan order, before any file is written. This is the whole safety story, now including N edits
/// against the SAME file: a plan wrong in its sixth edit never half-applies its first five, AND a
/// second edit that targets a file an earlier edit already touched -- a literal duplicate `file` in
/// the plan, or two `--glob`s whose matched sets overlap -- is asserted against what the EARLIER
/// edit actually produced, never against a stale independent read of the same on-disk snapshot.
///
/// 01M125V5V: the old shape read every edit's file fresh from disk during validation, and applied
/// each edit in a LATER separate pass that re-read from disk again. Two edits on the same file both
/// validated against the identical original content, so a plan asserting count:1 twice (e.g. "foo"
/// -> "bar", then "bar" -> "baz") passed validation on BOTH edits against the untouched file and
/// then silently rewrote every "bar" -- not just the one the second edit's count asserted -- because
/// the apply pass's read of edit 2 saw edit 1's own output already on disk.
///
/// The fix makes same-file chaining a well-defined, SUPPORTED feature rather than merely "does not
/// corrupt": edit 2's `count` is checked against edit 1's OUTPUT, so an agent can legitimately
/// insert a marker in one edit and act relative to it in the next, within one atomic plan, and a
/// count that is only correct against the STALE original (the concrete 01M125V5V failure) is now a
/// clean whole-plan refusal instead of a half-apply.
fn validate(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) !ValidateResult {
    std.debug.assert(out.len >= plan.edits.len);
    var bufs: std.array_hash_map.String([]u8) = .empty;
    defer bufs.deinit(gpa);
    errdefer for (bufs.values()) |v| gpa.free(v);
    var all_ok = true;

    for (plan.edits, 0..) |e, idx| {
        const cur: []const u8 = bufs.get(e.file) orelse got: {
            const loaded = dir.readFileAlloc(io, e.file, gpa, .limited(64 << 20)) catch |err| {
                if (err == error.FileNotFound) {
                    out[idx] = .{ .file = e.file, .matches = 0, .required = e.count, .ok = false, .note = "file not found" };
                    all_ok = false;
                    continue;
                }
                return err;
            };
            try bufs.put(gpa, e.file, loaded);
            break :got loaded;
        };
        // A regex is compiled once per edit and shared by the count and the rewrite below.
        var re: ?rx.Regex = null;
        defer if (re) |*r| r.deinit(gpa);
        const refusal: ?[]const u8 = refuse: {
            if (e.op == .regex) {
                re = rx.compile(gpa, e.find) catch |err| break :refuse patternNote(err) orelse return err;
            }
            break :refuse null;
        };
        if (refusal) |note| {
            out[idx] = .{ .file = e.file, .matches = 0, .required = e.count, .ok = false, .note = note };
            all_ok = false;
            continue;
        }
        const n = matchCount(gpa, cur, e, re) catch |err| {
            out[idx] = .{ .file = e.file, .matches = 0, .required = e.count, .ok = false, .note = patternNote(err) orelse return err };
            all_ok = false;
            continue;
        };
        const ok = (n == e.count);
        out[idx] = .{ .file = e.file, .matches = n, .required = e.count, .ok = ok };
        if (!ok) {
            all_ok = false;
            continue; // a non-matching edit never folds in; this file's buffer is left as-is
        }
        const next = try applyToBuf(gpa, cur, e, re);
        gpa.free(cur);
        try bufs.put(gpa, e.file, next);
    }

    var files: std.ArrayList(FileResult) = .empty;
    errdefer files.deinit(gpa);
    for (bufs.keys(), bufs.values()) |k, v| {
        try files.append(gpa, .{ .file = k, .data = v });
    }
    return .{ .ok = all_ok, .files = files };
}

// ---- structured entry points (the MCP-shaped surface: typed in, typed out, no printing/exit) ------

/// An edit's (or a simple verb's) target: exactly one of `file`/`glob`. Making this a tagged union
/// rather than two optional fields moves "exactly one of file/glob" from a runtime check duplicated
/// at every call site into something `resolveTarget` establishes once.
pub const Target = union(enum) { file: []const u8, glob: []const u8 };

/// Shared by `apply` (one per JSON edit) and `simpleEdit`/`resolveTarget` (one per CLI-sugar call):
/// neither half of a target was given, or both were.
pub const EditTargetError = error{
    MissingTarget,
    BothTargets,
};

/// Resolve a simple verb's `--file`/`--glob` pair (or a future structured caller's `file`/`glob`
/// fields) into exactly one `Target`. The CLI's "mutually exclusive" / "one is required" messages
/// are rendered from these two errors, not reimplemented per verb.
pub fn resolveTarget(file: ?[]const u8, glob: ?[]const u8) EditTargetError!Target {
    if (file != null and glob != null) return error.BothTargets;
    if (file) |f| return .{ .file = f };
    if (glob) |g| return .{ .glob = g };
    return error.MissingTarget;
}

pub const ApplyError = error{
    /// The plan has no edits at all.
    NoEdits,
} || EditTargetError;

pub const ApplyOptions = struct {
    dry_run: bool = false,
    /// Project-specific glob-exclude patterns, unioned with `default_excluded_dirs` for every
    /// `--glob` edit in this call -- ordinarily `.workbench.json`'s `edt.exclude`, discovered and
    /// rebased by the caller (`config.zig`'s `findWorkTreeTop`/`loadProjectConfig`/
    /// `rebaseExcludesForRoot`; this module does no config discovery of its own). Empty (the
    /// default) means "no project config", not "no excludes": `default_excluded_dirs` always applies.
    extra_excludes: []const []const u8 = &.{},
};

/// A glob pattern (from the ORIGINAL, unexpanded plan) that matched zero files -- its own refusal,
/// never a silent no-op (see `Edit.glob`'s doc comment).
pub const EmptyGlob = struct { pattern: []const u8 };

pub const ApplyResult = struct {
    /// True iff every edit (after glob expansion) validated AND no glob matched zero files. When
    /// false, `files_written` is empty and nothing was written to disk.
    ok: bool,
    /// True iff `ApplyOptions.dry_run` was set. `ok` may still be true under a dry run, meaning the
    /// plan WOULD have applied cleanly -- but nothing was written either way.
    dry_run: bool,
    /// One entry per edit after glob expansion (never one per unexpanded glob-edit). Empty when the
    /// plan expanded to zero edits (every edit was an empty glob).
    outcomes: []const Outcome,
    /// Glob patterns that matched zero files.
    empty_globs: []const EmptyGlob,
    /// Paths actually written to disk, in the order `validate` folded them. Empty whenever `!ok` or
    /// `dry_run` -- this list is the ONLY thing that ever touched the filesystem for this call.
    files_written: []const []const u8,
    /// A file name a glob expanded to, or a note, was not valid UTF-8 and has U+FFFD in place of each
    /// invalid sequence -- set by the MCP front end's `mcp.jsonText`, never by this module.
    lossy: bool = false,
};

/// Apply a plan atomically: expand every `glob` edit, validate every edit's anchor count (chaining
/// same-file edits against each other's output -- see `validate`'s doc comment), and write each
/// distinct file's final content exactly once, but ONLY if every edit validated and no glob matched
/// zero files. This is the same validate-before-write path `main.zig`'s `main` used to run inline;
/// moving it here changes nothing about WHEN a byte reaches disk, only that the caller now gets a
/// typed `ApplyResult` instead of stdout text and an exit code.
///
/// Caller-allocator note: this function frees exactly the intermediate memory it can PROVE nothing
/// downstream still needs (validated file buffers once written or discarded, the glob-expansion
/// ArrayList spines) -- everything reachable from the returned `ApplyResult` (outcome/empty-glob
/// entries, and every file path in `files_written`, some of which are `globFiles`-allocated strings)
/// is left for the caller. `main.zig` never frees these explicitly because it runs `gpa` as a
/// per-invocation arena; a caller that is NOT a short-lived CLI process (a long-running MCP server)
/// must pick its own allocation strategy for each call -- an arena scoped to the call is the natural
/// fit, matching the CLI, but that choice belongs to 01M2G69M9, not to this module.
pub fn apply(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, opts: ApplyOptions) !ApplyResult {
    if (plan.edits.len == 0) return error.NoEdits;
    for (plan.edits) |e| {
        if (e.file.len != 0 and e.glob.len != 0) return error.BothTargets;
        if (e.file.len == 0 and e.glob.len == 0) return error.MissingTarget;
    }

    // Glob expansion runs BEFORE validation: every glob-edit becomes N ordinary file-edits, so
    // validate()/applyToBuf() need no glob-awareness and per-file `count` strictness + whole-plan
    // atomicity fall out of the existing one-edit-per-file machinery unchanged.
    var expansion = try expandGlobs(io, gpa, dir, plan, opts.extra_excludes);
    // Only the ArrayList SPINES are freed here, never the strings the `Edit`s/patterns point to:
    // a glob-matched `.file` is `globFiles`-allocated and stays referenced from `outcomes`/
    // `files_written` in the result below, so freeing the string itself would leave those dangling.
    defer expansion.edits.deinit(gpa);
    defer expansion.empty.deinit(gpa);
    const expanded: Plan = .{ .edits = expansion.edits.items };

    var empty_globs: std.ArrayList(EmptyGlob) = .empty;
    for (expansion.empty.items) |pat| try empty_globs.append(gpa, .{ .pattern = pat });

    var outcomes: []Outcome = &.{};
    var vres: ValidateResult = .{ .ok = true, .files = .empty };
    if (expanded.edits.len != 0) {
        outcomes = try gpa.alloc(Outcome, expanded.edits.len);
        vres = try validate(io, gpa, dir, expanded, outcomes);
    }
    const all_ok = expansion.empty.items.len == 0 and vres.ok;

    if (!all_ok or opts.dry_run) {
        // Refused, or a dry run that WOULD have applied cleanly -- either way nothing is written,
        // so the validated-but-unused per-file buffers are freed here rather than handed back.
        for (vres.files.items) |fr| gpa.free(fr.data);
        vres.files.deinit(gpa);
        return .{
            .ok = all_ok,
            .dry_run = opts.dry_run,
            .outcomes = outcomes,
            .empty_globs = try empty_globs.toOwnedSlice(gpa),
            .files_written = &.{},
        };
    }

    // ONE write per distinct FILE (not per edit): `vres.files` already holds each file's content
    // with every edit that targeted it folded in, in order, by `validate` -- there is no separate
    // read-modify-write pass here to re-diverge from what was validated (01M125V5V). The content is
    // freed right after the write; `ApplyResult` only ever needs the PATH, not the bytes.
    var written: std.ArrayList([]const u8) = .empty;
    for (vres.files.items) |fr| {
        try dir.writeFile(io, .{ .sub_path = fr.file, .data = fr.data });
        gpa.free(fr.data);
        try written.append(gpa, fr.file);
    }
    vres.files.deinit(gpa);
    return .{
        .ok = true,
        .dry_run = false,
        .outcomes = outcomes,
        .empty_globs = try empty_globs.toOwnedSlice(gpa),
        .files_written = try written.toOwnedSlice(gpa),
    };
}

/// The ops the CLI's simple verbs (as opposed to `apply --plan`) support -- `insert_after`,
/// `insert_before` and `delete` are JSON-plan-only, unchanged from before the split.
pub const SimpleOp = enum { replace, regex, append, replace_between };

pub const SimpleEditArgs = struct {
    op: SimpleOp,
    file: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    /// Ignored for `.append`. `null` means "not given at all" -- distinct from `""` (given but
    /// empty), which is NOT a `MissingFind` refusal, matching the pre-split CLI's own null-check
    /// (an empty `--find ""` falls through to the ordinary anchor-count refusal instead).
    find: ?[]const u8 = null,
    /// Only meaningful for `.replace_between`; same null-vs-empty distinction as `find`.
    until: ?[]const u8 = null,
    replace: []const u8 = "",
    /// Defaults to 1, same as `Edit.count`; `.append` always counts as 1 regardless of what is
    /// passed here (there is no anchor to assert a count against).
    count: ?usize = null,
    dry_run: bool = false,
    /// See `ApplyOptions.extra_excludes` -- threaded through to the `apply` call this desugars into.
    extra_excludes: []const []const u8 = &.{},
};

pub const SimpleEditError = error{
    /// `op != .append` and `find` was not given at all.
    MissingFind,
    /// `op == .replace_between` and `until` was not given at all.
    MissingUntil,
} || EditTargetError || ApplyError;

/// Sugar for a one-edit `apply` plan -- the desugaring the CLI's `replace`/`regex`/`append`/
/// `replace_between` verbs already did before the split, now reusable by any typed caller. It
/// desugars into the exact same `apply` path, so it cannot be used to skip validation.
pub fn simpleEdit(io: Io, gpa: Allocator, dir: Io.Dir, args: SimpleEditArgs) !ApplyResult {
    const target = try resolveTarget(args.file, args.glob);
    if (args.op != .append and args.find == null) return error.MissingFind;
    if (args.op == .replace_between and args.until == null) return error.MissingUntil;

    var edit: Edit = .{
        .op = switch (args.op) {
            .replace => .replace,
            .regex => .regex,
            .append => .append,
            .replace_between => .replace_between,
        },
        .find = args.find orelse "",
        .until = args.until orelse "",
        .replace = args.replace,
        .count = if (args.op == .append) 1 else (args.count orelse 1),
    };
    switch (target) {
        .file => |f| edit.file = f,
        .glob => |g| edit.glob = g,
    }
    const one = [_]Edit{edit};
    return apply(io, gpa, dir, .{ .edits = &one }, .{ .dry_run = args.dry_run, .extra_excludes = args.extra_excludes });
}

// ---- merge-conflict hunks -----------------------------------------------------------------------

pub const Hunk = struct {
    start: usize,
    mid: usize,
    tail: usize,
    end: usize,
    head_from: usize,
    head_to: usize,
    /// Start of the diff3/zdiff3 `|||||||` base marker line, when the conflict carries one. The base
    /// section runs from the line after it to `mid`; no verb ever writes it (`head_to` ends at it).
    base: ?usize,
    inc_from: usize,
    inc_to: usize,
};

pub const ConflictError = error{ Unbalanced, Nested };

fn lineEnd(s: []const u8, from: usize) usize {
    const nl = std.mem.findScalarPos(u8, s, from, '\n') orelse return s.len;
    return nl + 1;
}

/// The line starting at `at`, without its `\n` (and a `\r` before it).
fn lineAt(s: []const u8, at: usize) []const u8 {
    var l = s[at..lineEnd(s, at)];
    if (l.len > 0 and l[l.len - 1] == '\n') l = l[0 .. l.len - 1];
    if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1];
    return l;
}

/// A conflict marker: exactly seven `ch`, then end of line or a space and a label. `=======` carries
/// no label, so for it the line must be the seven bytes alone. A longer run (a setext underline
/// `=========`) is content, not a marker.
fn isMarker(line: []const u8, ch: u8) bool {
    if (line.len < 7) return false;
    for (line[0..7]) |c| if (c != ch) return false;
    if (line.len == 7) return true;
    return ch != '=' and line[7] == ' ';
}

/// Parse every conflict hunk. REFUSES on unbalanced or nested markers rather than guessing: a
/// malformed conflict is exactly where a resolver must stop, not improvise. A diff3/zdiff3 base
/// section (`|||||||`) is recognized and excluded from both sides, so no resolution writes it.
fn hunksOf(gpa: Allocator, src: []const u8) !std.ArrayList(Hunk) {
    var out: std.ArrayList(Hunk) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < src.len) {
        if (isMarker(lineAt(src, i), '<')) {
            const start = i;
            const head_from = lineEnd(src, i);
            var j = head_from;
            var base: ?usize = null;
            var mid: ?usize = null;
            var tail: ?usize = null;
            while (j < src.len) {
                const line = lineAt(src, j);
                if (isMarker(line, '<')) return ConflictError.Nested;
                if (mid == null and base == null and isMarker(line, '|')) base = j;
                if (mid == null and isMarker(line, '=')) mid = j;
                if (isMarker(line, '>')) {
                    tail = j;
                    break;
                }
                j = lineEnd(src, j);
            }
            if (mid == null or tail == null) return ConflictError.Unbalanced;
            const m = mid.?;
            const t = tail.?;
            try out.append(gpa, .{
                .start = start,
                .mid = m,
                .tail = t,
                .end = lineEnd(src, t),
                .head_from = head_from,
                .head_to = base orelse m,
                .base = base,
                .inc_from = lineEnd(src, m),
                .inc_to = t,
            });
            i = lineEnd(src, t);
            continue;
        }
        i = lineEnd(src, i);
    }
    return out;
}

pub const Keep = enum { head, incoming, both };

/// Rewrite ONE hunk, leaving every other hunk and the rest of the file untouched. One-at-a-time is
/// the safety property: every hand-written resolver found in this repo's history dropped one side
/// across the WHOLE file, which is silently wrong the moment two hunks need different answers.
fn resolveHunk(gpa: Allocator, src: []const u8, h: Hunk, keep: Keep, flip: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, src[0..h.start]);
    switch (keep) {
        .head => try out.appendSlice(gpa, src[h.head_from..h.head_to]),
        .incoming => try out.appendSlice(gpa, src[h.inc_from..h.inc_to]),
        .both => {
            // `flip` puts the INCOMING side first. It matters whenever the conflicting region is a
            // sequence whose order carries meaning -- a CHANGELOG where newest goes on top, an import
            // block, a registry. Without it, "keep both" silently commits to file order.
            if (flip) {
                try out.appendSlice(gpa, src[h.inc_from..h.inc_to]);
                try out.appendSlice(gpa, src[h.head_from..h.head_to]);
            } else {
                try out.appendSlice(gpa, src[h.head_from..h.head_to]);
                try out.appendSlice(gpa, src[h.inc_from..h.inc_to]);
            }
        },
    }
    try out.appendSlice(gpa, src[h.end..]);
    return out.toOwnedSlice(gpa);
}

/// One-line, whitespace-collapsed teaser of a hunk side, allocated from `gpa` rather than a shared
/// static buffer -- a module an MCP server may call repeatedly (potentially from more than one
/// in-flight request) cannot hold mutable state in a global, which the original CLI-only version did
/// (`prevbuf`, safe only because a single-threaded CLI never has two calls alive at once).
fn previewAlloc(gpa: Allocator, s: []const u8) ![]const u8 {
    var buf: [72]u8 = undefined;
    var n: usize = 0;
    var sp = false;
    for (s) |c| {
        if (n + 4 >= buf.len) {
            n = withoutCutUtf8Tail(buf[0..n]).len; // the ellipsis never follows half a character
            buf[n] = '.';
            buf[n + 1] = '.';
            buf[n + 2] = '.';
            n += 3;
            break;
        }
        if (c == '\n' or c == '\t' or c == ' ') {
            if (!sp and n > 0) {
                buf[n] = ' ';
                n += 1;
                sp = true;
            }
            continue;
        }
        sp = false;
        buf[n] = c;
        n += 1;
    }
    if (n == 0) return gpa.dupe(u8, "(empty)");
    return gpa.dupe(u8, buf[0..n]);
}

/// `bytes`, which a length bound cut at its end, without a trailing multi-byte UTF-8 sequence the cut
/// left incomplete.
fn withoutCutUtf8Tail(bytes: []const u8) []const u8 {
    var i = bytes.len;
    var seen: usize = 0;
    while (i > 0 and seen < 4) : (seen += 1) {
        i -= 1;
        if ((bytes[i] & 0xC0) == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return bytes;
        return if (i + len > bytes.len) bytes[0..i] else bytes;
    }
    return bytes;
}

/// `lossy`: a preview was not valid UTF-8 (the file's own bytes, in another encoding) and has U+FFFD
/// in place of each invalid sequence -- set by the MCP front end's `mcp.jsonText`, never by this module.
pub const HunkPreview = struct { index: usize, start: usize, end: usize, head_preview: []const u8, incoming_preview: []const u8, lossy: bool = false };

pub const ConflictListResult = struct { hunks: []const HunkPreview };

pub const ConflictReadError = error{
    /// The file could not be read (missing, permissions, ...). The CLI already has the path it
    /// passed in, so this error carries no data of its own.
    CannotRead,
} || ConflictError;

/// List every conflict hunk in `file` with a short preview of both sides. REFUSES (via
/// `ConflictError`) on unbalanced or nested markers, same as `hunksOf`.
pub fn conflictList(io: Io, gpa: Allocator, dir: Io.Dir, file: []const u8) !ConflictListResult {
    const src = dir.readFileAlloc(io, file, gpa, .limited(64 << 20)) catch return error.CannotRead;
    defer gpa.free(src);
    var hs = try hunksOf(gpa, src);
    defer hs.deinit(gpa);
    var out = try gpa.alloc(HunkPreview, hs.items.len);
    for (hs.items, 0..) |h, idx| {
        out[idx] = .{
            .index = idx,
            .start = h.start,
            .end = h.end,
            .head_preview = try previewAlloc(gpa, src[h.head_from..h.head_to]),
            .incoming_preview = try previewAlloc(gpa, src[h.inc_from..h.inc_to]),
        };
    }
    return .{ .hunks = out };
}

pub const ConflictResolveArgs = struct {
    file: []const u8,
    /// Required to actually resolve -- optional here (rather than forcing the CLI to check its
    /// presence before calling in) because the ORIGINAL ordering checks it AFTER the file is read
    /// and its hunks parsed: a missing file or malformed markers must win over "which hunk", exactly
    /// as they did before the split.
    hunk: ?usize = null,
    /// Same reasoning as `hunk`: required to resolve, but checked after the file/hunks are known.
    keep: ?Keep = null,
    /// Only valid with `keep == .both` -- see `ConflictResolveError.FlipRequiresKeepBoth`.
    flip: bool = false,
    /// Assert the file still has exactly this many hunks before resolving one.
    count: ?usize = null,
    dry_run: bool = false,
};

pub const Resolved = struct { file: []const u8, hunk: usize, keep: Keep, flipped: bool, remaining: usize, dry_run: bool };
pub const CountMismatch = struct { file: []const u8, found: usize, wanted: usize };
pub const HunkOutOfRange = struct { file: []const u8, found: usize, requested: usize };

/// `conflictResolve`'s three possible outcomes. `count_mismatch` and `hunk_out_of_range` are
/// data-bearing REFUSALS -- the same "expected, structured no" shape `Outcome`/`ValidateResult`
/// already use elsewhere in this file -- not bare `error` values, because the CLI's current message
/// needs the actual numbers (how many hunks were found vs. asserted/requested), not just a tag.
pub const ConflictResolveOutcome = union(enum) {
    resolved: Resolved,
    count_mismatch: CountMismatch,
    hunk_out_of_range: HunkOutOfRange,
};

pub const ConflictResolveError = error{
    CannotRead,
    /// `keep` was not given. Checked AFTER the file reads and its hunks parse cleanly (see
    /// `ConflictResolveArgs.keep`'s doc comment for why the ordering matters).
    KeepRequired,
    /// `--flip` was set without `keep == .both`. Silently ignoring a flag that cannot apply is the
    /// anti-pattern this tool exists to avoid, so this is a hard refusal, never a no-op.
    FlipRequiresKeepBoth,
    /// `hunk` was not given. Checked after `count`, matching the CLI's original order: a `--count`
    /// mismatch must win over "which hunk" when both are absent/wrong at once.
    HunkRequired,
} || ConflictError;

/// Resolve exactly ONE hunk, leaving every other hunk and the rest of the file untouched. The
/// validation order below -- read, parse, `keep` required, `flip` validity, `count` mismatch, `hunk`
/// required, `hunk` range -- is not incidental: it is the exact sequence the pre-split CLI ran
/// inline, preserved so which message wins when more than one thing is wrong stays unchanged.
pub fn conflictResolve(io: Io, gpa: Allocator, dir: Io.Dir, args: ConflictResolveArgs) !ConflictResolveOutcome {
    const src = dir.readFileAlloc(io, args.file, gpa, .limited(64 << 20)) catch return error.CannotRead;
    defer gpa.free(src);
    var hs = try hunksOf(gpa, src);
    defer hs.deinit(gpa);
    const keep = args.keep orelse return error.KeepRequired;
    if (args.flip and keep != .both) return error.FlipRequiresKeepBoth;
    if (args.count) |want| {
        if (hs.items.len != want) return .{ .count_mismatch = .{ .file = args.file, .found = hs.items.len, .wanted = want } };
    }
    const hn = args.hunk orelse return error.HunkRequired;
    if (hn >= hs.items.len) return .{ .hunk_out_of_range = .{ .file = args.file, .found = hs.items.len, .requested = hn } };
    const next = try resolveHunk(gpa, src, hs.items[hn], keep, args.flip);
    defer gpa.free(next);
    const remaining = hs.items.len - 1;
    if (!args.dry_run) try dir.writeFile(io, .{ .sub_path = args.file, .data = next });
    return .{ .resolved = .{ .file = args.file, .hunk = hn, .keep = keep, .flipped = args.flip, .remaining = remaining, .dry_run = args.dry_run } };
}

// ---- glob discovery (docs/design.md's --glob) ----------------------------------------------------
//
// Deliberately small, the same evidence-minimal stance as the regex subset: `*` matches any run
// (zero or more) of bytes WITHIN one `/`-separated path segment; `**` as a whole segment matches
// zero or more whole segments, so it is the only way to cross a directory boundary. No `?`, no `[...]`
// classes, no brace expansion -- none of the 9 corpus glob-discovery cases needed them.

/// `pub` (rather than the file-private default every other glob helper here keeps) because the
/// scratch fs tool family's host-config scratch roots (`docs/server.md`, "Config") use this exact
/// per-segment `*` rule for their glob-segment entries (`/tmp/claude-*/*/*/scratchpad`) and reuses
/// this matcher via the `edt` module rather than duplicating it -- see `roots.zig`'s
/// `containingRoot`/`globRootMatch`.
pub fn globSegMatch(pat: []const u8, s: []const u8) bool {
    // Classic two-pointer wildcard match: on a mismatch, back up to the most recent `*` and retry
    // one byte further into `s`. `star_pi`/`star_si` are that saved backtrack point.
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    while (si < s.len) {
        if (pi < pat.len and pat[pi] == '*') {
            star_pi = pi;
            star_si = si;
            pi += 1;
        } else if (pi < pat.len and pat[pi] == s[si]) {
            pi += 1;
            si += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_si += 1;
            si = star_si;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

/// `**` matches zero or more WHOLE path segments -- the only construct that crosses a `/`. Every
/// other segment is matched in isolation by `globSegMatch`, so `*` never crosses a directory
/// boundary by accident.
fn globMatch(pat_segs: []const []const u8, path_segs: []const []const u8) bool {
    if (pat_segs.len == 0) return path_segs.len == 0;
    if (std.mem.eql(u8, pat_segs[0], "**")) {
        if (globMatch(pat_segs[1..], path_segs)) return true;
        if (path_segs.len == 0) return false;
        return globMatch(pat_segs, path_segs[1..]);
    }
    if (path_segs.len == 0) return false;
    if (!globSegMatch(pat_segs[0], path_segs[0])) return false;
    return globMatch(pat_segs[1..], path_segs[1..]);
}

fn splitSegs(gpa: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue; // tolerate a leading "./", a trailing "/", or "//"
        try out.append(gpa, seg);
    }
    return out.toOwnedSlice(gpa);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Directories a glob discovery walk NEVER descends into, regardless of pattern: git internals, the
/// build cache/output, and the fan-out worktree/scratch dirs -- exactly the set `.gitignore` already
/// excludes for "looks like the source tree, isn't" reasons (01M125V5Z). `.claude/worktrees` alone
/// can hold 10+ full checkouts of this same repo during a live fan-out wave; a leading-`**` pattern
/// (`**/*.zig`) is natural to type and would otherwise walk into every one of them, and the per-file
/// `count` assertion matches identically in each, so they would all get EDITED.
///
/// Deliberately NOT "skip every dot-directory": `.claude/skills/`, `.claude/settings.local.json` etc.
/// are tracked, legitimate glob-edit targets (only `worktrees/`, `tmp-agent/` and `gate-preserved/`
/// under `.claude/` are excluded, matching `.gitignore` exactly), so a blanket dot-dir rule would be
/// WRONG, not just imprecise -- it would silently make `.claude/skills/**/*.md` match nothing.
///
/// No opt-out flag: nothing in this list is ever a legitimate glob-edit target (a build artifact or
/// a VCS internal), and `--file` still reaches any individual path inside one directly if a caller
/// genuinely needs to. A permissive escape hatch on a strictness tool is exactly the kind of addition
/// this tool exists to avoid absent a demonstrated need.
///
/// GENERIC vs. PROJECT-SPECIFIC (01M2GMJN0, the extraction out of Enix): only the VCS/build-cache
/// names that are true of essentially every repo are built in here. A caller-shaped set (an agent
/// harness's own worktree/scratch dirs, say) is NOT this tool's business to hardcode -- it belongs in
/// the project's `.workbench.json` `edt.exclude` (`config.zig`'s `loadProjectConfig`), unioned with
/// this list at glob time. Enix's own entries (`.claude/worktrees`, `.claude/tmp-agent`,
/// `.claude/gate-preserved`) moved there in the same commit that removed them from here, and later
/// into `.workbench.json` in the hard cutover off this module's own now-removed `.edt-exclude.json`
/// (Enix 01M2JMMNH/01M2HQBYF; see docs/design.md's "`--glob` exclusions" section).
pub const default_excluded_dirs = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
};

/// One `/`- or `\`-separated path segment at a time, skipping empty ones so a leading `./`, a
/// trailing `/`, a `//`, and a Windows-shaped `annex\prism\zig-out` all iterate identically.
const SegIter = struct {
    rest: []const u8,

    fn isSep(c: u8) bool {
        return c == '/' or c == '\\';
    }

    /// Advance `rest` to the start of the next segment; false when the path is exhausted.
    fn seek(self: *SegIter) bool {
        while (self.rest.len > 0 and isSep(self.rest[0])) self.rest = self.rest[1..];
        return self.rest.len > 0;
    }

    fn next(self: *SegIter) ?[]const u8 {
        if (!self.seek()) return null;
        var i: usize = 0;
        while (i < self.rest.len and !isSep(self.rest[i])) i += 1;
        defer self.rest = self.rest[i..];
        return self.rest[0..i];
    }
};

/// Does `pat`'s segment sequence match `path`'s segments starting at segment `0`?
fn matchesSegsAt(path: []const u8, pat: []const u8) bool {
    var pi: SegIter = .{ .rest = pat };
    var si: SegIter = .{ .rest = path };
    while (pi.next()) |ps| {
        const ss = si.next() orelse return false;
        if (!std.mem.eql(u8, ps, ss)) return false;
    }
    return true;
}

/// Is this directory one the walk must never enter?
///
/// Matching is SEGMENT-ALIGNED, never substring: `zig-out-old` and `my-zig-out` are ordinary source
/// directories and stay walkable. Two shapes, mirroring `.gitignore`'s own rule exactly (which is
/// what the list is transcribed from):
///
///   * a BARE name (`.git`, `.zig-cache`, `zig-out`) matches at ANY depth -- `.gitignore`'s `zig-out/`
///     is likewise unanchored. This is 01M16AP06: the original matcher compared the whole relative
///     path with `mem.eql`, so exclusion was root-anchored and `annex/prism/zig-out` --
///     `annex/prism` is a sub-project with its own build outputs -- was walked and writable by a `**`
///     glob-edit. A write into a build tree silently rewrites generated artifacts; a write into
///     `.zig-cache` corrupts content-addressed state the compiler trusts to decide what to rebuild.
///   * a '/'-BEARING entry (a project config's `.claude/worktrees`, say) stays ROOT-ANCHORED, because
///     a `.gitignore` pattern containing a slash is anchored to the file's directory. Nothing is lost:
///     the only way a nested instance of such an entry exists is inside another checkout, which is
///     itself under the root-level entry and therefore already pruned before the walk gets there.
///
/// `extra` is the caller-supplied union partner -- `default_excluded_dirs` plus whatever the caller
/// read from the project's `.workbench.json` `edt.exclude` (empty when there is none), checked with
/// the exact same bare-vs-slash matching rule so a project entry is indistinguishable from a built-in
/// one once loaded.
fn isExcludedDir(path: []const u8, extra: []const []const u8) bool {
    for (default_excluded_dirs) |p| {
        if (std.mem.findScalar(u8, p, '/') != null) {
            if (matchesSegsAt(path, p)) return true;
            continue;
        }
        var it: SegIter = .{ .rest = path };
        while (it.next()) |seg| if (std.mem.eql(u8, seg, p)) return true;
    }
    for (extra) |p| {
        if (std.mem.findScalar(u8, p, '/') != null) {
            if (matchesSegsAt(path, p)) return true;
            continue;
        }
        var it: SegIter = .{ .rest = path };
        while (it.next()) |seg| if (std.mem.eql(u8, seg, p)) return true;
    }
    return false;
}

/// Every regular file under `dir`, `/`-normalized relative path, matching `pattern`, PRUNING
/// `excluded_dirs` -- the walk never descends into them at all (not a post-hoc filter), which is what
/// also fixes the secondary "walks the whole `.zig-cache` on every glob-edit" slowness. Sorted so a
/// glob-edit's expansion order -- and therefore its reported outcomes -- is deterministic across runs,
/// since the walker's own order is documented undefined.
fn globFiles(io: Io, gpa: Allocator, dir: Io.Dir, pattern: []const u8, extra_excludes: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    const pat_segs = try splitSegs(gpa, pattern);

    var root = try dir.openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walkSelectively(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |ent| {
        if (ent.kind == .directory) {
            if (!isExcludedDir(ent.path, extra_excludes)) try walker.enter(io, ent);
            continue;
        }
        if (ent.kind != .file) continue;
        const norm = try gpa.dupe(u8, ent.path);
        for (norm) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        const path_segs = try splitSegs(gpa, norm);
        if (globMatch(pat_segs, path_segs)) try out.append(gpa, norm);
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out.toOwnedSlice(gpa);
}

pub const GlobExpansion = struct {
    /// The plan with every glob-edit replaced by one concrete file-edit per match, in sorted order.
    edits: std.ArrayList(Edit),
    /// Glob patterns that matched zero files -- each one is its own refusal (see `Edit.glob`'s doc
    /// comment): a typo'd or over-narrow pattern must never silently vanish into a plan that "did
    /// nothing" for it while other edits succeed.
    empty: std.ArrayList([]const u8),
};

/// Expand every `glob`-bearing edit into N concrete file-edits BEFORE validation, so `validate`
/// and `applyToBuf` need no glob-awareness at all: per-file `count` strictness and whole-plan
/// atomicity fall out of the EXISTING one-edit-per-file machinery for free. Deliberately no dedup
/// here for overlapping globs (or a literal duplicate `file`): `validate` chains every edit
/// targeting the same file against the PRECEDING one's output (01M125V5V), so two expanded edits
/// sharing a `file` are already handled correctly downstream -- a dedup pass here would be a second,
/// redundant place to keep that guarantee in sync.
pub fn expandGlobs(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, extra_excludes: []const []const u8) !GlobExpansion {
    var edits: std.ArrayList(Edit) = .empty;
    errdefer edits.deinit(gpa);
    var empty: std.ArrayList([]const u8) = .empty;
    errdefer empty.deinit(gpa);
    for (plan.edits) |e| {
        if (e.glob.len == 0) {
            try edits.append(gpa, e);
            continue;
        }
        const files = try globFiles(io, gpa, dir, e.glob, extra_excludes);
        if (files.len == 0) {
            try empty.append(gpa, e.glob);
            continue;
        }
        for (files) |f| {
            var ne = e;
            ne.file = f;
            ne.glob = "";
            try edits.append(gpa, ne);
        }
    }
    return .{ .edits = edits, .empty = empty };
}

// ---- verb table: the single source for CLI help/dispatch AND a later MCP schema -------------------

pub const ParamKind = enum { string, usize, bool, keep_enum, conflict_mode };

pub const Param = struct {
    name: []const u8,
    kind: ParamKind,
    required: bool,
    summary: []const u8,
};

pub const VerbSpec = struct {
    name: []const u8,
    /// One-line summary -- for a future MCP tool listing, not shown by the CLI today.
    summary: []const u8,
    params: []const Param,
    /// Full text `edt help <verb>` / `edt <verb> --help` print verbatim.
    help: []const u8,
};

/// Every verb this tool has. Replaces what used to be two separately-maintained arrays (`verbs`,
/// `verb_help`) that a new verb could update one of and not the other -- there is now exactly one
/// place a verb is declared, and both the CLI's dispatch/help AND a later MCP tool schema read it.
pub const verb_table = [_]VerbSpec{
    .{
        .name = "apply",
        .summary = "Apply a JSON plan of edits atomically; nothing is written unless every edit's anchor count matches exactly.",
        .params = &.{
            .{ .name = "plan", .kind = .string, .required = true, .summary = "Path to a plan.json (see `edt help apply`)." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate every edit without writing anything." },
        },
        .help =
        \\edt apply --plan <plan.json> [--dry-run]
        \\
        \\Apply a JSON plan atomically. EVERY edit is validated -- and, for edits sharing a file, chained
        \\against each other's OUTPUT in plan order -- before ANY file is written, so a plan that is wrong
        \\in its sixth edit never half-applies its first five, and two edits on the SAME file (a literal
        \\duplicate `file`, or two `--glob`s whose matched sets overlap) can never validate against a
        \\stale snapshot and then silently double-apply on disk. This is a VALIDATION guarantee, not an
        \\I/O one: each surviving file is written exactly once, but a disk write failing partway through
        \\that final pass (out of space, permissions) can still leave some files written and others not --
        \\there is no cross-file filesystem transaction to fall back on.
        \\
        \\  {"edits":[{"file":"src/x.zig","op":"replace","find":"old","replace":"new","count":1}]}
        \\
        \\  op     replace | insert_after | insert_before | delete | append | regex | replace_between
        \\         (default replace)
        \\  count  REQUIRED number of matches (default 1). An assertion, not a limit: any other number
        \\         fails the whole run. count:0 asserts ABSENCE -- an idempotence check. For
        \\         replace_between it counts REGIONS (see `edt help replace_between`), and for a
        \\         glob-edit it is enforced PER FILE (see below), not summed across the set. When TWO
        \\         edits target the same file, the second's count is checked against the FIRST's output,
        \\         not the original file -- chaining is a supported feature, not just a non-crash.
        \\  glob   in place of `file`: discovers the file set instead of naming it (see below). Exactly
        \\         one of file/glob per edit.
        \\
        \\Write the plan with the Write tool, never a heredoc; the content then never touches the shell.
        \\
        \\  edt apply --plan /tmp/p.json --dry-run
        \\
        \\--glob (docs/design.md): `{"glob":"docs/**/*.md","find":"old","replace":"new"}`
        \\expands into one concrete file-edit per match (`*` within a path segment, `**` across segments)
        \\BEFORE validation, so every existing guarantee applies unchanged: `count` is required PER FILE
        \\-- one matched file with the wrong count fails the WHOLE run, same as any other edit -- and a
        \\glob matching ZERO files is its own refusal, never a silent no-op. The walk NEVER descends into
        \\`.git`, `.zig-cache` or `zig-out` (built in, no opt-out), nor into any directory the project's
        \\`.workbench.json` `edt.exclude` lists (discovered by walking up from the call's own root --
        \\the cwd, or a single --file's own directory -- to the enclosing work tree's top level) -- so a
        \\project that keeps other agents' live worktrees under its tree lists them there, and a leading
        \\`**` cannot reach them.
        ,
    },
    .{
        .name = "replace",
        .summary = "Sugar for a one-edit apply plan: replace a literal anchor's occurrences in one file or a glob-matched set.",
        .params = &.{
            .{ .name = "file", .kind = .string, .required = false, .summary = "Target file. Exactly one of file/glob is required." },
            .{ .name = "glob", .kind = .string, .required = false, .summary = "Discovers the file set instead of naming it. Exactly one of file/glob is required." },
            .{ .name = "find", .kind = .string, .required = true, .summary = "Literal anchor text." },
            .{ .name = "to", .kind = .string, .required = false, .summary = "Replacement text (default empty)." },
            .{ .name = "count", .kind = .usize, .required = false, .summary = "Required number of matches (default 1); enforced per file under glob." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate without writing." },
        },
        .help =
        \\edt replace --file <f>|--glob <g> --find <s> --to <s> [--count N] [--dry-run]
        \\
        \\Sugar for a one-edit plan. It desugars into the SAME strict path, so it cannot be used to skip
        \\validation: an anchor matching a number of times other than --count fails and writes nothing.
        \\With --glob, --count is enforced PER FILE across every match (see `edt help apply`).
        \\
        \\  edt replace --file build.zig --find old_name --to new_name --count 3
        \\  edt replace --glob "src/**/*.zig" --find old_name --to new_name --count 1
        ,
    },
    .{
        .name = "regex",
        .summary = "Replace matches of a restricted regex subset (no groups/alternation/{m,n}) in one file or a glob-matched set.",
        .params = &.{
            .{ .name = "file", .kind = .string, .required = false, .summary = "Target file. Exactly one of file/glob is required." },
            .{ .name = "glob", .kind = .string, .required = false, .summary = "Discovers the file set instead of naming it. Exactly one of file/glob is required." },
            .{ .name = "find", .kind = .string, .required = true, .summary = "Regex pattern: literals, ., [...] classes, * + ?, ^ $, \\d \\D \\w \\W \\s \\S. Groups/alternation/{m,n} are REFUSED." },
            .{ .name = "to", .kind = .string, .required = false, .summary = "Replacement text (default empty)." },
            .{ .name = "count", .kind = .usize, .required = false, .summary = "Required number of matches (default 1); enforced per file under glob." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate without writing." },
        },
        .help =
        \\edt regex --file <f>|--glob <g> --find <pattern> --to <s> [--count N] [--dry-run]
        \\
        \\Regex replace over a whole file. SUPPORTED: literals, . [...] (ranges, ^ negation), * + ?,
        \\anchors ^ $, escapes \d \D \w \W \s \S.
        \\
        \\NOT SUPPORTED, and REFUSED rather than mis-parsed: capture groups, alternation |, {m,n}.
        \\Measured over 104 real regex edits in this repo's history, only 5 used a group and 2 a
        \\backreference -- groups buy ~5% of the need at most of an engine's complexity. A pattern using
        \\them is an ERROR, because a silently mis-parsed pattern is a confidently wrong edit.
        \\
        \\  edt regex --file x.zig --find f[0-9]+ --to bar --count 2
        ,
    },
    .{
        .name = "replace_between",
        .summary = "Replace the interior between a start and end anchor, in every paired region found.",
        .params = &.{
            .{ .name = "file", .kind = .string, .required = false, .summary = "Target file. Exactly one of file/glob is required." },
            .{ .name = "glob", .kind = .string, .required = false, .summary = "Discovers the file set instead of naming it. Exactly one of file/glob is required." },
            .{ .name = "find", .kind = .string, .required = true, .summary = "Start anchor." },
            .{ .name = "until", .kind = .string, .required = true, .summary = "End anchor, searched forward from the start anchor, paired with the NEAREST following match." },
            .{ .name = "to", .kind = .string, .required = false, .summary = "Text replacing ONLY the interior; both anchors survive byte-identical." },
            .{ .name = "count", .kind = .usize, .required = false, .summary = "Required number of REGIONS found (not a byte-anchor count)." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate without writing." },
        },
        .help =
        \\edt replace_between --file <f>|--glob <g> --find <start> --until <end> --to <s>
        \\                          [--count N] [--dry-run]
        \\
        \\Replace the INTERIOR of every region between a start anchor (--find) and an end anchor
        \\(--until). Both anchors are left byte-identical in the output -- only what is BETWEEN them is
        \\replaced. --count asserts the number of REGIONS found, not a byte-anchor count.
        \\
        \\PAIRING RULE, the load-bearing design choice: scanned left to right, each --find match is paired
        \\with the NEAREST following --until match, and scanning then resumes immediately AFTER that
        \\--until for the next region. This is NOT "first --find .. last --until" -- that shape would
        \\silently treat N separate regions as one giant region, swallowing everything BETWEEN them,
        \\which is exactly the over-broad silent rewrite this tool exists to refuse. It is also
        \\deliberately nesting-naive: a --find match already inside an open region is not a region of its
        \\own -- this op serves "rewrite the block between two headings", not bracket-matching.
        \\
        \\A --find with no --until anywhere after it is simply not counted (surfaces as an ordinary
        \\count mismatch, i.e. a refusal, not a distinct error).
        \\
        \\  edt replace_between --file docs/CHANGELOG.md --find "## 2026-08-20" --until "## 2026-08-19" --to "- item\n" --count 1
        ,
    },
    .{
        .name = "append",
        .summary = "Append text to the end of a file (or every glob-matched file).",
        .params = &.{
            .{ .name = "file", .kind = .string, .required = false, .summary = "Target file. Exactly one of file/glob is required." },
            .{ .name = "glob", .kind = .string, .required = false, .summary = "Discovers the file set instead of naming it. Exactly one of file/glob is required." },
            .{ .name = "to", .kind = .string, .required = false, .summary = "Text to append (default empty)." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate without writing." },
        },
        .help =
        \\edt append --file <f>|--glob <g> --to <s> [--dry-run]
        \\
        \\Append text to the end of a file. There is no anchor, so --count does not apply.
        \\
        \\  edt append --file docs/NOTES.md --to "a trailing line"
        ,
    },
    .{
        .name = "conflict",
        .summary = "List or resolve ONE git merge-conflict hunk at a time, leaving every other hunk untouched.",
        .params = &.{
            .{ .name = "mode", .kind = .conflict_mode, .required = true, .summary = "list | resolve." },
            .{ .name = "file", .kind = .string, .required = true, .summary = "File containing conflict markers." },
            .{ .name = "hunk", .kind = .usize, .required = false, .summary = "Required for resolve: which hunk (index from `list`) to resolve." },
            .{ .name = "keep", .kind = .keep_enum, .required = false, .summary = "Required for resolve: head | incoming | both -- which side SURVIVES." },
            .{ .name = "flip", .kind = .bool, .required = false, .summary = "Only with keep=both: put the incoming side first. An error with any other keep." },
            .{ .name = "count", .kind = .usize, .required = false, .summary = "Assert the file still has exactly this many hunks before resolving." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate without writing (resolve only)." },
        },
        .help =
        \\edt conflict list    --file <f>
        \\edt conflict resolve --file <f> --hunk N --keep head|incoming|both [--flip] [--count M]
        \\
        \\Per-hunk merge-conflict resolution -- which git's CLI does not offer (--ours/--theirs are
        \\WHOLE-FILE). `list` prints each hunk's index, byte span and a preview of both sides. `resolve`
        \\rewrites exactly ONE hunk and leaves every other byte alone.
        \\
        \\  --keep   which side SURVIVES. `both` keeps them in file order (head first).
        \\  --flip   only with --keep both: put the INCOMING side first. Passing it otherwise is an ERROR,
        \\           never silently ignored. It matters when the region is an ordered sequence -- a
        \\           CHANGELOG, an import block, a registry.
        \\  --count  assert the file still has exactly M conflicts, so a file that moved under you fails.
        \\
        \\REFUSES unbalanced or nested markers rather than guessing. One-at-a-time is deliberate: every
        \\hand-written resolver in this repo's history dropped one side across the WHOLE file, which is
        \\silently wrong the moment two hunks need different answers.
        \\
        \\  edt conflict list --file Makefile
        \\  edt conflict resolve --file Makefile --hunk 0 --keep both --flip
        ,
    },
};

pub fn helpFor(verb: []const u8) ?[]const u8 {
    for (verb_table) |v| if (std.mem.eql(u8, v.name, verb)) return v.help;
    return null;
}

/// Verb names in table order -- what `verbs` used to be, now derived so it cannot drift from
/// `verb_table`.
pub fn verbNames() [verb_table.len][]const u8 {
    var names: [verb_table.len][]const u8 = undefined;
    for (verb_table, 0..) |v, i| names[i] = v.name;
    return names;
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;

/// Test helper: run `validate`, free every returned buffer immediately, and hand back just the
/// bool. Most `validate` tests below only care about `.ok` plus the `out` outcomes array they
/// already pass in; this keeps those assertions one-line even though `validate` now also returns
/// owned per-file buffers (needed by the tests that DO inspect final content -- see the
/// same-file-chaining tests, which call `validate` directly instead).
fn validOk(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) !bool {
    var r = try validate(io, gpa, dir, plan, out);
    for (r.files.items) |f| gpa.free(f.data);
    r.files.deinit(gpa);
    return r.ok;
}

test "every verb has a --help entry (structural, not aspirational)" {
    // trk's lesson: agents type `<tool> <verb> --help` reflexively, and a verb without an entry
    // silently falls back to generic usage, which reads as "this verb has no options". The verb
    // table is now the ONLY place a verb is declared, so there is nothing left to fall out of sync.
    for (verb_table) |v| {
        try testing.expect(v.help.len > 80); // a stub is not help
        try testing.expect(std.mem.find(u8, v.help, "edt ") != null); // carries a synopsis
        try testing.expect(v.summary.len > 0);
        try testing.expect(helpFor(v.name) != null);
    }
}

test "countOccurrences: non-overlapping, and an EMPTY needle matches nothing" {
    try testing.expectEqual(@as(usize, 3), countOccurrences("a.a.a", "a"));
    try testing.expectEqual(@as(usize, 1), countOccurrences("aaa", "aa"));
    try testing.expectEqual(@as(usize, 0), countOccurrences("abc", "z"));
    // Load-bearing: an empty needle must NOT match at every byte boundary, or a typo'd plan silently
    // rewrites the whole file.
    try testing.expectEqual(@as(usize, 0), countOccurrences("abc", ""));
}

test "applyToBuf: each op transforms the anchor as named" {
    const gpa = testing.allocator;
    const src = "hello WORLD end";
    const a = try applyToBuf(gpa, src, .{ .file = "x", .op = .replace, .find = "WORLD", .replace = "zig" }, null);
    defer gpa.free(a);
    try testing.expectEqualStrings("hello zig end", a);
    const b = try applyToBuf(gpa, src, .{ .file = "x", .op = .delete, .find = "WORLD " }, null);
    defer gpa.free(b);
    try testing.expectEqualStrings("hello end", b);
    const c = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_after, .find = "WORLD", .replace = "!" }, null);
    defer gpa.free(c);
    try testing.expectEqualStrings("hello WORLD! end", c);
    const d = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_before, .find = "WORLD", .replace = ">" }, null);
    defer gpa.free(d);
    try testing.expectEqualStrings("hello >WORLD end", d);
    const e = try applyToBuf(gpa, src, .{ .file = "x", .op = .append, .replace = "!!" }, null);
    defer gpa.free(e);
    try testing.expectEqualStrings("hello WORLD end!!", e);
}

test "regex op replaces every match and counts them" {
    const gpa = testing.allocator;
    const e: Edit = .{ .file = "x", .op = .regex, .find = "f[0-9]+", .replace = "N", .count = 2 };
    var re = try rx.compile(gpa, e.find);
    defer re.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), try matchCount(gpa, "f1 and f22 and g3", e, re));
    const got = try applyToBuf(gpa, "f1 and f22 and g3", e, re);
    defer gpa.free(got);
    try testing.expectEqualStrings("N and N and g3", got);
}

test "validate: wrong match count is refused in BOTH directions; count:0 asserts absence" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x x x" });
    var out: [1]Outcome = undefined;
    // TOO MANY, then TOO FEW -- verifying only one direction leaves the silent-no-op half unproven,
    // and the two failures are opposites.
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "x", .count = 1 }} }, &out));
    try testing.expectEqual(@as(usize, 3), out[0].matches);
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "zzz", .count = 1 }} }, &out));
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "x", .count = 3 }} }, &out));
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "gone", .count = 0 }} }, &out));
}

test "validate: an unsupported regex is a FAILED edit with a reason, never a guess" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "abab" });
    var out: [1]Outcome = undefined;
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .op = .regex, .find = "(ab)+", .count = 1 }} }, &out));
    try testing.expect(std.mem.find(u8, out[0].note, "unsupported") != null);
}

test "validate is WHOLE-PLAN: one bad edit condemns the run so nothing half-applies" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta" });
    var out: [2]Outcome = undefined;
    // A good LEADING edit must not buy a partial apply -- that atomicity is what separates this from
    // the inline Python it replaces, where edit 1 lands and edit 2 throws.
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "alpha", .count = 1 },
        .{ .file = "b.txt", .find = "MISSING", .count = 1 },
    } }, &out));
    try testing.expect(out[0].ok);
    try testing.expect(!out[1].ok);
    const still = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(still);
    try testing.expectEqualStrings("alpha", still);
}

// ---- 01M125V5V: two edits on the SAME FILE chain in-memory instead of half-applying -------------

test "validate: 01M125V5V's concrete half-apply plan is now a clean REFUSAL, and NOTHING is written" {
    // The exact failure from the defect: a.txt = "foo bar", edit 1 replaces "foo"->"bar"
    // (count:1, correct against the ORIGINAL), edit 2 asserts "bar"->"baz" count:1. Under the
    // old shape both edits validated against the untouched original (each seeing exactly one match)
    // and then edit 2's own apply pass re-read edit 1's already-written "bar bar" and rewrote BOTH
    // "bar"s to "baz" -- a plan that asserted a single-site edit produced two. Chained correctly,
    // edit 2 is checked against edit 1's OUTPUT ("bar bar" has TWO "bar"s), so count:1 is genuinely
    // wrong and the whole plan must refuse -- not guess, not half-apply.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo bar" });
    var out: [2]Outcome = undefined;
    var res = try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "foo", .replace = "bar", .count = 1 },
        .{ .file = "a.txt", .find = "bar", .replace = "baz", .count = 1 },
    } }, &out);
    defer {
        for (res.files.items) |f| gpa.free(f.data);
        res.files.deinit(gpa);
    }
    try testing.expect(!res.ok);
    try testing.expect(out[0].ok); // edit 1 alone is a genuine match against the original
    try testing.expect(!out[1].ok);
    // Load-bearing: matches=2, not 1 -- proof edit 2 was checked against edit 1's OWN OUTPUT
    // ("bar bar"), not a fresh independent read of the untouched disk file (the old, broken shape).
    try testing.expectEqual(@as(usize, 2), out[1].matches);
    // `validate` never writes; assert the file on disk is BYTE-IDENTICAL to before the run, not
    // merely that the run reported failure.
    const still = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(still);
    try testing.expectEqualStrings("foo bar", still);
}

test "validate: two edits on the SAME FILE chain correctly and succeed when count is asserted against the evolving buffer" {
    // The healthy case the fix must NOT break: same-file chaining is a supported feature, not merely
    // "does not corrupt". Edit 2 correctly asserts count:2 against what edit 1 actually produces.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo bar" });
    var out: [2]Outcome = undefined;
    var res = try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "foo", .replace = "bar", .count = 1 },
        .{ .file = "a.txt", .find = "bar", .replace = "baz", .count = 2 },
    } }, &out);
    defer {
        for (res.files.items) |f| gpa.free(f.data);
        res.files.deinit(gpa);
    }
    try testing.expect(res.ok);
    try testing.expect(out[0].ok);
    try testing.expect(out[1].ok);
    try testing.expectEqual(@as(usize, 1), res.files.items.len);
    try testing.expectEqualStrings("a.txt", res.files.items[0].file);
    try testing.expectEqualStrings("baz baz", res.files.items[0].data);
}

const CONFLICT = "top\n<<<<<<< HEAD\nmine\n=======\nyours\n>>>>>>> branch\nbottom\n";

test "hunksOf parses a conflict and REFUSES malformed markers" {
    const gpa = testing.allocator;
    var hs = try hunksOf(gpa, CONFLICT);
    defer hs.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), hs.items.len);
    try testing.expectEqualStrings("mine\n", CONFLICT[hs.items[0].head_from..hs.items[0].head_to]);
    try testing.expectEqualStrings("yours\n", CONFLICT[hs.items[0].inc_from..hs.items[0].inc_to]);
    // A malformed conflict is exactly where a resolver must stop, not improvise.
    try testing.expectError(ConflictError.Unbalanced, hunksOf(gpa, "a\n<<<<<<< HEAD\nmine\n"));
    try testing.expectError(ConflictError.Nested, hunksOf(gpa, "<<<<<<< a\n<<<<<<< b\n=======\nx\n>>>>>>> c\n"));
}

test "resolveHunk keeps the named side, and --flip reverses `both`" {
    const gpa = testing.allocator;
    var hs = try hunksOf(gpa, CONFLICT);
    defer hs.deinit(gpa);
    const h = hs.items[0];
    const a = try resolveHunk(gpa, CONFLICT, h, .head, false);
    defer gpa.free(a);
    try testing.expectEqualStrings("top\nmine\nbottom\n", a);
    const b = try resolveHunk(gpa, CONFLICT, h, .incoming, false);
    defer gpa.free(b);
    try testing.expectEqualStrings("top\nyours\nbottom\n", b);
    const c = try resolveHunk(gpa, CONFLICT, h, .both, false);
    defer gpa.free(c);
    try testing.expectEqualStrings("top\nmine\nyours\nbottom\n", c);
    // The flip: order carries meaning whenever the region is a sequence.
    const d = try resolveHunk(gpa, CONFLICT, h, .both, true);
    defer gpa.free(d);
    try testing.expectEqualStrings("top\nyours\nmine\nbottom\n", d);
}

test "resolveHunk touches ONE hunk and leaves the others byte-identical" {
    const gpa = testing.allocator;
    const two = "a\n<<<<<<< H\n1\n=======\n2\n>>>>>>> B\nmid\n<<<<<<< H\n3\n=======\n4\n>>>>>>> B\nz\n";
    var hs = try hunksOf(gpa, two);
    defer hs.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), hs.items.len);
    const got = try resolveHunk(gpa, two, hs.items[0], .head, false);
    defer gpa.free(got);
    try testing.expectEqualStrings("a\n1\nmid\n<<<<<<< H\n3\n=======\n4\n>>>>>>> B\nz\n", got);
}

test "plan JSON parses with op and count defaulted" {
    const gpa = testing.allocator;
    const parsed = try std.json.parseFromSlice(Plan, gpa,
        \\{"edits":[{"file":"x.zig","find":"old","replace":"new"}]}
    , .{});
    defer parsed.deinit();
    try testing.expectEqual(Op.replace, parsed.value.edits[0].op);
    try testing.expectEqual(@as(usize, 1), parsed.value.edits[0].count);
}

// ---- replace_between: the load-bearing nesting-naive-nearest-end ruling ---------------------------

test "regionsOf: TWO regions in one file -- nearest-following-end pairing, NOT first-start..last-end" {
    // This is the test the design ruling stands or falls on. The rejected shape ("first --find ..
    // last --until") would report ONE region spanning the whole string, silently swallowing
    // "END\nmid\nSTART\n" as if it were interior. The correct shape reports TWO independent regions
    // and leaves the "mid" section between them completely alone.
    const gpa = testing.allocator;
    const src = "pre\nSTART\none\nEND\nmid\nSTART\ntwo\nEND\npost\n";
    var regions = try regionsOf(gpa, src, "START", "END");
    defer regions.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), regions.items.len);
    try testing.expectEqualStrings("\none\n", src[regions.items[0].s_end..regions.items[0].e_start]);
    try testing.expectEqualStrings("\ntwo\n", src[regions.items[1].s_end..regions.items[1].e_start]);
}

test "applyToBuf .replace_between: both regions rewritten independently; anchors AND the gap between regions survive byte-identical" {
    const gpa = testing.allocator;
    const src = "pre\nSTART\none\nEND\nmid\nSTART\ntwo\nEND\npost\n";
    const e: Edit = .{ .file = "x", .op = .replace_between, .find = "START", .until = "END", .replace = "X", .count = 2 };
    try testing.expectEqual(@as(usize, 2), try matchCount(gpa, src, e, null));
    const got = try applyToBuf(gpa, src, e, null);
    defer gpa.free(got);
    // "mid" -- the gap BETWEEN the two regions -- is untouched. The wrong "first..last" algorithm
    // would have collapsed everything from the first START through the last END into a single "X".
    try testing.expectEqualStrings("pre\nSTARTXEND\nmid\nSTARTXEND\npost\n", got);
}

test "regionsOf: a start with no following end is simply not counted (surfaces as a count mismatch, not a special error)" {
    const gpa = testing.allocator;
    var regions = try regionsOf(gpa, "STARTfoo", "START", "END");
    defer regions.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), regions.items.len);
}

test "regionsOf: an empty find or until matches nothing, same policy as countOccurrences" {
    const gpa = testing.allocator;
    var a = try regionsOf(gpa, "STARTxEND", "", "END");
    defer a.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), a.items.len);
    var b = try regionsOf(gpa, "STARTxEND", "START", "");
    defer b.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), b.items.len);
}

test "validate .replace_between: count is a REGION count, and count:0 asserts absence" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "STARTxENDySTARTzEND" });
    var out: [1]Outcome = undefined;
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .op = .replace_between, .find = "START", .until = "END", .count = 2 }} }, &out));
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .op = .replace_between, .find = "START", .until = "END", .count = 1 }} }, &out));
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .op = .replace_between, .find = "NOPE", .until = "END", .count = 0 }} }, &out));
}

// ---- --glob: file discovery, and its per-file count ruling ----------------------------------------

test "globMatch: * stays within one path segment; ** crosses directories (and matches zero segments)" {
    const gpa = testing.allocator;
    {
        const pat = try splitSegs(gpa, "src/*.zig");
        defer gpa.free(pat);
        const a = try splitSegs(gpa, "src/main.zig");
        defer gpa.free(a);
        try testing.expect(globMatch(pat, a));
        const b = try splitSegs(gpa, "src/sub/main.zig");
        defer gpa.free(b);
        try testing.expect(!globMatch(pat, b)); // * does not cross a directory boundary
    }
    {
        const pat = try splitSegs(gpa, "src/**/*.zig");
        defer gpa.free(pat);
        const a = try splitSegs(gpa, "src/main.zig");
        defer gpa.free(a);
        try testing.expect(globMatch(pat, a)); // ** matches ZERO segments too
        const b = try splitSegs(gpa, "src/a/b/c.zig");
        defer gpa.free(b);
        try testing.expect(globMatch(pat, b));
        const c = try splitSegs(gpa, "docs/x.zig");
        defer gpa.free(c);
        try testing.expect(!globMatch(pat, c));
    }
}

test "globFiles: discovers matches under cwd, ** crossing directories, sorted deterministically" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.zig", .data = "2" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "3" });

    const files = try globFiles(io, gpa, tmp.dir, "**/*.zig", &.{});
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("a.zig", files[0]);
    try testing.expectEqualStrings("sub/b.zig", files[1]);
}

test "globFiles: 01M125V5Z -- a leading ** NEVER reaches .zig-cache or zig-out by default, but DOES reach a legitimate dot-dir child like .claude/skills" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".zig-cache/o");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/o/x.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "zig-out/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-out/bin/y.zig", .data = "1" });
    try tmp.dir.createDirPath(io, ".git/objects");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/objects/z.zig", .data = "1" });

    // A real, TRACKED dot-dir an agent legitimately glob-edits (skill authoring), which a blanket
    // "skip every dot-dir" rule would have wrongly excluded too.
    try tmp.dir.createDirPath(io, ".claude/skills");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/skills/foo.zig", .data = "1" });

    // The ordinary source tree, which must still be found.
    try tmp.dir.writeFile(io, .{ .sub_path = "real.zig", .data = "1" });

    const files = try globFiles(io, gpa, tmp.dir, "**/*.zig", &.{});
    for (files) |f| {
        try testing.expect(!std.mem.startsWith(u8, f, ".zig-cache/"));
        try testing.expect(!std.mem.startsWith(u8, f, "zig-out/"));
        try testing.expect(!std.mem.startsWith(u8, f, ".git/"));
    }
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings(".claude/skills/foo.zig", files[0]);
    try testing.expectEqualStrings("real.zig", files[1]);
}

test "globFiles: 01M2GMJN0 -- a project's extra_excludes (e.g. an agent harness's own worktree/scratch dirs) is skipped ONLY when supplied, never by default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Stand-in for a live fan-out wave: a whole second checkout of this same repo nested under
    // .claude/worktrees, plus two more harness-shaped scratch dirs -- exactly the set that moved
    // out of this tool's built-in defaults and into project config on extraction (01M2GMJN0).
    try tmp.dir.createDirPath(io, ".claude/worktrees/agent-1/tools/edt");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/worktrees/agent-1/tools/edt/main.zig", .data = "1" });
    try tmp.dir.createDirPath(io, ".claude/tmp-agent");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/tmp-agent/scratch.zig", .data = "1" });
    try tmp.dir.createDirPath(io, ".claude/gate-preserved");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/gate-preserved/evidence.zig", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real.zig", .data = "1" });

    const extra = [_][]const u8{ ".claude/worktrees", ".claude/tmp-agent", ".claude/gate-preserved" };

    // DIRECTION 1: with no extra_excludes (a repo with no config file), all three are ordinary,
    // walkable, glob-editable source -- the built-in default set no longer knows about them.
    {
        const files = try globFiles(io, gpa, tmp.dir, "**/*.zig", &.{});
        try testing.expectEqual(@as(usize, 4), files.len);
    }
    // DIRECTION 2: with the project's extra_excludes supplied (what `.workbench.json`'s `edt.exclude`
    // resolves to via `config.zig`'s `loadProjectConfig`/`rebaseExcludesForRoot` when the config file
    // is present), all three are pruned and only the real source file remains.
    {
        const files = try globFiles(io, gpa, tmp.dir, "**/*.zig", &extra);
        try testing.expectEqual(@as(usize, 1), files.len);
        try testing.expectEqualStrings("real.zig", files[0]);
    }
}

test "isExcludedDir: segment-aligned match only -- a directory merely PREFIXED by an excluded name is not excluded" {
    try testing.expect(isExcludedDir(".git", &.{}));
    try testing.expect(!isExcludedDir(".claude", &.{}));
    try testing.expect(!isExcludedDir(".claude/skills", &.{}));
    try testing.expect(!isExcludedDir("zig-out-old", &.{})); // name PREFIX, not the real dir
}

test "isExcludedDir: extra excludes use the SAME bare-vs-slash rule as the built-in defaults" {
    const extra = [_][]const u8{ ".claude/worktrees", "node_modules" };
    // Not excluded at all without the extra list.
    try testing.expect(!isExcludedDir(".claude/worktrees", &.{}));
    try testing.expect(!isExcludedDir("node_modules", &.{}));
    // Excluded once supplied -- a slash-bearing entry stays root-anchored, a bare one is
    // depth-independent, exactly like a default entry.
    try testing.expect(isExcludedDir(".claude/worktrees", &extra));
    try testing.expect(!isExcludedDir("annex/.claude/worktrees", &extra));
    try testing.expect(isExcludedDir("node_modules", &extra));
    try testing.expect(isExcludedDir("annex/prism/node_modules", &extra));
    // Built-in defaults still apply alongside an extra list -- the two sets union, neither shadows
    // the other.
    try testing.expect(isExcludedDir(".git", &extra));
}

test "isExcludedDir: 01M16AP06 -- a bare name is DEPTH-INDEPENDENT, a multi-segment entry stays root-anchored (gitignore parity)" {
    // EXCLUDES: the nested build dirs the root-anchored matcher walked straight into.
    try testing.expect(isExcludedDir("annex/prism/zig-out", &.{}));
    try testing.expect(isExcludedDir("annex/prism/.zig-cache", &.{}));
    try testing.expect(isExcludedDir("annex/prism/.git", &.{}));
    try testing.expect(isExcludedDir("a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/zig-out", &.{})); // past the old 64-byte cap
    try testing.expect(isExcludedDir("zig-out/bin", &.{})); // an excluded name as an ANCESTOR, not just the leaf
    try testing.expect(isExcludedDir("annex\\prism\\zig-out", &.{})); // backslashes normalize the same as at root

    // INCLUDES: ordinary source dirs, including ones whose names merely resemble an excluded entry,
    // at the SAME nesting depth. Without these the exclusion could be "return true" and still pass.
    try testing.expect(!isExcludedDir("annex/prism/src", &.{}));
    try testing.expect(!isExcludedDir("annex/prism/zig-out-old", &.{})); // segment PREFIX
    try testing.expect(!isExcludedDir("annex/prism/my-zig-out", &.{})); // segment SUFFIX
    try testing.expect(!isExcludedDir("annex/zig-outer/prism", &.{}));
    try testing.expect(!isExcludedDir("annex/prism/.zig-cache-notes", &.{}));
    try testing.expect(!isExcludedDir("worktrees", &.{}));
}

test "globFiles: 01M16AP06 -- a leading ** never reaches a NESTED zig-out/.zig-cache (annex/prism), but still reaches nested source and lookalike dirs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The in-tree instance: annex/prism is a sub-project with its OWN build outputs. Under the
    // root-anchored matcher every file below was discovered and therefore glob-EDITABLE.
    try tmp.dir.createDirPath(io, "annex/prism/zig-out/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/zig-out/bin/gen.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "annex/prism/.zig-cache/o/deadbeef");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/.zig-cache/o/deadbeef/cached.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "annex/prism/.git/objects");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/.git/objects/obj.zig", .data = "1" });

    // The OTHER direction: nested source, and two lookalikes whose names only PREFIX/SUFFIX an
    // excluded name. A matcher that excluded by substring -- or by "any dot-dir" -- would eat these.
    try tmp.dir.createDirPath(io, "annex/prism/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/src/prism.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "annex/prism/zig-out-old");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/zig-out-old/keep.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "annex/prism/.zig-cache-notes");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/.zig-cache-notes/keep.zig", .data = "1" });

    const files = try globFiles(io, gpa, tmp.dir, "**/*.zig", &.{});
    for (files) |f| {
        try testing.expect(std.mem.find(u8, f, "/zig-out/") == null);
        try testing.expect(std.mem.find(u8, f, "/.zig-cache/") == null);
        try testing.expect(std.mem.find(u8, f, "/.git/") == null);
    }
    try testing.expectEqual(@as(usize, 3), files.len);
    try testing.expectEqualStrings("annex/prism/.zig-cache-notes/keep.zig", files[0]);
    try testing.expectEqualStrings("annex/prism/src/prism.zig", files[1]);
    try testing.expectEqualStrings("annex/prism/zig-out-old/keep.zig", files[2]);
}

test "expandGlobs + validate: count is enforced PER FILE -- one matched file with the wrong count refuses the WHOLE plan" {
    // The rejected alternative (aggregate count across the matched set) would let a.txt's TWO matches
    // and b.txt's ONE match average out to something that could pass; per-file strictness means
    // a.txt alone is enough to fail everything, which is the same "one bad edit condemns the whole
    // plan" atomicity every other op in this file already has.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "x" });

    const plan: Plan = .{ .edits = &.{.{ .glob = "*.txt", .find = "x", .replace = "y", .count = 1 }} };
    const expansion = try expandGlobs(io, gpa, tmp.dir, plan, &.{});
    try testing.expectEqual(@as(usize, 0), expansion.empty.items.len);
    try testing.expectEqual(@as(usize, 2), expansion.edits.items.len);

    var out: [2]Outcome = undefined;
    const ok = try validOk(io, gpa, tmp.dir, .{ .edits = expansion.edits.items }, &out);
    try testing.expect(!ok);
    var saw_fail_a = false;
    for (out) |o| {
        if (std.mem.eql(u8, o.file, "a.txt")) {
            try testing.expect(!o.ok);
            try testing.expectEqual(@as(usize, 2), o.matches);
            saw_fail_a = true;
        }
    }
    try testing.expect(saw_fail_a);
}

test "expandGlobs: a glob matching zero files is its own refusal, never a silent no-op" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x" });

    const plan: Plan = .{ .edits = &.{.{ .glob = "*.md", .find = "x", .replace = "y" }} };
    const expansion = try expandGlobs(io, gpa, tmp.dir, plan, &.{});
    try testing.expectEqual(@as(usize, 1), expansion.empty.items.len);
    try testing.expectEqualStrings("*.md", expansion.empty.items[0]);
    try testing.expectEqual(@as(usize, 0), expansion.edits.items.len);
}

// ---- structured boundary tests: apply/simpleEdit/conflict* return typed results, never print/exit --

test "apply: a correct plan writes the file and reports files_written" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "foo", .replace = "bar", .count = 1 }} }, .{});
    defer gpa.free(res.outcomes);
    defer gpa.free(res.empty_globs);
    defer gpa.free(res.files_written);
    try testing.expect(res.ok);
    try testing.expect(!res.dry_run);
    try testing.expectEqual(@as(usize, 1), res.files_written.len);
    try testing.expectEqualStrings("a.txt", res.files_written[0]);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(got);
    try testing.expectEqualStrings("bar", got);
}

test "apply: a wrong-count plan returns ok=false and writes NOTHING" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo foo" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "foo", .replace = "bar", .count = 1 }} }, .{});
    defer gpa.free(res.outcomes);
    defer gpa.free(res.empty_globs);
    defer gpa.free(res.files_written);
    try testing.expect(!res.ok);
    try testing.expectEqual(@as(usize, 0), res.files_written.len);
    try testing.expectEqual(@as(usize, 1), res.outcomes.len);
    try testing.expect(!res.outcomes[0].ok);
    try testing.expectEqual(@as(usize, 2), res.outcomes[0].matches);
    const still = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(still);
    try testing.expectEqualStrings("foo foo", still);
}

test "apply: an empty plan is the typed error NoEdits, and a plan with both/neither target is BothTargets/MissingTarget" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.NoEdits, apply(io, gpa, tmp.dir, .{ .edits = &.{} }, .{}));
    try testing.expectError(error.BothTargets, apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a", .glob = "*.zig", .find = "x", .count = 0 }} }, .{}));
    try testing.expectError(error.MissingTarget, apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .find = "x", .count = 0 }} }, .{}));
}

test "apply: dry_run validates without writing, even when the plan would have applied cleanly" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "foo", .replace = "bar", .count = 1 }} }, .{ .dry_run = true });
    defer gpa.free(res.outcomes);
    defer gpa.free(res.empty_globs);
    defer gpa.free(res.files_written);
    try testing.expect(res.ok);
    try testing.expect(res.dry_run);
    try testing.expectEqual(@as(usize, 0), res.files_written.len);
    const still = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(still);
    try testing.expectEqualStrings("foo", still);
}

test "simpleEdit: desugars into the same strict apply path -- correct count applies, wrong count refuses" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo foo" });
    const bad = try simpleEdit(io, gpa, tmp.dir, .{ .op = .replace, .file = "a.txt", .find = "foo", .replace = "bar", .count = 1 });
    defer gpa.free(bad.outcomes);
    defer gpa.free(bad.empty_globs);
    defer gpa.free(bad.files_written);
    try testing.expect(!bad.ok);
    const good = try simpleEdit(io, gpa, tmp.dir, .{ .op = .replace, .file = "a.txt", .find = "foo", .replace = "bar", .count = 2 });
    defer gpa.free(good.outcomes);
    defer gpa.free(good.empty_globs);
    defer gpa.free(good.files_written);
    try testing.expect(good.ok);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(got);
    try testing.expectEqualStrings("bar bar", got);
}

test "simpleEdit: file and glob both/neither given surfaces the typed target error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.BothTargets, simpleEdit(io, gpa, tmp.dir, .{ .op = .replace, .file = "a", .glob = "*.zig", .find = "x" }));
    try testing.expectError(error.MissingTarget, simpleEdit(io, gpa, tmp.dir, .{ .op = .replace, .find = "x" }));
    try testing.expectError(error.MissingFind, simpleEdit(io, gpa, tmp.dir, .{ .op = .replace, .file = "a" }));
    try testing.expectError(error.MissingUntil, simpleEdit(io, gpa, tmp.dir, .{ .op = .replace_between, .file = "a", .find = "S" }));
}

test "conflictList: returns one preview per hunk, and REFUSES malformed markers as a typed error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = CONFLICT });
    const res = try conflictList(io, gpa, tmp.dir, "c.txt");
    defer {
        for (res.hunks) |h| {
            gpa.free(h.head_preview);
            gpa.free(h.incoming_preview);
        }
        gpa.free(res.hunks);
    }
    try testing.expectEqual(@as(usize, 1), res.hunks.len);
    // The trailing "\n" collapses to a trailing space (whitespace-run collapsing, not trimming) --
    // exactly the pre-split `preview()`'s behavior, unchanged by the move.
    try testing.expectEqualStrings("mine ", res.hunks[0].head_preview);
    try testing.expectEqualStrings("yours ", res.hunks[0].incoming_preview);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.txt", .data = "a\n<<<<<<< HEAD\nmine\n" });
    try testing.expectError(error.Unbalanced, conflictList(io, gpa, tmp.dir, "bad.txt"));
}

test "conflictResolve: keep/hunk required errors are checked AFTER the file reads and hunks parse, matching the pre-split order" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = CONFLICT });

    // A missing/unreadable file wins over every later check, keep/hunk included.
    try testing.expectError(error.CannotRead, conflictResolve(io, gpa, tmp.dir, .{ .file = "nope.txt", .hunk = 0, .keep = .head }));
    try testing.expectError(error.KeepRequired, conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0 }));
    try testing.expectError(error.HunkRequired, conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .keep = .head }));
}

test "conflictResolve: resolves the named hunk, refuses a count/hunk mismatch as DATA not a bare error, and --flip without keep=both is a typed error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = CONFLICT });

    try testing.expectError(error.FlipRequiresKeepBoth, conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .head, .flip = true }));

    const mismatch = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .head, .count = 2 });
    try testing.expect(mismatch == .count_mismatch);
    try testing.expectEqual(@as(usize, 1), mismatch.count_mismatch.found);
    try testing.expectEqual(@as(usize, 2), mismatch.count_mismatch.wanted);

    const oor = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 5, .keep = .head });
    try testing.expect(oor == .hunk_out_of_range);
    try testing.expectEqual(@as(usize, 5), oor.hunk_out_of_range.requested);

    const ok = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .both, .flip = true });
    try testing.expect(ok == .resolved);
    try testing.expectEqual(@as(usize, 0), ok.resolved.remaining);
    const got = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(1024));
    defer gpa.free(got);
    try testing.expectEqualStrings("top\nyours\nmine\nbottom\n", got);
}

test "hunksOf: a diff3 base section is excluded from head, so keep:head writes no base lines" {
    const gpa = testing.allocator;
    const src = "top\n<<<<<<< HEAD\nmine\n||||||| base\norig\n=======\nyours\n>>>>>>> branch\nbottom\n";
    var hs = try hunksOf(gpa, src);
    defer hs.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), hs.items.len);
    try testing.expect(hs.items[0].base != null);
    try testing.expectEqualStrings("mine\n", src[hs.items[0].head_from..hs.items[0].head_to]);
    try testing.expectEqualStrings("yours\n", src[hs.items[0].inc_from..hs.items[0].inc_to]);
    const head = try resolveHunk(gpa, src, hs.items[0], .head, false);
    defer gpa.free(head);
    try testing.expectEqualStrings("top\nmine\nbottom\n", head);
    const both = try resolveHunk(gpa, src, hs.items[0], .both, false);
    defer gpa.free(both);
    try testing.expectEqualStrings("top\nmine\nyours\nbottom\n", both);
}

test "conflictList: a diff3 head_preview does not show the base" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "<<<<<<< HEAD\nmine\n||||||| base\norig\n=======\nyours\n>>>>>>> b\n" });
    const res = try conflictList(io, gpa, tmp.dir, "c.txt");
    defer {
        for (res.hunks) |h| {
            gpa.free(h.head_preview);
            gpa.free(h.incoming_preview);
        }
        gpa.free(res.hunks);
    }
    try testing.expectEqualStrings("mine ", res.hunks[0].head_preview);
}

test "hunksOf: markers are whole tokens -- a `=========` line on the head side is content, not the separator" {
    const gpa = testing.allocator;
    const src = "<<<<<<< HEAD\nTitle\n=========\nmore\n=======\nyours\n>>>>>>> b\n";
    var hs = try hunksOf(gpa, src);
    defer hs.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), hs.items.len);
    try testing.expectEqualStrings("Title\n=========\nmore\n", src[hs.items[0].head_from..hs.items[0].head_to]);
    // Lookalikes of the opening/closing markers are content too.
    try testing.expectEqual(@as(usize, 0), (try hunksOf(gpa, "<<<<<<<<<< x\n")).items.len);
    // CRLF files: the separator may carry a `\r`.
    var crlf = try hunksOf(gpa, "<<<<<<< H\r\na\r\n=======\r\nb\r\n>>>>>>> B\r\n");
    defer crlf.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), crlf.items.len);
}

test "conflictResolve: dry_run leaves the file byte-identical" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = CONFLICT });
    const r = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .head, .dry_run = true });
    try testing.expect(r == .resolved and r.resolved.dry_run);
    const got = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(1024));
    defer gpa.free(got);
    try testing.expectEqualStrings(CONFLICT, got);
}

test "validate: a regex that cannot be trusted is a refusal, one that is fine is compiled once and applied" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    var out: [3]Outcome = undefined;
    var res = try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .op = .regex, .find = "\\1", .replace = "x" },
        .{ .file = "a.txt", .op = .regex, .find = "[z-a]", .replace = "x" },
        .{ .file = "a.txt", .op = .regex, .find = "[^\\n]+", .replace = "L", .count = 2 },
    } }, &out);
    defer {
        for (res.files.items) |f| gpa.free(f.data);
        res.files.deinit(gpa);
    }
    try testing.expect(!res.ok);
    try testing.expect(!out[0].ok and std.mem.indexOf(u8, out[0].note, "unsupported") != null);
    try testing.expectEqualStrings("malformed pattern", out[1].note);
    try testing.expect(out[2].ok);
    try testing.expectEqualStrings("L\nL\n", res.files.items[0].data);
}

test "validate: a pattern that exhausts the step budget is refused, not hung on" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(big);
    @memset(big, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = big });
    var out: [1]Outcome = undefined;
    var res = try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "big.txt", .op = .regex, .find = "[^;]*NOPE", .replace = "x", .count = 0 },
    } }, &out);
    defer {
        for (res.files.items) |f| gpa.free(f.data);
        res.files.deinit(gpa);
    }
    try testing.expect(!res.ok);
    try testing.expect(std.mem.indexOf(u8, out[0].note, "too complex") != null);
}
