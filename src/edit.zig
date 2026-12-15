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
const builtin = @import("builtin");
const rx = @import("rx.zig");

/// The CLI's exit codes, appended to the top-level usage and to every verb help that can write.
pub const exit_legend =
    "exit: 0 ok | 1 refused, nothing written | 2 usage | 3 write failed, the tree may be partly changed";

pub const Op = enum { replace, insert_after, insert_before, delete, append, regex, replace_between };

/// One edit against one file or, with a `.glob` target, against every file the glob discovers -- see
/// `Edit.target`. `count` is the REQUIRED number of matches: the run fails unless the anchor
/// matches exactly this many times. Default 1. `count = 0` is not "any" -- it is a genuine assertion
/// that the anchor is absent, which makes an idempotence check expressible.
///
/// This is the typed, internal shape: the target is a `Target`, so "both of file/glob" and "neither"
/// cannot be represented. The JSON-facing shape an agent writes is `PlanEdit`, converted once by
/// `editOf`.
pub const Edit = struct {
    /// Target file, or a file-discovery glob in place of a literal one (docs/design.md's `--glob`).
    /// A `.glob` is expanded into one concrete `.file` `Edit` per matched file BEFORE validation
    /// runs, so `validate` only ever sees `.file` -- see `Target` for why that makes `count` per-file
    /// automatically, with no separate code path.
    target: Target,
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

    /// The concrete file an expanded edit targets. Only `validate` and the write pass call this, and
    /// only on edits `expandGlobs` produced, which are all `.file`.
    fn file(e: Edit) []const u8 {
        return e.target.file;
    }
};

/// The JSON-facing edit: what a plan file or an MCP call spells. Exactly one of `file` / `glob` is
/// non-empty; `editOf` turns the pair into an `Edit`'s `Target` once, so nothing past the parse
/// boundary re-checks it.
pub const PlanEdit = struct {
    file: []const u8 = "",
    glob: []const u8 = "",
    op: Op = .replace,
    find: []const u8 = "",
    until: []const u8 = "",
    replace: []const u8 = "",
    count: usize = 1,
};

/// A plan as the JSON an agent writes it.
pub const PlanJson = struct { edits: []const PlanEdit };

/// `pe` as a typed `Edit`: `file`/`glob` resolved into a `Target` (empty string means unset).
pub fn editOf(pe: PlanEdit) EditTargetError!Edit {
    return .{
        .target = try resolveTarget(
            if (pe.file.len != 0) pe.file else null,
            if (pe.glob.len != 0) pe.glob else null,
        ),
        .op = pe.op,
        .find = pe.find,
        .until = pe.until,
        .replace = pe.replace,
        .count = pe.count,
    };
}

/// `pj` as a typed `Plan` (the edits slice is allocated from `arena`).
pub fn planOf(arena: Allocator, pj: PlanJson) (EditTargetError || Allocator.Error)!Plan {
    const edits = try arena.alloc(Edit, pj.edits.len);
    for (pj.edits, edits) |pe, *e| e.* = try editOf(pe);
    return .{ .edits = edits };
}

pub const Plan = struct { edits: []const Edit };

/// The line-ending convention of a text: how its newlines end. `none` has no newline at all; `mixed`
/// has both CRLF and bare LF (a lone CR is not a newline here). The one classifier: `translateTo`
/// reads the file with it and the docs' rule names these four.
pub const Ending = enum { none, lf, crlf, mixed };

const EndingCounts = struct { crlf: usize = 0, lf: usize = 0 };

fn countEndings(text: []const u8) EndingCounts {
    var c: EndingCounts = .{};
    for (text, 0..) |b, i| {
        if (b != '\n') continue;
        if (i > 0 and text[i - 1] == '\r') c.crlf += 1 else c.lf += 1;
    }
    return c;
}

pub fn endingOf(text: []const u8) Ending {
    const c = countEndings(text);
    if (c.crlf == 0 and c.lf == 0) return .none;
    if (c.lf == 0) return .crlf;
    if (c.crlf == 0) return .lf;
    return .mixed;
}

const Translation = union(enum) {
    /// Written byte for byte: no newline in it, a file with no newline, or already the file's ending.
    verbatim,
    /// A gpa-owned rewrite, with the note that records it in the outcome.
    translated: struct { text: []u8, note: []const u8 },
    /// The edit is refused, with this note.
    refused: []const u8,
};

/// Make `to` (an edit's replacement, inserted or appended text) follow the line ending of the text
/// it is written into, or refuse (design.md "Line endings"). Never silent: a rewrite carries a note.
fn translateTo(gpa: Allocator, file: Ending, to: []const u8) Allocator.Error!Translation {
    const t = countEndings(to);
    if (t.crlf == 0 and t.lf == 0) return .verbatim;
    if (t.crlf != 0 and t.lf != 0) return .{ .refused = "replacement text mixes CRLF and LF line endings -- refused, not guessed" };
    switch (file) {
        .none => return .verbatim,
        .mixed => return .{ .refused = "file has mixed CRLF and LF line endings and the replacement text contains a newline, so there is no ending to follow -- refused" },
        .lf => {
            if (t.crlf == 0) return .verbatim;
            return .{ .translated = .{ .text = try std.mem.replaceOwned(u8, gpa, to, "\r\n", "\n"), .note = "replacement CRLF line endings translated to the file's LF" } };
        },
        .crlf => {
            if (t.lf == 0) return .verbatim;
            return .{ .translated = .{ .text = try std.mem.replaceOwned(u8, gpa, to, "\n", "\r\n"), .note = "replacement LF line endings translated to the file's CRLF" } };
        },
    }
}

/// Number of `\r` not followed by `\n`.
fn strayCrs(text: []const u8) usize {
    var n: usize = 0;
    for (text, 0..) |b, i| {
        if (b == '\r' and !(i + 1 < text.len and text[i + 1] == '\n')) n += 1;
    }
    return n;
}

/// Did an edit turn an LF or CRLF file (`before`) into a mixed one, or cut a CR off its LF (a lone CR
/// left behind, whatever the result's class: a file whose every LF was eaten still has the CRs)? A
/// file that was already mixed or newline-free is not judged.
fn endingMangled(before: Ending, cur: []const u8, next: []const u8) bool {
    if (before != .lf and before != .crlf) return false;
    if (endingOf(next) == .mixed) return true;
    return strayCrs(next) > strayCrs(cur);
}

/// A regex replacement's `$` syntax, the only interpreted text of any op: `$&` is the matched bytes,
/// `$$` a literal `$`, anything else after a `$` (or a trailing `$`) is a refusal -- never a literal,
/// so a habitual `$1` is an error rather than a silent "$1". Returns the refusal note, or null.
fn templateError(to: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, to, i, '$')) |d| {
        if (d + 1 >= to.len or (to[d + 1] != '&' and to[d + 1] != '$'))
            return "regex replacement: `$` must be `$&` (the matched text) or `$$` (a literal $); capture groups ($1) are not supported -- refused";
        i = d + 2;
    }
    return null;
}

/// Append regex replacement `to` (already validated by `templateError`) with `$&` expanded to
/// `matched` and `$$` to `$`. The matched bytes are the file's own and are inserted verbatim: the
/// line-ending translation (`translateTo`) applied to the literal text of `to` before this.
fn appendExpanded(gpa: Allocator, out: *std.ArrayList(u8), to: []const u8, matched: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, to, i, '$')) |d| {
        try out.appendSlice(gpa, to[i..d]);
        // `templateError` refuses anything else first; an invalid template reaching here (the
        // outcome's sites on a refused edit) shows the `$` as written rather than reading past `to`.
        if (d + 1 < to.len and to[d + 1] == '&') {
            try out.appendSlice(gpa, matched);
        } else if (d + 1 < to.len and to[d + 1] == '$') {
            try out.append(gpa, '$');
        } else {
            // Invalid: show the `$` as written and go on from the next byte, which is kept.
            try out.append(gpa, '$');
            i = d + 1;
            continue;
        }
        i = d + 2;
    }
    try out.appendSlice(gpa, to[i..]);
}

/// The most sites one `Outcome` lists. The one home of the cap (docs/server.md "Per-tool facts",
/// `sites` on the `edt_*` rows, asserted by `tool_facts.zig`): a glob of thousands of matches stays
/// bounded, and `Outcome.sites_truncated` counts what was left out.
pub const max_sites = 20;

/// One match of an edit, located in the text the edit ACTUALLY RAN ON: for a second edit on a file an
/// earlier edit of the same plan already changed, that is the earlier edit's output, not the file on
/// disk. `before` and `after` are `previewAlloc` previews (whitespace collapsed, cut near 72 bytes with
/// a trailing `...`; `(empty)` for nothing, `(whitespace: N bytes)` for whitespace only), `truncated` says either was cut.
pub const Site = struct {
    /// 1-based line (a line ends at LF, so a CRLF file counts the same as an LF one).
    line: usize,
    /// 1-based byte column within that line.
    col: usize,
    /// The matched span; for `replace_between`, the interior between the anchors (the part replaced),
    /// located at the start anchor.
    before: []const u8,
    /// What the span becomes (for the insert ops, the anchor plus the inserted text).
    after: []const u8,
    truncated: bool = false,
};

pub const Outcome = struct {
    file: []const u8,
    matches: usize,
    required: usize,
    ok: bool,
    note: []const u8 = "",
    /// One per match (per REGION for `replace_between`; none for `append`), in file order, at most
    /// `max_sites`. Present on a refusal too, so a count mismatch shows where the matches are.
    sites: []const Site = &.{},
    /// Matches beyond `max_sites` that `sites` leaves out.
    sites_truncated: usize = 0,
};

fn freeSiteList(gpa: Allocator, sites: []const Site) void {
    for (sites) |s| {
        gpa.free(s.before);
        gpa.free(s.after);
    }
    gpa.free(sites);
}

fn freeOutcomes(gpa: Allocator, outcomes: []const Outcome) void {
    for (outcomes) |o| freeSiteList(gpa, o.sites);
    gpa.free(outcomes);
}

const SiteList = struct { items: []const Site, truncated: usize };

/// Maps ascending byte offsets of `src` to line/column in one pass over the text.
const Locator = struct {
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    line_start: usize = 0,

    fn at(l: *Locator, off: usize) struct { line: usize, col: usize } {
        for (l.src[l.pos..off], l.pos..) |c, i| {
            if (c == '\n') {
                l.line += 1;
                l.line_start = i + 1;
            }
        }
        l.pos = off;
        return .{ .line = l.line, .col = off - l.line_start + 1 };
    }
};

/// Append one site at offset `start`, matched text `before`, replaced by `after_a ++ after_b`.
fn pushSite(gpa: Allocator, list: *std.ArrayList(Site), loc: *Locator, start: usize, before_text: []const u8, after_a: []const u8, after_b: []const u8) Allocator.Error!void {
    const pos = loc.at(start);
    var cut_before = false;
    var cut_after = false;
    const before = try previewCapped(gpa, before_text, &cut_before);
    errdefer gpa.free(before);
    const joined = try std.mem.concat(gpa, u8, &.{ after_a, after_b });
    defer gpa.free(joined);
    const after = try previewCapped(gpa, joined, &cut_after);
    errdefer gpa.free(after);
    try list.append(gpa, .{ .line = pos.line, .col = pos.col, .before = before, .after = after, .truncated = cut_before or cut_after });
}

/// The first `max_sites` sites of `e` in `src`, given its `total` match count (already computed).
/// Mirrors `applyToBuf`'s traversal so a site is a span that edit really rewrites.
fn collectSites(gpa: Allocator, src: []const u8, e: Edit, re: ?rx.Regex, total: usize) (rx.Error || Allocator.Error)!SiteList {
    if (e.op == .append or total == 0) return .{ .items = &.{}, .truncated = 0 };
    var list: std.ArrayList(Site) = .empty;
    errdefer {
        for (list.items) |s| {
            gpa.free(s.before);
            gpa.free(s.after);
        }
        list.deinit(gpa);
    }
    var loc: Locator = .{ .src = src };
    switch (e.op) {
        .append => unreachable,
        .replace_between => {
            var regions = try regionsOf(gpa, src, e.find, e.until);
            defer regions.deinit(gpa);
            for (regions.items) |r| {
                if (list.items.len == max_sites) break;
                try pushSite(gpa, &list, &loc, r.start, src[r.s_end..r.e_start], e.replace, "");
            }
        },
        .regex => {
            var budget: rx.Budget = .{};
            var walk: rx.Walker = .{ .re = re.?, .hay = src, .budget = &budget };
            while (list.items.len < max_sites) {
                const m = (try walk.next()) orelse break;
                var expanded: std.ArrayList(u8) = .empty;
                defer expanded.deinit(gpa);
                try appendExpanded(gpa, &expanded, e.replace, src[m.start..m.end]);
                try pushSite(gpa, &list, &loc, m.start, src[m.start..m.end], expanded.items, "");
            }
        },
        .replace, .delete, .insert_after, .insert_before => {
            var i: usize = 0;
            while (list.items.len < max_sites) {
                const at = std.mem.findPos(u8, src, i, e.find) orelse break;
                const end = at + e.find.len;
                const m = src[at..end];
                switch (e.op) {
                    .replace => try pushSite(gpa, &list, &loc, at, m, e.replace, ""),
                    .delete => try pushSite(gpa, &list, &loc, at, m, "", ""),
                    .insert_after => try pushSite(gpa, &list, &loc, at, m, e.find, e.replace),
                    .insert_before => try pushSite(gpa, &list, &loc, at, m, e.replace, e.find),
                    else => unreachable,
                }
                i = end;
            }
        },
    }
    const items = try list.toOwnedSlice(gpa);
    return .{ .items = items, .truncated = total -| items.len };
}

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
fn matchCount(gpa: Allocator, src: []const u8, e: Edit, re: ?rx.Regex) (rx.Error || Allocator.Error)!usize {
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
fn regionsOf(gpa: Allocator, src: []const u8, find: []const u8, until: []const u8) Allocator.Error!std.ArrayList(Region) {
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
fn applyToBuf(gpa: Allocator, src: []const u8, e: Edit, re: ?rx.Regex) (rx.Error || Allocator.Error)![]u8 {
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
        var walk: rx.Walker = .{ .re = re.?, .hay = src, .budget = &budget };
        var copied: usize = 0;
        while (try walk.next()) |m| {
            try out.appendSlice(gpa, src[copied..m.start]);
            try appendExpanded(gpa, &out, e.replace, src[m.start..m.end]);
            copied = m.end;
        }
        try out.appendSlice(gpa, src[copied..]);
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

/// What `validate` can fail with beyond a refusal (which is data in `Outcome`): reading a file that
/// exists but cannot be read, or running out of memory. Pattern-level failures never reach here.
pub const ValidateError = Io.Dir.ReadFileAllocError;

pub const ValidateResult = struct {
    ok: bool,
    /// Final content for every distinct file the plan touched, one entry per file, in first-seen
    /// order. Only meaningful -- and the only thing `apply` ever writes to disk -- when `ok`. The
    /// caller frees each `.data` and then `files.deinit(gpa)`.
    files: std.ArrayList(FileResult),
};

/// The refusal note for a pattern-level failure. `rx.Error` is exactly the pattern-level set, so an
/// allocation or I/O error can never be dressed up as a bad pattern: callers split `OutOfMemory` off
/// before calling this.
fn patternNote(err: rx.Error) []const u8 {
    return switch (err) {
        error.UnsupportedPattern => "pattern uses groups/alternation/{m,n}/backreferences/unknown escapes -- unsupported, refused not guessed",
        error.BadPattern => "malformed pattern",
        error.TooComplex => "pattern too complex for this input (search step budget exhausted) -- refused",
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
fn validate(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) ValidateError!ValidateResult {
    std.debug.assert(out.len >= plan.edits.len);
    var bufs: std.array_hash_map.String([]u8) = .empty;
    defer bufs.deinit(gpa);
    errdefer for (bufs.values()) |v| gpa.free(v);
    var all_ok = true;

    for (plan.edits, 0..) |e, idx| {
        const file = e.file();
        const cur: []const u8 = bufs.get(file) orelse got: {
            const loaded = dir.readFileAlloc(io, file, gpa, .limited(64 << 20)) catch |err| {
                if (err == error.FileNotFound) {
                    out[idx] = .{ .file = file, .matches = 0, .required = e.count, .ok = false, .note = "file not found" };
                    all_ok = false;
                    continue;
                }
                return err;
            };
            bufs.put(gpa, file, loaded) catch |put_err| {
                gpa.free(loaded);
                return put_err;
            };
            break :got loaded;
        };
        // A regex is compiled once per edit and shared by the count and the rewrite below.
        var re: ?rx.Regex = null;
        defer if (re) |*r| r.deinit(gpa);
        const refusal: ?[]const u8 = refuse: {
            if (e.op == .regex) {
                re = rx.compile(gpa, e.find) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |pe| break :refuse patternNote(pe),
                };
            }
            break :refuse null;
        };
        if (refusal) |note| {
            out[idx] = .{ .file = file, .matches = 0, .required = e.count, .ok = false, .note = note };
            all_ok = false;
            continue;
        }
        const n = matchCount(gpa, cur, e, re) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |pe| {
                out[idx] = .{ .file = file, .matches = 0, .required = e.count, .ok = false, .note = patternNote(pe) };
                all_ok = false;
                continue;
            },
        };
        // The replacement follows the line ending of the text it lands in (`translateTo`), so no edit
        // writes a mix. `eff` is `e` with that text; the originals stay the caller's.
        var eff = e;
        var note: []const u8 = "";
        var refused_eol = false;
        const owned_to: ?[]u8 = switch (try translateTo(gpa, endingOf(cur), e.replace)) {
            .verbatim => null,
            .translated => |t| blk: {
                eff.replace = t.text;
                note = t.note;
                break :blk t.text;
            },
            .refused => |msg| blk: {
                note = msg;
                refused_eol = true;
                break :blk null;
            },
        };
        defer if (owned_to) |b| gpa.free(b);
        // An invalid `$` template is the headline, but the edit is still counted and sited below.
        if (e.op == .regex) if (templateError(e.replace)) |m| {
            note = m;
            refused_eol = true;
        };
        const ok = (n == e.count) and !refused_eol;
        // Sites are located in `cur`, the text this edit runs on (an earlier same-file edit's output).
        const sites = collectSites(gpa, cur, eff, re, n) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |pe| {
                out[idx] = .{ .file = file, .matches = n, .required = e.count, .ok = false, .note = patternNote(pe) };
                all_ok = false;
                continue;
            },
        };
        out[idx] = .{ .file = file, .matches = n, .required = e.count, .ok = ok, .note = note, .sites = sites.items, .sites_truncated = sites.truncated };
        if (!ok) {
            all_ok = false;
            continue; // a non-matching edit never folds in; this file's buffer is left as-is
        }
        // A regex that matched `count` times in `matchCount` can still exhaust the step budget while
        // rewriting; that is the same refusal, not an error.
        const next = applyToBuf(gpa, cur, eff, re) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |pe| {
                out[idx].ok = false;
                out[idx].note = patternNote(pe);
                all_ok = false;
                continue;
            },
        };
        // Whatever a match span ate, an LF or CRLF file never comes out mixed or with a CR cut from its
        // LF (a `\s*$` or `[^\n]*$` that swallowed a line ending's half).
        if (endingMangled(endingOf(cur), cur, next)) {
            gpa.free(next);
            out[idx].ok = false;
            out[idx].note = "edit would split or break a line ending (a match consumed part of a CRLF, or left the file with mixed line endings) -- refused";
            all_ok = false;
            continue;
        }
        gpa.free(cur);
        try bufs.put(gpa, file, next);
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
///
/// A `.glob` supports `*` within one path segment and `**` matching zero or more whole segments (so
/// it crosses directories); no `?`, no classes, no brace expansion -- the same evidence-minimal-subset
/// stance as the regex op. RULING: `count` is enforced PER FILE, not aggregated. Expansion turns one
/// glob-edit into N ordinary file-edits sharing the same op/find/until/replace/count, and the EXISTING
/// whole-plan atomicity (one edit's count wrong fails everything, nothing written) then makes per-file
/// strictness fall out for free -- an aggregate count would let a zero-match file hide behind a
/// two-match file, which is exactly the silent-wrong `count` exists to prevent. A glob matching zero
/// files is itself a refusal (the "silently doing nothing" failure class), never a silent no-op.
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

/// Everything `apply` (and so `simpleEdit`) can fail with BEFORE any file is written: a refusal is
/// data in `ApplyResult`, a failed write is `ApplyResult.write_failed`, and neither appears here.
pub const ApplyError = error{
    /// The plan has no edits at all.
    NoEdits,
} || EditTargetError || GlobError || ValidateError;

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
/// never a silent no-op (see `Target`'s doc comment).
pub const EmptyGlob = struct { pattern: []const u8 };

/// A file's write failed partway through `apply`'s final pass. Validation had already passed, so
/// this is an I/O failure (out of space, permissions, a vanished directory), never a refusal.
pub const WriteFailure = struct {
    /// The file whose write failed. It is unchanged: each file is replaced whole or not at all.
    file: []const u8,
    err: WriteError,
    /// This file's temp file, when removing it after the failure ALSO failed. Reported rather than
    /// swallowed so the caller can tell the user what to delete.
    leftover_temp: ?[]const u8 = null,
};

pub const ApplyResult = struct {
    /// True iff every edit (after glob expansion) validated, no glob matched zero files, and (unless
    /// `dry_run`) every file was written. When false because of a refusal, `files_written` is empty and
    /// nothing was written to disk; when false because `write_failed` is set, `files_written` lists
    /// the files already replaced -- the plan is half applied, and the caller must say so.
    ok: bool,
    /// True iff `ApplyOptions.dry_run` was set. `ok` may still be true under a dry run, meaning the
    /// plan WOULD have applied cleanly -- but nothing was written either way.
    dry_run: bool,
    /// One entry per edit after glob expansion (never one per unexpanded glob-edit). Empty when the
    /// plan expanded to zero edits (every edit was an empty glob).
    outcomes: []const Outcome,
    /// Glob patterns that matched zero files.
    empty_globs: []const EmptyGlob,
    /// Paths actually written to disk, in the order `validate` folded them. Empty on a refusal or a
    /// `dry_run`; on a `write_failed` it is the files written before the failure. This list is the
    /// ONLY thing that ever touched the filesystem for this call.
    files_written: []const []const u8,
    /// Set when preparing a file failed -- read-only, a read-only directory, no space for the temp, any
    /// error before the first rename. `apply` is TWO-PHASE: phase 1 creates, writes and chmods a temp
    /// for EVERY file and deletes them all on any failure, so this is a refusal: `ok == false`, nothing
    /// written, the failing file and error named.
    stage_failed: ?WriteFailure = null,
    /// Temp files that could not be removed after a failure (the failing file's own is in its
    /// `WriteFailure.leftover_temp`). Empty in the normal case.
    leftover_temps: []const []const u8 = &.{},
    /// Set when a RENAME failed partway through phase 2 (the only step that can leave a partial tree); the files after `write_failed.file` in
    /// `validate`'s order were not attempted. Atomicity is per FILE (temp file plus rename), never
    /// across files, so this is the one way an apply can leave the tree partly changed -- and it says
    /// exactly which files changed.
    write_failed: ?WriteFailure = null,
    /// A file name a glob expanded to, or a note, was not valid UTF-8 and has U+FFFD in place of each
    /// invalid sequence -- set by the MCP front end's `mcp.jsonText`, never by this module.
    lossy: bool = false,
    /// Free what `apply` allocated from `gpa` for this result: the outcomes (with their sites), the empty-glob list and
    /// the two path lists, each exactly sized. NOT the strings they point at (glob-matched file names,
    /// temp paths): those are `gpa`'s too, and an arena -- the CLI's and the MCP server's way -- frees
    /// everything at once. A caller on a real allocator that needs them freed one by one frees each
    /// `leftover_temps` entry and the glob-matched `files_written` entries itself.
    pub fn deinit(r: ApplyResult, gpa: Allocator) void {
        freeOutcomes(gpa, r.outcomes);
        gpa.free(r.empty_globs);
        gpa.free(r.files_written);
        gpa.free(r.leftover_temps);
    }
};

/// Apply a plan atomically: expand every `glob` edit, validate every edit's anchor count (chaining
/// same-file edits against each other's output -- see `validate`'s doc comment), and write each
/// distinct file's final content exactly once, but ONLY if every edit validated and no glob matched
/// zero files. This is the same validate-before-write path `main.zig`'s `main` used to run inline;
/// moving it here changes nothing about WHEN a byte reaches disk, only that the caller now gets a
/// typed `ApplyResult` instead of stdout text and an exit code.
///
/// WRITES are atomic PER FILE (`writeFileAtomic`: temp file in the same directory, then rename, mode
/// kept), never across files: a failure on file 2 of 3 leaves file 1 replaced and files 2 and 3
/// byte-identical to before, and the result reports it as `write_failed` with `files_written` naming
/// file 1. No file is ever left truncated or half written.
///
/// Caller-allocator note: this function frees exactly the intermediate memory it can PROVE nothing
/// downstream still needs (validated file buffers once written or discarded, the glob-expansion
/// ArrayList spines) -- everything reachable from the returned `ApplyResult` (outcome/empty-glob
/// entries, and every file path in `files_written`, some of which are `globFiles`-allocated strings)
/// is left for the caller. `main.zig` never frees these explicitly because it runs `gpa` as a
/// per-invocation arena; a caller that is NOT a short-lived CLI process (a long-running MCP server)
/// must pick its own allocation strategy for each call -- an arena scoped to the call is the natural
/// fit, matching the CLI, but that choice belongs to 01M2G69M9, not to this module.
pub fn apply(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, opts: ApplyOptions) ApplyError!ApplyResult {
    if (plan.edits.len == 0) return error.NoEdits;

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
    errdefer empty_globs.deinit(gpa);
    for (expansion.empty.items) |pat| try empty_globs.append(gpa, .{ .pattern = pat });

    var outcomes: []Outcome = &.{};
    errdefer freeOutcomes(gpa, outcomes);
    var vres: ValidateResult = .{ .ok = true, .files = .empty };
    if (expanded.edits.len != 0) {
        outcomes = try gpa.alloc(Outcome, expanded.edits.len);
        // `validate` fills every entry, but an error part way must find the rest freeable.
        @memset(outcomes, .{ .file = "", .matches = 0, .required = 0, .ok = false });
        vres = try validate(io, gpa, dir, expanded, outcomes);
    }
    // The validated per-file buffers are only ever needed up to the last write; whatever the path out
    // of here -- refusal, dry run, success, an error -- they are freed exactly once.
    defer {
        for (vres.files.items) |fr| gpa.free(fr.data);
        vres.files.deinit(gpa);
    }
    const all_ok = expansion.empty.items.len == 0 and vres.ok;

    // Two names in the plan that are one real file (a symlink and its target, `a` and `d/../a`) are
    // refused -- for a dry run too, which must not say ok to a plan the real apply refuses.
    if (all_ok) if (try findAlias(io, gpa, dir, vres.files.items)) |alias| {
        return .{
            .ok = false,
            .dry_run = opts.dry_run,
            .outcomes = outcomes,
            .empty_globs = try empty_globs.toOwnedSlice(gpa),
            .files_written = &.{},
            .stage_failed = alias,
        };
    };

    if (!all_ok or opts.dry_run) {
        // Refused, or a dry run that WOULD have applied cleanly -- either way nothing is written.
        return .{
            .ok = all_ok,
            .dry_run = opts.dry_run,
            .outcomes = outcomes,
            .empty_globs = try empty_globs.toOwnedSlice(gpa),
            .files_written = &.{},
        };
    }

    // TWO PHASES. Phase 1 stages a temp (created, written, chmodded) for EVERY file; any failure --
    // read-only file or directory, no space, out of memory, anything -- deletes every temp and refuses
    // the whole plan with nothing written. Phase 2 only renames, so a rename failure is the one thing
    // that can leave a partial tree.
    //
    // Every list phase 2 appends to is sized BEFORE the first rename, so the loop itself cannot fail
    // on memory. What allocates after it is the final exact-size `toOwnedSlice` of each list: on a full
    // success that allocates nothing (the list is already full); after a failure it shrinks an existing
    // allocation, which an allocator does in place. It is a `try`, not a fallback to a wrong-sized
    // slice, so the only way to lose the report is an allocator that fails a shrink.
    const nfiles = vres.files.items.len;
    const empty_slice = try empty_globs.toOwnedSlice(gpa);
    errdefer gpa.free(empty_slice);
    var staged: std.ArrayList(Staged) = .empty;
    defer staged.deinit(gpa);
    try staged.ensureTotalCapacityPrecise(gpa, nfiles);
    var leftovers: std.ArrayList([]const u8) = .empty;
    defer leftovers.deinit(gpa);
    try leftovers.ensureTotalCapacityPrecise(gpa, nfiles);
    var written: std.ArrayList([]const u8) = .empty;
    defer written.deinit(gpa);
    try written.ensureTotalCapacityPrecise(gpa, nfiles);

    var stage_failure: ?WriteFailure = null;
    for (vres.files.items) |fr| {
        if (stage_failure != null) break;
        var left: ?[]const u8 = null;
        const st = stageFile(io, gpa, dir, fr.file, fr.data, &left) catch |err| {
            // Out of memory is a stage failure like any other: the temps made so far are removed
            // below and any that cannot be are reported, never dropped.
            stage_failure = .{ .file = fr.file, .err = err, .leftover_temp = left };
            break;
        };
        staged.appendAssumeCapacity(st);
    }
    if (stage_failure != null) {
        for (staged.items) |st| discardStaged(io, gpa, st, &leftovers);
        return .{
            .ok = false,
            .dry_run = false,
            .outcomes = outcomes,
            .empty_globs = empty_slice,
            .files_written = &.{},
            .stage_failed = stage_failure,
            .leftover_temps = try leftovers.toOwnedSlice(gpa),
        };
    }

    var failure: ?WriteFailure = null;
    for (staged.items) |st| {
        if (failure != null) {
            discardStaged(io, gpa, st, &leftovers);
            continue;
        }
        commitStaged(io, st) catch |err| {
            var left: ?[]const u8 = null;
            discardTemp(io, gpa, st.dir, st.tmp, &left);
            gpa.free(st.path);
            failure = .{ .file = st.target_name, .err = err, .leftover_temp = left };
            continue;
        };
        written.appendAssumeCapacity(st.target_name);
        gpa.free(st.tmp);
        gpa.free(st.path);
    }
    const files_written = try written.toOwnedSlice(gpa);
    errdefer gpa.free(files_written);
    return .{
        .ok = failure == null,
        .dry_run = false,
        .outcomes = outcomes,
        .empty_globs = empty_slice,
        .files_written = files_written,
        .write_failed = failure,
        .leftover_temps = try leftovers.toOwnedSlice(gpa),
    };
}

/// The ops the CLI's simple verbs (as opposed to `apply --plan`) support -- `insert_after`,
/// `insert_before` and `delete` are JSON-plan-only, unchanged from before the split.
pub const SimpleOp = enum { replace, regex, append, replace_between };

pub const SimpleEditArgs = struct {
    op: SimpleOp,
    file: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    /// Not applicable to `.append` (`ArgNotApplicable`). `null` means "not given at all" -- distinct
    /// from `""` (given but empty), which is NOT a `MissingFind` refusal, matching the pre-split
    /// CLI's own null-check (an empty `--find ""` falls through to the ordinary anchor-count refusal
    /// instead).
    find: ?[]const u8 = null,
    /// Only for `.replace_between` (`ArgNotApplicable` otherwise); same null-vs-empty distinction as
    /// `find`.
    until: ?[]const u8 = null,
    replace: []const u8 = "",
    /// Defaults to 1, same as `Edit.count`. Not applicable to `.append` (`ArgNotApplicable`): there is
    /// no anchor to assert a count against, and silently forcing it to 1 would swallow `count = 0`.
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
    /// A `find`, `until` or `count` was given to an op that has no such argument. Silently ignoring
    /// an argument that cannot apply is the anti-pattern this tool exists to refuse.
    ArgNotApplicable,
} || EditTargetError || ApplyError;

/// Sugar for a one-edit `apply` plan -- the desugaring the CLI's `replace`/`regex`/`append`/
/// `replace_between` verbs already did before the split, now reusable by any typed caller. It
/// desugars into the exact same `apply` path, so it cannot be used to skip validation.
pub fn simpleEdit(io: Io, gpa: Allocator, dir: Io.Dir, args: SimpleEditArgs) SimpleEditError!ApplyResult {
    const target = try resolveTarget(args.file, args.glob);
    if (args.op != .append and args.find == null) return error.MissingFind;
    if (args.op == .replace_between and args.until == null) return error.MissingUntil;
    if (args.op == .append and (args.find != null or args.count != null)) return error.ArgNotApplicable;
    if (args.op != .replace_between and args.until != null) return error.ArgNotApplicable;

    const edit: Edit = .{
        .target = target,
        .op = switch (args.op) {
            .replace => .replace,
            .regex => .regex,
            .append => .append,
            .replace_between => .replace_between,
        },
        .find = args.find orelse "",
        .until = args.until orelse "",
        .replace = args.replace,
        .count = args.count orelse 1,
    };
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

// ---- atomic per-file write -----------------------------------------------------------------------

pub const WriteError = Io.Dir.StatFileError || Io.File.OpenError || Io.File.SetPermissionsError ||
    Io.File.Writer.Error || Io.Dir.RenameError || Io.Dir.RealPathFileError || error{
    /// The existing file cannot be opened for writing (no write bit; on Windows the read-only
    /// attribute). Replacing it by rename would succeed where an in-place write would not -- std's
    /// rename even ignores the Windows attribute -- so it is refused: a read-only file is a statement
    /// the writer must honour, not route around.
    ReadOnlyFile,
    /// Every randomly chosen temp name was already taken.
    TempNameExhausted,
    /// Two names in one plan are the same real file (a symlink and its target, `a` and `d/../a`).
    /// Validation chains edits per literal name, so staging both would rename two different results
    /// onto one file and lose the first edit; the plan is refused instead.
    AliasedTarget,
    OutOfMemory,
};

const max_tmp_attempts = 8;

/// `Permissions.readOnly`/`setReadOnly` do not compile on Windows in Zig 0.17.1 (they name
/// `windows.FILE_ATTRIBUTE_READONLY`, which no longer exists), so the attribute is read and written
/// through `FILE.ATTRIBUTE` directly there. `Stat.permissions` is always `.default_file` on Windows in
/// that release, so for a stat'ed file this is false there today (the probe open in `writeFileAtomic`
/// is what catches the attribute); it is right once std fills it in.
fn permsReadOnly(p: Io.File.Permissions) bool {
    if (builtin.os.tag == .windows) return p.toAttributes().READONLY;
    return p.readOnly();
}

fn permsWithReadOnly(p: Io.File.Permissions, read_only: bool) Io.File.Permissions {
    if (builtin.os.tag == .windows) {
        var a = p.toAttributes();
        a.READONLY = read_only;
        return @fromBackingInt(@intCast(@as(std.os.windows.DWORD, @bitCast(a))));
    }
    return p.setReadOnly(read_only);
}

/// Where a write to `sub_path` really lands, and what it must carry: a symlink is resolved to its
/// real target (so the link survives), and the existing file's permissions are read.
const WriteTarget = struct {
    dir: Io.Dir,
    path: []const u8,
    permissions: Io.File.Permissions,
};

/// Resolve `sub_path` and refuse a file that cannot be written. Two checks, because neither alone is
/// portable: the mode bits (which also bind root, who can open anything) and a probe open for write
/// (the only reliable answer on Windows, where std's `stat` does not report the read-only attribute).
/// The probe does not truncate. `real_buf` backs `path` when a symlink was resolved. This is what
/// `apply` runs for every file before the first rename.
fn checkWritable(io: Io, dir: Io.Dir, sub_path: []const u8, real_buf: []u8) WriteError!WriteTarget {
    var t: WriteTarget = .{ .dir = dir, .path = sub_path, .permissions = undefined };
    const lst = try dir.statFile(io, sub_path, .{ .follow_symlinks = false });
    if (lst.kind == .sym_link) {
        const n = try dir.realPathFile(io, sub_path, real_buf);
        t.dir = Io.Dir.cwd();
        t.path = real_buf[0..n];
    }
    const st = try t.dir.statFile(io, t.path, .{});
    t.permissions = st.permissions;
    if (permsReadOnly(st.permissions)) return error.ReadOnlyFile;
    if (t.dir.openFile(io, t.path, .{ .mode = .write_only })) |probe| {
        probe.close(io);
    } else |e| switch (e) {
        error.AccessDenied => return error.ReadOnlyFile,
        else => return e,
    }
    return t;
}

/// Test-only fault: when nonzero, the Nth `commitStaged` from now fails at its rename -- after the
/// temp file exists -- with `NoSpaceLeft`, so both the cleanup path and a mid-pass failure are
/// exercised. Comptime-gated: outside a test build this is `void` and the check compiles away.
var test_fail_rename_countdown: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {};

/// Test-only fault: `discardTemp` behaves as if the delete failed. Comptime-gated like the rename one.
var test_fail_delete: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// One file's replacement, prepared but not yet visible: the temp is written, so only a rename
/// remains. Owns `path` and `tmp` (both `gpa`'s).
const Staged = struct {
    dir: Io.Dir,
    /// Where the rename lands: the file's real path (a symlink is resolved, so the link survives).
    path: []u8,
    tmp: []u8,
    /// The name the caller asked for, for reports.
    target_name: []const u8,
};

const StageError = WriteError || Allocator.Error;

/// Remove `tmp`; if that fails, hand the path to `leftover` (ownership moves) instead of dropping it.
fn discardTemp(io: Io, gpa: Allocator, dir: Io.Dir, tmp: []u8, leftover: *?[]const u8) void {
    if (comptime builtin.is_test) {
        if (test_fail_delete) { // the temp really stays on disk, as if the delete had failed
            leftover.* = tmp;
            return;
        }
    }
    dir.deleteFile(io, tmp) catch {
        leftover.* = tmp;
        return;
    };
    gpa.free(tmp);
}

fn discardStaged(io: Io, gpa: Allocator, st: Staged, leftovers: *std.ArrayList([]const u8)) void {
    var left: ?[]const u8 = null;
    discardTemp(io, gpa, st.dir, st.tmp, &left);
    if (left) |l| leftovers.appendAssumeCapacity(l);
    gpa.free(st.path);
}

/// The first file of `files` whose real path an earlier one already resolved to, as the refusal to
/// report (`AliasedTarget`); a real-path failure is reported the same way. See
/// `WriteError.AliasedTarget`. Allocates only transiently.
fn findAlias(io: Io, gpa: Allocator, dir: Io.Dir, files: []const FileResult) Allocator.Error!?WriteFailure {
    var reals: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = reals.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        reals.deinit(gpa);
    }
    for (files) |fr| {
        const real = dir.realPathFileAlloc(io, fr.file, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return .{ .file = fr.file, .err = e },
        };
        defer gpa.free(real);
        const key = try gpa.dupe(u8, real);
        const gop = reals.getOrPut(gpa, key) catch |err| {
            gpa.free(key);
            return err;
        };
        if (gop.found_existing) {
            gpa.free(key);
            return .{ .file = fr.file, .err = error.AliasedTarget };
        }
    }
    return null;
}

/// Phase 1 of a replace: check the target is writable, then create a fresh temp in the target's own
/// directory (so the rename cannot cross a filesystem) carrying the original's permissions, and write
/// `data` to it. On any failure the temp is removed; if removal fails its path is left in `leftover`.
///
/// The temp's name is a fixed short `.edt-<hex>.tmp`, so a long target basename cannot push it past
/// NAME_MAX. A symlink is written THROUGH, as an in-place write would: the temp and rename happen
/// beside the link's real target, so the link itself survives.
///
/// What "keeping the mode" does NOT keep: on POSIX, the owner and group (the file becomes the
/// writer's) and hard links (the result is a separate file, so other names for the old inode keep the
/// old content); on Windows nothing is carried -- attributes and the ACL are those of a new file.
fn stageFile(io: Io, gpa: Allocator, dir: Io.Dir, sub_path: []const u8, data: []const u8, leftover: *?[]const u8) StageError!Staged {
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const t = try checkWritable(io, dir, sub_path, &real_buf);
    const path = try gpa.dupe(u8, t.path);
    errdefer gpa.free(path);

    var name_buf: [Io.Dir.max_path_bytes + 32]u8 = undefined;
    const parent = Io.Dir.path.dirname(path) orelse "";
    var attempt: u8 = 0;
    var tmp: []u8 = undefined;
    const file = while (true) : (attempt += 1) {
        var rnd: u64 = undefined;
        io.random(@ptrCast(&rnd));
        const name = (if (parent.len == 0)
            std.fmt.bufPrint(&name_buf, ".edt-{x:0>16}.tmp", .{rnd})
        else
            std.fmt.bufPrint(&name_buf, "{s}/.edt-{x:0>16}.tmp", .{ parent, rnd })) catch return error.NameTooLong;
        tmp = try gpa.dupe(u8, name);
        break t.dir.createFile(io, tmp, .{ .exclusive = true, .permissions = t.permissions }) catch |e| {
            gpa.free(tmp);
            switch (e) {
                error.PathAlreadyExists => if (attempt + 1 < max_tmp_attempts) continue else return error.TempNameExhausted,
                else => return e,
            }
        };
    };
    errdefer discardTemp(io, gpa, t.dir, tmp, leftover);
    {
        defer file.close(io);
        // `createFile`'s mode is filtered by the umask; the original's mode is the contract.
        try file.setPermissions(io, t.permissions);
        try file.writeStreamingAll(io, data);
    }
    return .{ .dir = t.dir, .path = path, .tmp = tmp, .target_name = sub_path };
}

/// Phase 2: the rename that makes the staged file visible.
fn commitStaged(io: Io, st: Staged) WriteError!void {
    if (comptime builtin.is_test) {
        if (test_fail_rename_countdown != 0) {
            test_fail_rename_countdown -= 1;
            if (test_fail_rename_countdown == 0) return error.NoSpaceLeft;
        }
    }
    try st.dir.rename(st.tmp, st.dir, st.path, io);
}

/// Replace one file all-or-nothing (stage, then commit); a failure at any step leaves `sub_path`
/// byte-identical and the temp removed -- or, if removal fails, named in `leftover`.
fn writeFileAtomicLeft(io: Io, gpa: Allocator, dir: Io.Dir, sub_path: []const u8, data: []const u8, leftover: *?[]const u8) StageError!void {
    const st = try stageFile(io, gpa, dir, sub_path, data, leftover);
    commitStaged(io, st) catch |err| {
        discardTemp(io, gpa, st.dir, st.tmp, leftover);
        gpa.free(st.path);
        return err;
    };
    gpa.free(st.tmp);
    gpa.free(st.path);
}

/// `writeFileAtomicLeft` for callers (tests) that have no use for a leftover path.
fn writeFileAtomic(io: Io, gpa: Allocator, dir: Io.Dir, sub_path: []const u8, data: []const u8) StageError!void {
    var left: ?[]const u8 = null;
    defer if (left) |l| gpa.free(l);
    try writeFileAtomicLeft(io, gpa, dir, sub_path, data, &left);
}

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
fn hunksOf(gpa: Allocator, src: []const u8) (ConflictError || Allocator.Error)!std.ArrayList(Hunk) {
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

/// Which side of a conflict survives, as a flag or an MCP field spells it. `flip` is a separate
/// argument on those surfaces, so `keepOf` is what joins the two into a `Keep`.
pub const KeepSide = enum { head, incoming, both, text };

/// Which side survives, typed: `flip` exists only under `both`, so "flip without both" cannot be
/// represented past the parse boundary.
pub const Keep = union(enum) {
    head,
    incoming,
    /// `flip` puts the INCOMING side first.
    both: struct { flip: bool = false },
    /// The caller's own content for the hunk: written verbatim in place of the markers and both
    /// sides (and any diff3 base), so it carries its own final newline if the hunk had one.
    text: []const u8,

    pub fn side(k: Keep) KeepSide {
        return switch (k) {
            .head => .head,
            .incoming => .incoming,
            .both => .both,
            .text => .text,
        };
    }
};

pub const KeepError = error{
    /// `--flip` was given without `--keep both`. Silently ignoring a flag that cannot apply is the
    /// anti-pattern this tool exists to avoid, so this is a hard refusal, never a no-op.
    FlipRequiresKeepBoth,
    /// `--flip` or `--to` was given with no `--keep` at all.
    KeepRequired,
    /// `to` was given with a `keep` other than `text` (the `ArgNotApplicable` refusal: an argument
    /// that cannot apply is never silently dropped).
    ArgNotApplicable,
    /// `keep: text` without `to`.
    TextRequired,
};

/// Join a parsed `keep`, `flip` and `to` into a typed `Keep` (null when no `keep` was given, so the
/// "required" check stays where `conflictResolve` documents it). Used by the CLI and the MCP tool,
/// which both spell it as separate arguments. `to` is null when not given at all: an empty `to` is a
/// real resolution (the hunk becomes nothing), distinct from none.
pub fn keepOf(side: ?KeepSide, flip: bool, to: ?[]const u8) KeepError!?Keep {
    const sd = side orelse return if (flip or to != null) error.KeepRequired else null;
    if (sd != .text and to != null) return error.ArgNotApplicable;
    return switch (sd) {
        .head => if (flip) error.FlipRequiresKeepBoth else .head,
        .incoming => if (flip) error.FlipRequiresKeepBoth else .incoming,
        .both => .{ .both = .{ .flip = flip } },
        .text => if (flip) error.FlipRequiresKeepBoth else if (to) |t| .{ .text = t } else error.TextRequired,
    };
}

/// Rewrite ONE hunk, leaving every other hunk and the rest of the file untouched. One-at-a-time is
/// the safety property: every hand-written resolver found in this repo's history dropped one side
/// across the WHOLE file, which is silently wrong the moment two hunks need different answers.
fn resolveHunk(gpa: Allocator, src: []const u8, h: Hunk, keep: Keep) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, src[0..h.start]);
    switch (keep) {
        .head => try out.appendSlice(gpa, src[h.head_from..h.head_to]),
        .incoming => try out.appendSlice(gpa, src[h.inc_from..h.inc_to]),
        .text => |t| try out.appendSlice(gpa, t),
        .both => |b| {
            // `flip` puts the INCOMING side first. It matters whenever the conflicting region is a
            // sequence whose order carries meaning -- a CHANGELOG where newest goes on top, an import
            // block, a registry. Without it, "keep both" silently commits to file order.
            if (b.flip) {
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
fn previewAlloc(gpa: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var cut = false;
    return previewCapped(gpa, s, &cut);
}

/// `previewAlloc`, setting `cut.*` when the length bound shortened the preview (it then ends in `...`).
fn previewCapped(gpa: Allocator, s: []const u8, cut: *bool) Allocator.Error![]const u8 {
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
            cut.* = true;
            break;
        }
        if (c == '\n' or c == '\r' or c == '\t' or c == ' ') {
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
    if (n == 0) {
        // Nothing visible: say so, and for whitespace say how much, so it is not read as no text.
        if (s.len == 0) return gpa.dupe(u8, "(empty)");
        return std.fmt.allocPrint(gpa, "(whitespace: {d} bytes)", .{s.len});
    }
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

/// `conflictList`'s failures: the real read error (never collapsed into one tag -- a missing file and
/// a permission error are different problems), or a malformed-marker refusal.
pub const ConflictListError = Io.Dir.ReadFileAllocError || ConflictError;

/// List every conflict hunk in `file` with a short preview of both sides. REFUSES (via
/// `ConflictError`) on unbalanced or nested markers, same as `hunksOf`.
pub fn conflictList(io: Io, gpa: Allocator, dir: Io.Dir, file: []const u8) ConflictListError!ConflictListResult {
    const src = try dir.readFileAlloc(io, file, gpa, .limited(64 << 20));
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
    /// `flip` lives inside `.both`; the CLI and MCP spell it as a second argument and join the two
    /// with `keepOf`, which is where `FlipRequiresKeepBoth` is refused.
    keep: ?Keep = null,
    /// Assert the file still has exactly this many hunks before resolving one.
    count: ?usize = null,
    dry_run: bool = false,
};

/// `note` records a line-ending translation of `keep: text`'s `to` (empty otherwise).
pub const Resolved = struct { file: []const u8, hunk: usize, keep: KeepSide, flipped: bool, remaining: usize, dry_run: bool, note: []const u8 = "" };
/// `keep: text` refused because its `to` cannot follow the file's line ending (design.md "Line endings").
pub const EndingRefused = struct { file: []const u8, note: []const u8 };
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
    ending_refused: EndingRefused,
    /// The write failed (`ReadOnlyFile`, out of space, ...). The file is unchanged -- a single-file
    /// replace is atomic -- so, unlike `apply`, nothing is ever left partly written.
    write_failed: WriteFailure,
};

pub const ConflictResolveError = error{
    /// `keep` was not given. Checked AFTER the file reads and its hunks parse cleanly (see
    /// `ConflictResolveArgs.keep`'s doc comment for why the ordering matters).
    KeepRequired,
    /// `hunk` was not given. Checked after `count`, matching the CLI's original order: a `--count`
    /// mismatch must win over "which hunk" when both are absent/wrong at once.
    HunkRequired,
} || ConflictListError;

/// Resolve exactly ONE hunk, leaving every other hunk and the rest of the file untouched. The
/// validation order below -- read, parse, `keep` required, `count` mismatch, `hunk` required, `hunk`
/// range -- is the sequence the pre-split CLI ran inline, preserved so which message wins when more
/// than one thing is wrong stays unchanged (the `flip` check moved to `keepOf`, before the read). The
/// write is atomic (`writeFileAtomic`).
pub fn conflictResolve(io: Io, gpa: Allocator, dir: Io.Dir, args: ConflictResolveArgs) ConflictResolveError!ConflictResolveOutcome {
    const src = try dir.readFileAlloc(io, args.file, gpa, .limited(64 << 20));
    defer gpa.free(src);
    var hs = try hunksOf(gpa, src);
    defer hs.deinit(gpa);
    const keep = args.keep orelse return error.KeepRequired;
    if (args.count) |want| {
        if (hs.items.len != want) return .{ .count_mismatch = .{ .file = args.file, .found = hs.items.len, .wanted = want } };
    }
    const hn = args.hunk orelse return error.HunkRequired;
    if (hn >= hs.items.len) return .{ .hunk_out_of_range = .{ .file = args.file, .found = hs.items.len, .requested = hn } };
    // `keep: text` follows the file's line ending like every other edit's text; head/incoming/both
    // copy the file's own bytes and need no translation.
    var eff_keep = keep;
    var note: []const u8 = "";
    var owned_to: ?[]u8 = null;
    defer if (owned_to) |b| gpa.free(b);
    switch (keep) {
        .text => |t| switch (try translateTo(gpa, endingOf(src), t)) {
            .verbatim => {},
            .translated => |tr| {
                owned_to = tr.text;
                eff_keep = .{ .text = tr.text };
                note = tr.note;
            },
            .refused => |msg| return .{ .ending_refused = .{ .file = args.file, .note = msg } },
        },
        else => {},
    }
    const next = try resolveHunk(gpa, src, hs.items[hn], eff_keep);
    defer gpa.free(next);
    const remaining = hs.items.len - 1;
    if (!args.dry_run) {
        var left: ?[]const u8 = null;
        writeFileAtomicLeft(io, gpa, dir, args.file, next, &left) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return .{ .write_failed = .{ .file = args.file, .err = e, .leftover_temp = left } },
        };
    }
    const flipped = switch (keep) {
        .both => |b| b.flip,
        else => false,
    };
    return .{ .resolved = .{ .file = args.file, .hunk = hn, .keep = keep.side(), .flipped = flipped, .remaining = remaining, .dry_run = args.dry_run, .note = note } };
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

fn splitSegs(gpa: Allocator, s: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    var it: SegIter = .{ .rest = s };
    while (it.next()) |seg| try out.append(gpa, seg);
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

/// One `/`- or `\`-separated path segment at a time (on every platform, matching `globFiles`'s own
/// `\` normalization of the walker's paths), skipping empty ones so a leading `./`, a trailing `/`,
/// a `//`, and a Windows-shaped `annex\prism\zig-out` all iterate identically. THE segment splitter:
/// the glob pattern, the walker's relative paths, `isExcludedDir`, and `scope.zig`'s glob check all
/// use it.
pub const SegIter = struct {
    rest: []const u8,

    fn isSep(c: u8) bool {
        return c == '/' or c == '\\';
    }

    /// Advance `rest` to the start of the next segment; false when the path is exhausted.
    fn seek(self: *SegIter) bool {
        while (self.rest.len > 0 and isSep(self.rest[0])) self.rest = self.rest[1..];
        return self.rest.len > 0;
    }

    pub fn next(self: *SegIter) ?[]const u8 {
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
pub fn isExcludedDir(path: []const u8, extra: []const []const u8) bool {
    return matchesEntry(path, &default_excluded_dirs) or matchesEntry(path, extra);
}

/// Whether `path` matches any of `entries`: a multi-segment entry (it holds a `/`) matches a run of
/// whole segments at the start of `path`; a single name matches any one segment.
fn matchesEntry(path: []const u8, entries: []const []const u8) bool {
    for (entries) |p| {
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
/// Ownership: the returned slice and each matched path are `gpa`'s; every intermediate (the pattern's
/// and each candidate's segment lists, each unmatched path) is freed here, so a caller on a real
/// allocator rather than an arena leaks nothing it was not handed.
fn globFiles(io: Io, gpa: Allocator, dir: Io.Dir, pattern: []const u8, extra_excludes: []const []const u8) GlobError![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }
    const pat_segs = try splitSegs(gpa, pattern);
    defer gpa.free(pat_segs);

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
        var kept = false;
        defer if (!kept) gpa.free(norm);
        for (norm) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        const path_segs = try splitSegs(gpa, norm);
        defer gpa.free(path_segs);
        if (globMatch(pat_segs, path_segs)) {
            try out.append(gpa, norm);
            kept = true;
        }
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out.toOwnedSlice(gpa);
}

/// What a glob discovery walk can fail with: opening the root, walking it, or allocating.
pub const GlobError = Io.Dir.OpenError || Io.Dir.SelectiveWalker.Error || Allocator.Error;

pub const GlobExpansion = struct {
    /// The plan with every glob-edit replaced by one concrete file-edit per match, in sorted order.
    edits: std.ArrayList(Edit),
    /// Glob patterns that matched zero files -- each one is its own refusal (see `Target`'s doc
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
pub fn expandGlobs(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, extra_excludes: []const []const u8) GlobError!GlobExpansion {
    var edits: std.ArrayList(Edit) = .empty;
    errdefer edits.deinit(gpa);
    var empty: std.ArrayList([]const u8) = .empty;
    errdefer empty.deinit(gpa);
    for (plan.edits) |e| {
        const pattern = switch (e.target) {
            .file => {
                try edits.append(gpa, e);
                continue;
            },
            .glob => |g| g,
        };
        const files = try globFiles(io, gpa, dir, pattern, extra_excludes);
        defer gpa.free(files); // the spine only: each path is now referenced by an expanded edit
        if (files.len == 0) {
            try empty.append(gpa, pattern);
            continue;
        }
        for (files) |f| {
            var ne = e;
            ne.target = .{ .file = f };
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
        \\I/O one, and the I/O half is TWO-PHASE and atomic per file. Phase 1 stages a temp file beside
        \\EVERY target (created, written, mode copied); any failure there -- a read-only file or
        \\directory, no space, anything -- deletes every temp and refuses the whole plan: nothing
        \\written, exit 1, the failing file and error named. Phase 2 only renames each temp over its
        \\target, so a file is replaced whole or not at all and never left truncated, and only a RENAME
        \\failing partway can leave the tree partly changed (files already replaced stay replaced; the
        \\report names them and the file that failed; exit 3 -- exit 1 if the first rename failed). A
        \\symlink is written through. There is no cross-file transaction beyond that.
        \\
        \\Every outcome lists WHERE each match is (`sites`: 1-based line and byte column, a whitespace-
        \\collapsed preview of the matched text and of what replaces it), on a refusal and a dry run as
        \\well as an apply, so a count mismatch needs no grep. Positions are in the text the edit ran on:
        \\a second edit on the same file reports against the FIRST edit's output. One site per match (per
        \\region for replace_between, none for append), at most 20 per outcome; the rest are counted in
        \\`sites_truncated`.
        \\
        \\"Mode kept" means the permission bits. It does NOT keep, on POSIX, the owner and group (the file
        \\becomes the writer's) or hard links (the result is a separate file; other names for the old one
        \\keep the old content); on Windows it keeps nothing -- attributes and the ACL are a new file's.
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
        ++ "\n\n" ++ exit_legend,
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
        ++ "\n\n" ++ exit_legend,
    },
    .{
        .name = "regex",
        .summary = "Replace matches of a restricted regex subset (no groups/alternation/{m,n}) in one file or a glob-matched set; `$&` in the replacement is the matched text.",
        .params = &.{
            .{ .name = "file", .kind = .string, .required = false, .summary = "Target file. Exactly one of file/glob is required." },
            .{ .name = "glob", .kind = .string, .required = false, .summary = "Discovers the file set instead of naming it. Exactly one of file/glob is required." },
            .{ .name = "find", .kind = .string, .required = true, .summary = "Regex pattern: literals, ., [...] classes, * + ?, ^ $ (per LINE), \\d \\D \\w \\W \\s \\S. Groups/alternation/{m,n} are REFUSED." },
            .{ .name = "to", .kind = .string, .required = false, .summary = "Replacement text (default empty). `$&` is the matched text, `$$` a literal $; any other `$` is REFUSED." },
            .{ .name = "count", .kind = .usize, .required = false, .summary = "Required number of matches (default 1); enforced per file under glob." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate without writing." },
        },
        .help =
        \\edt regex --file <f>|--glob <g> --find <pattern> --to <s> [--count N] [--dry-run]
        \\
        \\Regex replace over a whole file. SUPPORTED: literals, . [...] (ranges, ^ negation), * + ?,
        \\anchors ^ $, escapes \d \D \w \W \s \S.
        \\
        \\ANCHORS ARE PER LINE, like sed: `^` matches at the start of the file or right after a newline,
        \\`$` at the end of the file or right before a newline (also before CRLF, whose CR it does not
        \\consume), and `.` stops at a line end (a newline, or the CR of a CRLF). So `^X` matches every line
        \\starting with X; a count that was 1 for the file's first line is now one per line, and fails the
        \\run unless --count says so. Each of `^`/`$` is allowed only at the pattern's start/end. These are
        \\PATTERN anchors, unrelated to the `$&`/`$$` tokens of the REPLACEMENT below.
        \\
        \\NOT SUPPORTED, and REFUSED rather than mis-parsed: capture groups, alternation |, {m,n}.
        \\Measured over 104 real regex edits in this repo's history, only 5 used a group and 2 a
        \\backreference -- groups buy ~5% of the need at most of an engine's complexity. A pattern using
        \\them is an ERROR, because a silently mis-parsed pattern is a confidently wrong edit.
        \\
        \\REPLACEMENT: `$&` expands to the matched text (wrap, prefix or suffix every match), `$$` is a
        \\literal `$`, and any other `$` -- `$1` from habit, a trailing `$` -- is REFUSED, never taken as a
        \\literal. Only `regex` interprets `$`; replace, insert_*, replace_between and append write it
        \\verbatim. Line endings: the replacement's own newlines follow the file's ending (see `edt help
        \\apply`); the text `$&` expands to is the file's own bytes, inserted as they are.
        \\
        \\  edt regex --file x.zig --find f[0-9]+ --to bar --count 2
        \\  edt regex --file x.zig --find "old_[a-z]+" --to "wrap($&)" --count 3
        ++ "\n\n" ++ exit_legend,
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
        ++ "\n\n" ++ exit_legend,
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
        ++ "\n\n" ++ exit_legend,
    },
    .{
        .name = "conflict",
        .summary = "List or resolve ONE git merge-conflict hunk at a time, leaving every other hunk untouched.",
        .params = &.{
            .{ .name = "mode", .kind = .conflict_mode, .required = true, .summary = "list | resolve." },
            .{ .name = "file", .kind = .string, .required = true, .summary = "File containing conflict markers." },
            .{ .name = "hunk", .kind = .usize, .required = false, .summary = "Required for resolve: which hunk (index from `list`) to resolve." },
            .{ .name = "keep", .kind = .keep_enum, .required = false, .summary = "Required for resolve: head | incoming | both | text -- which side SURVIVES, or your own text." },
            .{ .name = "flip", .kind = .bool, .required = false, .summary = "Only with keep=both: put the incoming side first. An error with any other keep." },
            .{ .name = "to", .kind = .string, .required = false, .summary = "Only with keep=text (required there): the hunk's replacement content, written verbatim. An error with any other keep." },
            .{ .name = "to_file", .kind = .string, .required = false, .summary = "CLI only, only with keep=text, instead of to: a file whose bytes are the replacement, read by edt itself (the way to pass multi-line text on the CLI)." },
            .{ .name = "count", .kind = .usize, .required = false, .summary = "Assert the file still has exactly this many hunks before resolving." },
            .{ .name = "dry_run", .kind = .bool, .required = false, .summary = "Validate without writing (resolve only)." },
        },
        .help =
        \\edt conflict list    --file <f>
        \\edt conflict resolve --file <f> --hunk N --keep head|incoming|both [--flip] [--count M]
        \\edt conflict resolve --file <f> --hunk N --keep text (--to <s> | --to-file <path>) [--count M]
        \\
        \\Per-hunk merge-conflict resolution -- which git's CLI does not offer (--ours/--theirs are
        \\WHOLE-FILE). `list` prints each hunk's index, byte span and a preview of both sides. `resolve`
        \\rewrites exactly ONE hunk and leaves every other byte alone.
        \\
        \\  --keep   which side SURVIVES. `both` keeps them in file order (head first).
        \\  --keep text   write YOUR content instead: --to <s> (single-line on the CLI) or --to-file <path>,
        \\           whose bytes edt reads itself, so multi-line text never passes through a shell. The
        \\           content replaces the whole hunk -- markers, both sides and any diff3 base -- verbatim:
        \\           include the final newline if the hunk had one. Use it when the merge needs a
        \\           combination of both sides, in one atomic step. `to`/`to_file` with any other keep, a
        \\           `flip` with `text`, or `text` without one of them, is an ERROR. An empty `--to ""`
        \\           resolves the hunk to nothing. Over MCP only `to` exists (inline content).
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
        ++ "\n\n" ++ exit_legend,
    },
};

pub fn helpFor(verb: []const u8) ?[]const u8 {
    return (findVerb(verb) orelse return null).help;
}

pub fn findVerb(verb: []const u8) ?VerbSpec {
    for (verb_table) |v| if (std.mem.eql(u8, v.name, verb)) return v;
    return null;
}

/// Does `verb` declare a parameter called `name` (the table's snake_case spelling, `dry_run`)? The
/// CLI refuses any flag its verb does not declare, so a flag can never be accepted and ignored.
pub fn verbHasParam(verb: VerbSpec, name: []const u8) bool {
    for (verb.params) |p| if (std.mem.eql(u8, p.name, name)) return true;
    return false;
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;

test "previewAlloc collapses CR, LF, tab and space runs to one space, so a CRLF file previews on one line" {
    const gpa = testing.allocator;
    const got = try previewAlloc(gpa, "head\r\n\tline two\r\n");
    defer gpa.free(got);
    try testing.expectEqualStrings("head line two ", got);
}

/// Test helper: run `validate`, free every returned buffer immediately, and hand back just the
/// bool. Most `validate` tests below only care about `.ok` plus the `out` outcomes array they
/// already pass in; this keeps those assertions one-line even though `validate` now also returns
/// owned per-file buffers (needed by the tests that DO inspect final content -- see the
/// same-file-chaining tests, which call `validate` directly instead).
fn validOk(io: Io, gpa: Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) !bool {
    var r = try validate(io, gpa, dir, plan, out);
    defer for (out[0..plan.edits.len]) |o| freeSiteList(gpa, o.sites);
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
    const a = try applyToBuf(gpa, src, .{ .target = .{ .file = "x" }, .op = .replace, .find = "WORLD", .replace = "zig" }, null);
    defer gpa.free(a);
    try testing.expectEqualStrings("hello zig end", a);
    const b = try applyToBuf(gpa, src, .{ .target = .{ .file = "x" }, .op = .delete, .find = "WORLD " }, null);
    defer gpa.free(b);
    try testing.expectEqualStrings("hello end", b);
    const c = try applyToBuf(gpa, src, .{ .target = .{ .file = "x" }, .op = .insert_after, .find = "WORLD", .replace = "!" }, null);
    defer gpa.free(c);
    try testing.expectEqualStrings("hello WORLD! end", c);
    const d = try applyToBuf(gpa, src, .{ .target = .{ .file = "x" }, .op = .insert_before, .find = "WORLD", .replace = ">" }, null);
    defer gpa.free(d);
    try testing.expectEqualStrings("hello >WORLD end", d);
    const e = try applyToBuf(gpa, src, .{ .target = .{ .file = "x" }, .op = .append, .replace = "!!" }, null);
    defer gpa.free(e);
    try testing.expectEqualStrings("hello WORLD end!!", e);
}

test "regex op replaces every match and counts them" {
    const gpa = testing.allocator;
    const e: Edit = .{ .target = .{ .file = "x" }, .op = .regex, .find = "f[0-9]+", .replace = "N", .count = 2 };
    var re = try rx.compile(gpa, e.find);
    defer re.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), try matchCount(gpa, "f1 and f22 and g3", e, re));
    const got = try applyToBuf(gpa, "f1 and f22 and g3", e, re);
    defer gpa.free(got);
    try testing.expectEqualStrings("N and N and g3", got);
}

/// One edit of `op` (find `x`, until `y` for replace_between) on `content`, dry run, to `to`; returns
/// the single outcome (caller frees nothing: `arena`).
fn eolRun(arena: Allocator, io: Io, dir: Io.Dir, content: []const u8, op: Op, to: []const u8) !struct { ok: bool, note: []const u8, data: []const u8 } {
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = content });
    const e: Edit = .{ .target = .{ .file = "a.txt" }, .op = op, .find = if (op == .regex) "x+" else "x", .until = "y", .replace = to, .count = 1 };
    const res = try apply(io, arena, dir, .{ .edits = &.{e} }, .{});
    const data = try dir.readFileAlloc(io, "a.txt", arena, .limited(4096));
    return .{ .ok = res.ok, .note = res.outcomes[0].note, .data = data };
}

test "endingOf: none, lf, crlf and mixed" {
    try testing.expectEqual(Ending.none, endingOf("abc"));
    try testing.expectEqual(Ending.none, endingOf("a\rb"));
    try testing.expectEqual(Ending.lf, endingOf("a\nb\n"));
    try testing.expectEqual(Ending.crlf, endingOf("a\r\nb\r\n"));
    try testing.expectEqual(Ending.mixed, endingOf("a\r\nb\n"));
}

test "line endings: replacement text follows the file's ending for every op, recorded in the note" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const ops = [_]Op{ .replace, .insert_after, .insert_before, .regex };
    const lf_expect = [_][]const u8{ "p\nL1\nL2\nq", "p\nxL1\nL2\nq", "p\nL1\nL2\nxq", "p\nL1\nL2\nq" };
    for (ops, 0..) |op, i| {
        // A CRLF file takes an LF `to` as CRLF, with a note.
        const crlf = try eolRun(arena, io, tmp.dir, "p\r\nx\r\nq", op, "L1\nL2");
        try testing.expect(crlf.ok);
        try testing.expect(std.mem.find(u8, crlf.note, "translated to the file's CRLF") != null);
        try testing.expectEqual(Ending.crlf, endingOf(crlf.data));
        // An LF file takes an LF `to` byte for byte, with no note (today's output).
        const lf = try eolRun(arena, io, tmp.dir, "p\nx\nq", op, "L1\nL2");
        try testing.expect(lf.ok);
        try testing.expectEqualStrings("", lf.note);
        try testing.expectEqual(Ending.lf, endingOf(lf.data));
        _ = lf_expect[i];
        // A CRLF `to` into an LF file is translated down.
        const down = try eolRun(arena, io, tmp.dir, "p\nx\nq", op, "L1\r\nL2");
        try testing.expect(down.ok);
        try testing.expect(std.mem.find(u8, down.note, "translated to the file's LF") != null);
        try testing.expectEqual(Ending.lf, endingOf(down.data));
        // A CRLF `to` into a CRLF file, and any `to` without a newline, are verbatim.
        const same = try eolRun(arena, io, tmp.dir, "p\r\nx\r\nq", op, "L1\r\nL2");
        try testing.expect(same.ok and same.note.len == 0);
        const flat = try eolRun(arena, io, tmp.dir, "p\r\nx\r\nq", op, "Z");
        try testing.expect(flat.ok and flat.note.len == 0);
        // A mixed file refuses a `to` with a newline, and writes nothing.
        const mixed = try eolRun(arena, io, tmp.dir, "p\r\nx\nq", op, "L1\nL2");
        try testing.expect(!mixed.ok);
        try testing.expect(std.mem.find(u8, mixed.note, "mixed CRLF and LF") != null);
        try testing.expectEqualStrings("p\r\nx\nq", mixed.data);
        // ...but a newline-free `to` is fine in a mixed file.
        const mixed_ok = try eolRun(arena, io, tmp.dir, "p\r\nx\nq", op, "Z");
        try testing.expect(mixed_ok.ok);
        // A file with no newline takes `to` verbatim.
        const none = try eolRun(arena, io, tmp.dir, "x", op, "L1\nL2");
        try testing.expect(none.ok and none.note.len == 0);
        // A `to` that mixes both endings is refused whatever the file is.
        const bad = try eolRun(arena, io, tmp.dir, "p\nx\nq", op, "L1\r\nL2\nL3");
        try testing.expect(!bad.ok);
        try testing.expect(std.mem.find(u8, bad.note, "mixes CRLF and LF") != null);
    }
    try testing.expectEqualStrings("p\nL1\nL2\nq", (try eolRun(arena, io, tmp.dir, "p\nx\nq", .replace, "L1\nL2")).data);
    try testing.expectEqualStrings("p\r\nL1\r\nL2\r\nq", (try eolRun(arena, io, tmp.dir, "p\r\nx\r\nq", .replace, "L1\nL2")).data);
}

test "line endings: replace_between and append follow the file's ending too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rb = try eolRun(arena, io, tmp.dir, "a\r\nx mid y\r\nb\r\n", .replace_between, "1\n2\n");
    try testing.expect(rb.ok);
    try testing.expectEqualStrings("a\r\nx1\r\n2\r\ny\r\nb\r\n", rb.data);
    try testing.expect(std.mem.find(u8, rb.note, "CRLF") != null);
    const rb_lf = try eolRun(arena, io, tmp.dir, "a\nx mid y\nb\n", .replace_between, "1\n2\n");
    try testing.expectEqualStrings("a\nx1\n2\ny\nb\n", rb_lf.data);
    try testing.expectEqualStrings("", rb_lf.note);
    const rb_mixed = try eolRun(arena, io, tmp.dir, "a\r\nx mid y\nb\n", .replace_between, "1\n");
    try testing.expect(!rb_mixed.ok);

    const ap = try eolRun(arena, io, tmp.dir, "a\r\nb\r\n", .append, "c\nd\n");
    try testing.expect(ap.ok);
    try testing.expectEqualStrings("a\r\nb\r\nc\r\nd\r\n", ap.data);
    try testing.expect(std.mem.find(u8, ap.note, "CRLF") != null);
    const ap_lf = try eolRun(arena, io, tmp.dir, "a\nb\n", .append, "c\nd\n");
    try testing.expectEqualStrings("a\nb\nc\nd\n", ap_lf.data);
    const ap_mixed = try eolRun(arena, io, tmp.dir, "a\r\nb\n", .append, "c\n");
    try testing.expect(!ap_mixed.ok);
    try testing.expectEqualStrings("a\r\nb\n", ap_mixed.data);
}

test "line endings: a chained second edit classifies the first edit's output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The file has no newline; edit 1 verbatim-inserts an LF line, so edit 2's `to` follows LF.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x y" });
    const res = try apply(io, arena, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "x", .replace = "x\nx", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .find = "y", .replace = "1\r\n2", .count = 1 },
    } }, .{});
    try testing.expect(res.ok);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", arena, .limited(100));
    try testing.expectEqualStrings("x\nx 1\n2", got);
}

test "regex replacement: $& at start, middle and end, over several matches" {
    const gpa = testing.allocator;
    const e: Edit = .{ .target = .{ .file = "x" }, .op = .regex, .find = "[0-9]+", .replace = "<$&>" };
    var re = try rx.compile(gpa, e.find);
    defer re.deinit(gpa);
    const got = try applyToBuf(gpa, "12 a 34 b 5", e, re);
    defer gpa.free(got);
    try testing.expectEqualStrings("<12> a <34> b <5>", got);
    const e2: Edit = .{ .target = .{ .file = "x" }, .op = .regex, .find = "[a-z]+", .replace = "$&$&-$$" };
    var re2 = try rx.compile(gpa, e2.find);
    defer re2.deinit(gpa);
    const got2 = try applyToBuf(gpa, "ab 1", e2, re2);
    defer gpa.free(got2);
    try testing.expectEqualStrings("abab-$ 1", got2);
}

test "regex replacement: $1 and a trailing $ are refused at validation; literal ops write $& verbatim" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo 1\n" });
    var out: [1]Outcome = undefined;
    for ([_][]const u8{ "$1", "x$", "$x", "$" }) |bad| {
        try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "foo", .replace = bad, .count = 1 }} }, &out));
        try testing.expect(std.mem.find(u8, out[0].note, "`$`") != null);
    }
    const lit = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "[$&]$1$", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .op = .insert_after, .find = " 1", .replace = "$&", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .op = .append, .replace = "$$" },
    } }, .{});
    defer lit.deinit(gpa);
    try testing.expect(lit.ok);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100));
    defer gpa.free(got);
    try testing.expectEqualStrings("[$&]$1$ 1$&\n$$", got);
}

test "regex replacement: $& sites preview the expansion, and the template's newlines follow a CRLF file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "k\r\nid 7\r\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "id [0-9]", .replace = "// $&\n$&", .count = 1 },
    } }, .{});
    defer res.deinit(gpa);
    try testing.expect(res.ok);
    try testing.expectEqualStrings("id 7", res.outcomes[0].sites[0].before);
    try testing.expectEqualStrings("// id 7 id 7", res.outcomes[0].sites[0].after);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100));
    defer gpa.free(got);
    try testing.expectEqualStrings("k\r\n// id 7\r\nid 7\r\n", got);
}

test "regex anchors are per line: a formerly-single ^ match now counts every line and refuses a count of 1" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x one\r\nx two\r\nno\r\nx three" });
    const refused = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "^x", .replace = "#", .count = 1 },
    } }, .{});
    defer refused.deinit(gpa);
    try testing.expect(!refused.ok);
    try testing.expectEqual(@as(usize, 3), refused.outcomes[0].matches);
    try testing.expectEqual(@as(usize, 2), refused.outcomes[0].sites[1].line);
    const done = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "^x", .replace = "#", .count = 3 },
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "[a-z]+$", .replace = "<$&>", .count = 4 },
    } }, .{});
    defer done.deinit(gpa);
    try testing.expect(done.ok);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100));
    defer gpa.free(got);
    try testing.expectEqualStrings("# <one>\r\n# <two>\r\n<no>\r\n# <three>", got);
}

test "regex on CRLF and LF: $ matches once per line, the CR is never consumed, nothing mixes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { data: []const u8, find: []const u8, to: []const u8, count: usize, want: []const u8 };
    const cases = [_]Case{
        .{ .data = "ab\r\n", .find = "$", .to = ";", .count = 1, .want = "ab;\r\n" },
        .{ .data = "a\nb\n", .find = "$", .to = ";", .count = 2, .want = "a;\nb;\n" },
        .{ .data = "a\r\nb\r\n", .find = "x*$", .to = ";", .count = 2, .want = "a;\r\nb;\r\n" },
        .{ .data = "a  \r\nb \r\n", .find = "\\s+$", .to = "", .count = 2, .want = "a\r\nb\r\n" },
        .{ .data = "a \nb \n", .find = "\\s+$", .to = "", .count = 2, .want = "a\nb\n" },
        .{ .data = "a\r\nb\r\n", .find = "[^\\n]+$", .to = "<$&>", .count = 2, .want = "<a>\r\n<b>\r\n" },
        .{ .data = "a\nb\n", .find = "[^\\n]+$", .to = "<$&>", .count = 2, .want = "<a>\n<b>\n" },
        .{ .data = "a\nb", .find = "$", .to = ";", .count = 2, .want = "a;\nb;" },
    };
    for (cases) |c| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = c.data });
        const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .regex, .find = c.find, .replace = c.to, .count = c.count }} }, .{});
        defer res.deinit(gpa);
        if (!res.ok) std.debug.print("case {s} {s}: {s}\n", .{ c.data, c.find, res.outcomes[0].note });
        try testing.expect(res.ok);
        const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100));
        defer gpa.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
}

test "line-ending guard: an edit whose span eats half a CRLF is refused, not written mixed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\r\nb\r\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "a\r", .replace = "a", .count = 1 }} }, .{});
    defer res.deinit(gpa);
    try testing.expect(!res.ok);
    try testing.expect(std.mem.find(u8, res.outcomes[0].note, "line ending") != null);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100));
    defer gpa.free(got);
    try testing.expectEqualStrings("a\r\nb\r\n", got);
}

test "a bad `$` template still reports the count and sites; a whitespace-only match previews visibly" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "ab ab\n   \n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "ab", .replace = "$1", .count = 2 },
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "ab", .replace = "x$", .count = 2 },
    } }, .{ .dry_run = true });
    defer res.deinit(gpa);
    try testing.expect(!res.ok);
    try testing.expectEqual(@as(usize, 2), res.outcomes[0].matches);
    try testing.expectEqual(@as(usize, 2), res.outcomes[0].sites.len);
    try testing.expect(std.mem.find(u8, res.outcomes[0].note, "`$&`") != null);
    try testing.expectEqual(@as(usize, 2), res.outcomes[1].sites.len);
    const ws = try previewAlloc(gpa, "  \n ");
    defer gpa.free(ws);
    try testing.expectEqualStrings("(whitespace: 4 bytes)", ws);
}

test "a line-ending guard also covers a result with no newline left: no lone CR survives" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { data: []const u8, count: usize }{ .{ .data = "a\r\nb", .count = 1 }, .{ .data = "a\r\nb\r\n", .count = 2 } };
    for (cases) |c| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = c.data });
        const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "\\n", .replace = "", .count = c.count }} }, .{});
        defer res.deinit(gpa);
        try testing.expect(!res.ok);
        try testing.expect(std.mem.find(u8, res.outcomes[0].note, "line ending") != null);
        const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100));
        defer gpa.free(got);
        try testing.expectEqualStrings(c.data, got);
    }
}

test "regex trailing-blank idioms are one match per line, with the same sites and rewrite" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a  \r\nb \r\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "[ \\t]*$", .replace = "", .count = 2 }} }, .{});
    defer res.deinit(gpa);
    try testing.expect(res.ok);
    try testing.expectEqual(@as(usize, 2), res.outcomes[0].sites.len);
    const got = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100));
    defer gpa.free(got);
    try testing.expectEqualStrings("a\r\nb\r\n", got);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "ab\r\ncd\r\n" });
    const x = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "b.txt" }, .op = .regex, .find = "[^\\n]*$", .replace = "X", .count = 2 }} }, .{});
    defer x.deinit(gpa);
    try testing.expect(x.ok);
    const gx = try tmp.dir.readFileAlloc(io, "b.txt", gpa, .limited(100));
    defer gpa.free(gx);
    try testing.expectEqualStrings("X\r\nX\r\n", gx);
    // Unanchored: sed's `s/x*/-/g` on `axb` is `-a-b-`.
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "axb" });
    const u = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "c.txt" }, .op = .regex, .find = "x*", .replace = "-", .count = 3 }} }, .{});
    defer u.deinit(gpa);
    try testing.expect(u.ok);
    const gu = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(100));
    defer gpa.free(gu);
    try testing.expectEqualStrings("-a-b-", gu);
}

test "a refused template previews the character after the `$`" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "ab" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "a", .replace = "[$1]", .count = 1 }} }, .{ .dry_run = true });
    defer res.deinit(gpa);
    try testing.expect(!res.ok);
    try testing.expectEqualStrings("[$1]", res.outcomes[0].sites[0].after);
}

test "sites: line and column are 1-based bytes, the same on LF and CRLF input" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lf.txt", .data = "aa\nb foo\nfoo c\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "aa\r\nb foo\r\nfoo c\r\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "lf.txt" }, .find = "foo", .replace = "BAR", .count = 2 },
        .{ .target = .{ .file = "crlf.txt" }, .find = "foo", .replace = "BAR", .count = 2 },
    } }, .{ .dry_run = true });
    defer res.deinit(gpa);
    for (res.outcomes) |o| {
        try testing.expectEqual(@as(usize, 2), o.sites.len);
        try testing.expectEqual(@as(usize, 0), o.sites_truncated);
        try testing.expectEqual(@as(usize, 2), o.sites[0].line);
        try testing.expectEqual(@as(usize, 3), o.sites[0].col);
        try testing.expectEqual(@as(usize, 3), o.sites[1].line);
        try testing.expectEqual(@as(usize, 1), o.sites[1].col);
        try testing.expectEqualStrings("foo", o.sites[0].before);
        try testing.expectEqualStrings("BAR", o.sites[0].after);
        try testing.expect(!o.sites[0].truncated);
    }
}

test "sites: a regex match, the insert and delete ops, and an append" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x\nid 42 and id 7\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "id \\d+", .replace = "ID", .count = 2 },
        .{ .target = .{ .file = "a.txt" }, .op = .insert_after, .find = "x", .replace = "!", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .op = .delete, .find = "!", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .op = .append, .replace = "tail" },
    } }, .{ .dry_run = true });
    defer res.deinit(gpa);
    try testing.expect(res.ok);
    const rx_sites = res.outcomes[0].sites;
    try testing.expectEqual(@as(usize, 2), rx_sites.len);
    try testing.expectEqual(@as(usize, 2), rx_sites[0].line);
    try testing.expectEqual(@as(usize, 1), rx_sites[0].col);
    try testing.expectEqualStrings("id 42", rx_sites[0].before);
    try testing.expectEqualStrings("ID", rx_sites[0].after);
    try testing.expectEqual(@as(usize, 11), rx_sites[1].col);
    try testing.expectEqualStrings("x!", res.outcomes[1].sites[0].after);
    try testing.expectEqualStrings("!", res.outcomes[2].sites[0].before);
    try testing.expectEqualStrings("(empty)", res.outcomes[2].sites[0].after);
    try testing.expectEqual(@as(usize, 0), res.outcomes[3].sites.len);
}

test "sites: replace_between reports one site per region, at the start anchor, over the interior" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "top\nSTART one END\nmid\nSTART\ntwo\nEND\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .op = .replace_between, .find = "START", .until = "END", .replace = " new ", .count = 2 },
    } }, .{ .dry_run = true });
    defer res.deinit(gpa);
    const sites = res.outcomes[0].sites;
    try testing.expectEqual(@as(usize, 2), sites.len);
    try testing.expectEqual(@as(usize, 2), sites[0].line);
    try testing.expectEqual(@as(usize, 1), sites[0].col);
    try testing.expectEqualStrings("one ", sites[0].before);
    try testing.expectEqualStrings("new ", sites[0].after);
    try testing.expectEqual(@as(usize, 4), sites[1].line);
    try testing.expectEqualStrings("two ", sites[1].before);
}

test "sites: a chained second edit on the same file reports positions in the first edit's output" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntarget\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "one\n", .replace = "one\nadded\nlines\n", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .find = "target", .replace = "T", .count = 1 },
    } }, .{ .dry_run = true });
    defer res.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), res.outcomes[0].sites[0].line);
    try testing.expectEqual(@as(usize, 4), res.outcomes[1].sites[0].line); // line 2 on disk
}

test "sites: capped at max_sites with the rest counted; a long match is previewed with a cut flag" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const total = max_sites + 5;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (0..total) |_| try body.appendSlice(gpa, "hit\n");
    try body.appendNTimes(gpa, 'L', 200);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = body.items });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "hit", .replace = "x", .count = total },
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "L+", .replace = "y", .count = 1 },
    } }, .{ .dry_run = true });
    defer res.deinit(gpa);
    try testing.expectEqual(@as(usize, max_sites), res.outcomes[0].sites.len);
    try testing.expectEqual(@as(usize, 5), res.outcomes[0].sites_truncated);
    try testing.expectEqual(@as(usize, max_sites), res.outcomes[0].sites[max_sites - 1].line);
    try testing.expect(res.outcomes[1].sites[0].truncated);
    try testing.expect(std.mem.endsWith(u8, res.outcomes[1].sites[0].before, "..."));
}

test "sites: a count-mismatch refusal still carries the sites" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x\n  x\n" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "x", .replace = "y", .count = 1 },
    } }, .{});
    defer res.deinit(gpa);
    try testing.expect(!res.ok);
    try testing.expectEqual(@as(usize, 2), res.outcomes[0].sites.len);
    try testing.expectEqual(@as(usize, 3), res.outcomes[0].sites[1].col);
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
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "x", .count = 1 }} }, &out));
    try testing.expectEqual(@as(usize, 3), out[0].matches);
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "zzz", .count = 1 }} }, &out));
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "x", .count = 3 }} }, &out));
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "gone", .count = 0 }} }, &out));
}

test "validate: an unsupported regex is a FAILED edit with a reason, never a guess" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "abab" });
    var out: [1]Outcome = undefined;
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "(ab)+", .count = 1 }} }, &out));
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
        .{ .target = .{ .file = "a.txt" }, .find = "alpha", .count = 1 },
        .{ .target = .{ .file = "b.txt" }, .find = "MISSING", .count = 1 },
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
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .find = "bar", .replace = "baz", .count = 1 },
    } }, &out);
    defer {
        for (out) |o| freeSiteList(gpa, o.sites);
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
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar", .count = 1 },
        .{ .target = .{ .file = "a.txt" }, .find = "bar", .replace = "baz", .count = 2 },
    } }, &out);
    defer {
        for (out) |o| freeSiteList(gpa, o.sites);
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
    const a = try resolveHunk(gpa, CONFLICT, h, .head);
    defer gpa.free(a);
    try testing.expectEqualStrings("top\nmine\nbottom\n", a);
    const b = try resolveHunk(gpa, CONFLICT, h, .incoming);
    defer gpa.free(b);
    try testing.expectEqualStrings("top\nyours\nbottom\n", b);
    const c = try resolveHunk(gpa, CONFLICT, h, .{ .both = .{} });
    defer gpa.free(c);
    try testing.expectEqualStrings("top\nmine\nyours\nbottom\n", c);
    // The flip: order carries meaning whenever the region is a sequence.
    const d = try resolveHunk(gpa, CONFLICT, h, .{ .both = .{ .flip = true } });
    defer gpa.free(d);
    try testing.expectEqualStrings("top\nyours\nmine\nbottom\n", d);
}

test "resolveHunk touches ONE hunk and leaves the others byte-identical" {
    const gpa = testing.allocator;
    const two = "a\n<<<<<<< H\n1\n=======\n2\n>>>>>>> B\nmid\n<<<<<<< H\n3\n=======\n4\n>>>>>>> B\nz\n";
    var hs = try hunksOf(gpa, two);
    defer hs.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), hs.items.len);
    const got = try resolveHunk(gpa, two, hs.items[0], .head);
    defer gpa.free(got);
    try testing.expectEqualStrings("a\n1\nmid\n<<<<<<< H\n3\n=======\n4\n>>>>>>> B\nz\n", got);
}

test "plan JSON parses with op and count defaulted, and converts to a typed Plan" {
    const gpa = testing.allocator;
    const parsed = try std.json.parseFromSlice(PlanJson, gpa,
        \\{"edits":[{"file":"x.zig","find":"old","replace":"new"}]}
    , .{});
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const plan = try planOf(arena_state.allocator(), parsed.value);
    try testing.expectEqual(Op.replace, plan.edits[0].op);
    try testing.expectEqual(@as(usize, 1), plan.edits[0].count);
    try testing.expectEqualStrings("x.zig", plan.edits[0].target.file);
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
    const e: Edit = .{ .target = .{ .file = "x" }, .op = .replace_between, .find = "START", .until = "END", .replace = "X", .count = 2 };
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
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .replace_between, .find = "START", .until = "END", .count = 2 }} }, &out));
    try testing.expect(!try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .replace_between, .find = "START", .until = "END", .count = 1 }} }, &out));
    try testing.expect(try validOk(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .op = .replace_between, .find = "NOPE", .until = "END", .count = 0 }} }, &out));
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

    const plan: Plan = .{ .edits = &.{.{ .target = .{ .glob = "*.txt" }, .find = "x", .replace = "y", .count = 1 }} };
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

    const plan: Plan = .{ .edits = &.{.{ .target = .{ .glob = "*.md" }, .find = "x", .replace = "y" }} };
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
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar", .count = 1 }} }, .{});
    defer res.deinit(gpa);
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
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar", .count = 1 }} }, .{});
    defer res.deinit(gpa);
    try testing.expect(!res.ok);
    try testing.expectEqual(@as(usize, 0), res.files_written.len);
    try testing.expectEqual(@as(usize, 1), res.outcomes.len);
    try testing.expect(!res.outcomes[0].ok);
    try testing.expectEqual(@as(usize, 2), res.outcomes[0].matches);
    const still = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(still);
    try testing.expectEqualStrings("foo foo", still);
}

test "apply: an empty plan is the typed error NoEdits; a plan edit with both/neither target is refused at the parse boundary (editOf)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.NoEdits, apply(io, gpa, tmp.dir, .{ .edits = &.{} }, .{}));
    try testing.expectError(error.BothTargets, editOf(.{ .file = "a", .glob = "*.zig", .find = "x", .count = 0 }));
    try testing.expectError(error.MissingTarget, editOf(.{ .find = "x", .count = 0 }));
    const e = try editOf(.{ .glob = "*.zig", .find = "x" });
    try testing.expectEqualStrings("*.zig", e.target.glob);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try testing.expectError(error.MissingTarget, planOf(arena_state.allocator(), .{ .edits = &.{.{ .find = "x" }} }));
}

test "apply: dry_run validates without writing, even when the plan would have applied cleanly" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar", .count = 1 }} }, .{ .dry_run = true });
    defer res.deinit(gpa);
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
    defer bad.deinit(gpa);
    try testing.expect(!bad.ok);
    const good = try simpleEdit(io, gpa, tmp.dir, .{ .op = .replace, .file = "a.txt", .find = "foo", .replace = "bar", .count = 2 });
    defer good.deinit(gpa);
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
    try testing.expectError(error.FileNotFound, conflictResolve(io, gpa, tmp.dir, .{ .file = "nope.txt", .hunk = 0, .keep = .head }));
    try testing.expectError(error.KeepRequired, conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0 }));
    try testing.expectError(error.HunkRequired, conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .keep = .head }));
}

test "conflictResolve: resolves the named hunk, refuses a count/hunk mismatch as DATA not a bare error, and --flip without keep=both is a typed error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = CONFLICT });

    try testing.expectError(error.FlipRequiresKeepBoth, keepOf(.head, true, null));
    try testing.expectError(error.FlipRequiresKeepBoth, keepOf(.incoming, true, null));
    try testing.expectError(error.KeepRequired, keepOf(null, true, null));
    try testing.expectEqual(@as(?Keep, null), try keepOf(null, false, null));
    try testing.expectEqual(Keep{ .both = .{ .flip = true } }, (try keepOf(.both, true, null)).?);

    const mismatch = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .head, .count = 2 });
    try testing.expect(mismatch == .count_mismatch);
    try testing.expectEqual(@as(usize, 1), mismatch.count_mismatch.found);
    try testing.expectEqual(@as(usize, 2), mismatch.count_mismatch.wanted);

    const oor = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 5, .keep = .head });
    try testing.expect(oor == .hunk_out_of_range);
    try testing.expectEqual(@as(usize, 5), oor.hunk_out_of_range.requested);

    const ok = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .{ .both = .{ .flip = true } } });
    try testing.expect(ok == .resolved);
    try testing.expectEqual(@as(usize, 0), ok.resolved.remaining);
    const got = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(1024));
    defer gpa.free(got);
    try testing.expectEqualStrings("top\nyours\nmine\nbottom\n", got);
}

test "keepOf: `to` belongs to keep text alone, keep text needs it, an empty `to` is a real value" {
    try testing.expectError(error.ArgNotApplicable, keepOf(.head, false, "x"));
    try testing.expectError(error.ArgNotApplicable, keepOf(.both, false, "x"));
    try testing.expectError(error.TextRequired, keepOf(.text, false, null));
    try testing.expectError(error.FlipRequiresKeepBoth, keepOf(.text, true, "x"));
    try testing.expectError(error.KeepRequired, keepOf(null, false, "x"));
    try testing.expectEqualStrings("", (try keepOf(.text, false, "")).?.text);
}

test "conflictResolve keep text: replaces only hunk N, drops markers and the diff3 base, leaves the rest byte-identical" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "top\n<<<<<<< HEAD\nh0\n||||||| base\nb0\n=======\ni0\n>>>>>>> b\nmid\n<<<<<<< HEAD\nh1\n=======\ni1\n>>>>>>> b\nend\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = body });
    const dry = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .{ .text = "merged\n" }, .dry_run = true });
    try testing.expect(dry.resolved.dry_run);
    try testing.expectEqual(KeepSide.text, dry.resolved.keep);
    const unchanged = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(unchanged);
    try testing.expectEqualStrings(body, unchanged);

    const r = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .{ .text = "h0+i0\nsecond\n" }, .count = 2 });
    try testing.expectEqual(@as(usize, 1), r.resolved.remaining);
    const got = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(got);
    try testing.expectEqualStrings("top\nh0+i0\nsecond\nmid\n<<<<<<< HEAD\nh1\n=======\ni1\n>>>>>>> b\nend\n", got);

    // An empty text resolves the hunk to nothing; a count mismatch is still data, and writes nothing.
    const mm = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .{ .text = "" }, .count = 5 });
    try testing.expectEqual(@as(usize, 1), mm.count_mismatch.found);
    _ = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .{ .text = "" } });
    const gone = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(gone);
    try testing.expectEqualStrings("top\nh0+i0\nsecond\nmid\nend\n", gone);
}

test "conflictResolve keep text: an LF `to` in a CRLF file is translated and noted; a mixed file refuses a newline" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "a\r\n<<<<<<< HEAD\r\nh\r\n=======\r\ni\r\n>>>>>>> b\r\nz\r\n" });
    const r = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .{ .text = "m1\nm2\n" } });
    try testing.expect(std.mem.find(u8, r.resolved.note, "CRLF") != null);
    const got = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(got);
    try testing.expectEqualStrings("a\r\nm1\r\nm2\r\nz\r\n", got);

    try tmp.dir.writeFile(io, .{ .sub_path = "m.txt", .data = "a\n<<<<<<< HEAD\r\nh\r\n=======\r\ni\r\n>>>>>>> b\r\nz\n" });
    const bad = try conflictResolve(io, gpa, tmp.dir, .{ .file = "m.txt", .hunk = 0, .keep = .{ .text = "x\n" } });
    try testing.expect(std.mem.find(u8, bad.ending_refused.note, "mixed") != null);
    const same = try tmp.dir.readFileAlloc(io, "m.txt", gpa, .limited(4096));
    defer gpa.free(same);
    try testing.expectEqualStrings("a\n<<<<<<< HEAD\r\nh\r\n=======\r\ni\r\n>>>>>>> b\r\nz\n", same);
}

test "conflictResolve keep text: a CRLF file keeps its other CRLF lines and takes the text verbatim" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "a\r\n<<<<<<< HEAD\r\nh\r\n=======\r\ni\r\n>>>>>>> b\r\nz\r\n" });
    _ = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .{ .text = "m\r\n" } });
    const got = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(4096));
    defer gpa.free(got);
    try testing.expectEqualStrings("a\r\nm\r\nz\r\n", got);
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
    const head = try resolveHunk(gpa, src, hs.items[0], .head);
    defer gpa.free(head);
    try testing.expectEqualStrings("top\nmine\nbottom\n", head);
    const both = try resolveHunk(gpa, src, hs.items[0], .{ .both = .{} });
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
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "\\1", .replace = "x" },
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "[z-a]", .replace = "x" },
        .{ .target = .{ .file = "a.txt" }, .op = .regex, .find = "[^\\n]+", .replace = "L", .count = 2 },
    } }, &out);
    defer {
        for (out) |o| freeSiteList(gpa, o.sites);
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
        .{ .target = .{ .file = "big.txt" }, .op = .regex, .find = "[^;]*NOPE", .replace = "x", .count = 0 },
    } }, &out);
    defer {
        for (out) |o| freeSiteList(gpa, o.sites);
        for (res.files.items) |f| gpa.free(f.data);
        res.files.deinit(gpa);
    }
    try testing.expect(!res.ok);
    try testing.expect(std.mem.indexOf(u8, out[0].note, "too complex") != null);
}

// ---- per-file atomic writes (01M945J1Y) ------------------------------------------------------------

/// Test helper. `Dir.setFilePermissions` is a `@panic("TODO")` on Windows in Zig 0.17.1, so there the
/// attribute goes through an open handle (`File.setPermissions`), which can set it but not clear it
/// (a read-only file cannot be opened for write, and read access carries no WRITE_ATTRIBUTES); the
/// tests' `defer ... catch {}` clears are best-effort and `TmpDir.cleanup` deletes read-only files.
fn setReadOnly(io: Io, dir: Io.Dir, sub_path: []const u8, read_only: bool) !void {
    const st = try dir.statFile(io, sub_path, .{});
    const perms = permsWithReadOnly(st.permissions, read_only);
    if (builtin.os.tag == .windows) {
        var f = try dir.openFile(io, sub_path, .{ .mode = .read_write });
        defer f.close(io);
        try f.setPermissions(io, perms);
    } else {
        try dir.setFilePermissions(io, sub_path, perms, .{});
    }
    // A filesystem that does not carry the bit (a \\wsl.localhost share reached from Windows) leaves
    // the file writable; the refusal under test cannot be exercised there. `Stat.permissions` is not
    // reliable on Windows (always the default), so ask the filesystem the way the writer will.
    if (read_only) {
        if (dir.openFile(io, sub_path, .{ .mode = .write_only })) |f| {
            f.close(io);
            return error.SkipZigTest;
        } else |_| {}
    }
}

/// `dir` holds exactly `want` entries, one of which is `known`. `known` is stat'ed first and must
/// exist. On Windows a listing that does not contain it (a `\\wsl.localhost` share reached from
/// Windows lists a different directory) skips the test rather than failing it; anywhere else that is
/// a failure. A delete is not always visible to a listing at once, so a mismatch is re-read for up to
/// a second.
fn expectEntries(io: Io, dir: Io.Dir, known: []const u8, want: usize) !void {
    _ = try dir.statFile(io, known, .{});
    var tries: usize = 0;
    while (true) : (tries += 1) {
        var it = dir.iterate();
        var n: usize = 0;
        var saw = false;
        while (try it.next(io)) |e| {
            n += 1;
            if (std.mem.eql(u8, e.name, known)) saw = true;
        }
        if (!saw) {
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            return error.TestUnexpectedResult;
        }
        if (n == want) return;
        if (tries >= 20) return testing.expectEqual(want, n);
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
}

test "apply: a write that fails on file 2 of 3 reports the files already written, leaves file 2 byte-identical, and never truncates" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "foo b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "foo c" });

    test_fail_rename_countdown = 2; // the second file's rename fails, as ENOSPC would
    defer test_fail_rename_countdown = 0;
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "b.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "c.txt" }, .find = "foo", .replace = "bar" },
    } }, .{});
    try testing.expect(!res.ok);
    try testing.expect(res.write_failed != null);
    try testing.expectEqualStrings("b.txt", res.write_failed.?.file);
    try testing.expectEqual(error.NoSpaceLeft, res.write_failed.?.err);
    try testing.expectEqual(@as(usize, 1), res.files_written.len);
    try testing.expectEqualStrings("a.txt", res.files_written[0]);

    try testing.expectEqualStrings("bar a", try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100)));
    try testing.expectEqualStrings("foo b", try tmp.dir.readFileAlloc(io, "b.txt", gpa, .limited(100)));
    try testing.expectEqualStrings("foo c", try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(100)));
    try expectEntries(io, tmp.dir, "a.txt", 3); // no temp file left behind
}

test "apply: a read-only file refuses the WHOLE plan before any rename -- nothing written, not a half apply" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "foo b" });
    try setReadOnly(io, tmp.dir, "b.txt", true);
    defer setReadOnly(io, tmp.dir, "b.txt", false) catch {};

    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "b.txt" }, .find = "foo", .replace = "bar" },
    } }, .{});
    try testing.expect(!res.ok);
    try testing.expect(res.write_failed == null);
    try testing.expectEqual(@as(usize, 0), res.files_written.len);
    try testing.expect(res.stage_failed != null);
    try testing.expectEqualStrings("b.txt", res.stage_failed.?.file);
    try testing.expectEqual(error.ReadOnlyFile, res.stage_failed.?.err);
    try testing.expectEqualStrings("foo a", try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100)));
    try testing.expectEqualStrings("foo b", try tmp.dir.readFileAlloc(io, "b.txt", gpa, .limited(100)));
    try expectEntries(io, tmp.dir, "a.txt", 2);
}

test "apply: a writable file in a read-only directory as file 2 of 3 refuses the whole plan -- nothing written, no temps left" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // directory attributes do not stop file creation there
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "d/b.txt", .data = "foo b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "foo c" });
    try tmp.dir.setFilePermissions(io, "d", .fromMode(0o555), .{});
    defer tmp.dir.setFilePermissions(io, "d", .fromMode(0o755), .{}) catch {};
    // As root (or on a filesystem that ignores the bit) the directory is still writable and there is
    // nothing to refuse.
    if (tmp.dir.createFile(io, "d/probe", .{})) |f| {
        f.close(io);
        tmp.dir.deleteFile(io, "d/probe") catch {};
        return error.SkipZigTest;
    } else |_| {}

    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "d/b.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "c.txt" }, .find = "foo", .replace = "bar" },
    } }, .{});
    try testing.expect(!res.ok);
    try testing.expect(res.write_failed == null);
    try testing.expectEqual(@as(usize, 0), res.files_written.len);
    try testing.expectEqualStrings("d/b.txt", res.stage_failed.?.file);
    try testing.expectEqual(@as(usize, 0), res.leftover_temps.len);
    try testing.expectEqualStrings("foo a", try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100)));
    try testing.expectEqualStrings("foo b", try tmp.dir.readFileAlloc(io, "d/b.txt", gpa, .limited(100)));
    try testing.expectEqualStrings("foo c", try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(100)));
    try expectEntries(io, tmp.dir, "a.txt", 3); // a.txt, c.txt, d -- the temp staged for a.txt is gone
    var d = try tmp.dir.openDir(io, "d", .{ .iterate = true });
    defer d.close(io);
    try expectEntries(io, d, "b.txt", 1);
}

test "apply: a symlink and its target in one plan are refused, not staged twice with the first edit lost" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // symlinks need privilege there
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one two" });
    try tmp.dir.symLink(io, "a.txt", "link.txt", .{});

    // `link.txt` is `a.txt`: both edits would be validated against the same on-disk content and the
    // second rename would overwrite the first.
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "one", .replace = "1" },
        .{ .target = .{ .file = "link.txt" }, .find = "two", .replace = "2" },
    } }, .{});
    try testing.expect(!res.ok);
    try testing.expectEqual(@as(usize, 0), res.files_written.len);
    try testing.expectEqualStrings("link.txt", res.stage_failed.?.file);
    try testing.expectEqual(error.AliasedTarget, res.stage_failed.?.err);
    try testing.expectEqualStrings("one two", try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100)));

    // A dry run must not say ok to a plan the real apply refuses.
    const dry = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "one", .replace = "1" },
        .{ .target = .{ .file = "link.txt" }, .find = "two", .replace = "2" },
    } }, .{ .dry_run = true });
    try testing.expect(!dry.ok);
    try testing.expect(dry.dry_run);
    try testing.expectEqual(error.AliasedTarget, dry.stage_failed.?.err);

    // The same file by a different spelling.
    const res2 = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "one", .replace = "1" },
        .{ .target = .{ .file = "d/../a.txt" }, .find = "two", .replace = "2" },
    } }, .{});
    try testing.expectEqual(error.AliasedTarget, res2.stage_failed.?.err);
    try testing.expectEqualStrings("one two", try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(100)));
}

fn applyUnderFailingAllocator(gpa: Allocator) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "foo b" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "b.txt" }, .find = "foo", .replace = "bar" },
    } }, .{});
    defer res.deinit(gpa);
    // Out of memory while staging is reported as a stage failure, with nothing written; the sweep
    // wants it as the OutOfMemory it is.
    if (res.stage_failed) |sf| {
        try testing.expectEqual(@as(usize, 0), res.files_written.len);
        if (sf.err == error.OutOfMemory) return error.OutOfMemory;
        return error.TestUnexpectedResult;
    }
    try testing.expect(res.ok);
    try testing.expectEqual(@as(usize, 2), res.files_written.len);
}

test "apply: no leaks and no swallowed failures under any single allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, applyUnderFailingAllocator, .{});
}

test "apply: a temp that cannot be removed is reported in leftover_temps and write_failed.leftover_temp" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "foo b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "foo c" });
    test_fail_rename_countdown = 2; // b.txt's rename fails ...
    test_fail_delete = true; // ... and so does removing its temp, and c.txt's
    defer {
        test_fail_rename_countdown = 0;
        test_fail_delete = false;
    }
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .target = .{ .file = "a.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "b.txt" }, .find = "foo", .replace = "bar" },
        .{ .target = .{ .file = "c.txt" }, .find = "foo", .replace = "bar" },
    } }, .{});
    try testing.expectEqual(@as(usize, 1), res.files_written.len);
    const own = res.write_failed.?.leftover_temp.?;
    try testing.expect(std.mem.endsWith(u8, own, ".tmp") and std.mem.find(u8, own, ".edt-") != null);
    try testing.expectEqual(@as(usize, 1), res.leftover_temps.len);
    try testing.expect(std.mem.find(u8, res.leftover_temps[0], ".edt-") != null);
    // They are real files: the report is accurate.
    _ = try tmp.dir.statFile(io, own, .{});
    _ = try tmp.dir.statFile(io, res.leftover_temps[0], .{});
}

test "writeFileAtomic: a rename that fails after the temp exists leaves the target intact and no temp behind" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "t.txt", .data = "old" });
    test_fail_rename_countdown = 1;
    defer test_fail_rename_countdown = 0;
    try testing.expectError(error.NoSpaceLeft, writeFileAtomic(io, testing.allocator, tmp.dir, "t.txt", "new"));
    const after = try tmp.dir.readFileAlloc(io, "t.txt", gpa, .limited(100));
    defer gpa.free(after);
    try testing.expectEqualStrings("old", after);
    try expectEntries(io, tmp.dir, "t.txt", 1);
}

test "writeFileAtomic: a 250-byte basename does not overflow the temp name" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var name: [250]u8 = undefined;
    @memset(&name, 'n');
    try tmp.dir.writeFile(io, .{ .sub_path = &name, .data = "old" });
    try writeFileAtomic(io, testing.allocator, tmp.dir, &name, "new");
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("new", try tmp.dir.readFile(io, &name, &buf));
}

test "apply: a refusal or dry run has no write_failed and an empty files_written" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "foo" });
    const res = try apply(io, gpa, tmp.dir, .{ .edits = &.{.{ .target = .{ .file = "a.txt" }, .find = "nope" }} }, .{});
    try testing.expect(!res.ok);
    try testing.expect(res.write_failed == null);
    try testing.expectEqual(@as(usize, 0), res.files_written.len);
}

test "writeFileAtomic: keeps the file's mode, replaces the content whole, leaves no temp file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no executable bit
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "run.sh", .data = "old", .flags = .{ .permissions = .fromMode(0o666) } });
    // 0o666: group/other write bits a typical umask (022) strips from a freshly created temp file, so
    // only the explicit setPermissions in writeFileAtomic can keep them.
    try tmp.dir.setFilePermissions(io, "run.sh", .fromMode(0o666), .{});
    try writeFileAtomic(io, testing.allocator, tmp.dir, "run.sh", "new content");
    var buf: [32]u8 = undefined;
    const n = try tmp.dir.readFile(io, "run.sh", &buf);
    try testing.expectEqualStrings("new content", n);
    const st = try tmp.dir.statFile(io, "run.sh", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o666), st.permissions.toMode() & 0o777);
    try expectEntries(io, tmp.dir, "run.sh", 1);
}

test "writeFileAtomic: a symlink is written through, the link survives" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // symlinks need privilege there
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "old" });
    try tmp.dir.symLink(io, "real.txt", "link.txt", .{});
    try writeFileAtomic(io, testing.allocator, tmp.dir, "link.txt", "new");
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("new", try tmp.dir.readFile(io, "real.txt", &buf));
    const lst = try tmp.dir.statFile(io, "link.txt", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.sym_link, lst.kind);
    try expectEntries(io, tmp.dir, "real.txt", 2);
}

test "conflictResolve: a read-only file is refused as ReadOnlyFile and left byte-identical" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = CONFLICT });
    try setReadOnly(io, tmp.dir, "c.txt", true);
    defer setReadOnly(io, tmp.dir, "c.txt", false) catch {};
    const res = try conflictResolve(io, gpa, tmp.dir, .{ .file = "c.txt", .hunk = 0, .keep = .head });
    try testing.expect(res == .write_failed);
    try testing.expectEqual(error.ReadOnlyFile, res.write_failed.err);
    const after = try tmp.dir.readFileAlloc(io, "c.txt", gpa, .limited(1 << 20));
    defer gpa.free(after);
    try testing.expectEqualStrings(CONFLICT, after);
}

test "simpleEdit: an argument the op has no use for is refused, never silently dropped" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `append --count 0` used to be forced to 1.
    try testing.expectError(error.ArgNotApplicable, simpleEdit(io, gpa, tmp.dir, .{ .op = .append, .file = "a.txt", .replace = "x", .count = 0 }));
    try testing.expectError(error.ArgNotApplicable, simpleEdit(io, gpa, tmp.dir, .{ .op = .append, .file = "a.txt", .find = "x" }));
    // `replace --until X` used to be ignored.
    try testing.expectError(error.ArgNotApplicable, simpleEdit(io, gpa, tmp.dir, .{ .op = .replace, .file = "a.txt", .find = "x", .until = "y" }));
}

test "globFiles: with a non-arena allocator, only the returned paths are left allocated" {
    const gpa = testing.allocator; // leak-checking: any pattern/segment/unmatched-path leak fails the test
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/a.zig", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "d/b.txt", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "1" });
    const files = try globFiles(io, gpa, tmp.dir, "**/*.zig", &.{});
    defer {
        for (files) |f| gpa.free(f);
        gpa.free(files);
    }
    try testing.expectEqual(@as(usize, 1), files.len);
    try testing.expectEqualStrings("d/a.zig", files[0]);
}
