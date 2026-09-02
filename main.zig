//! enixedit — the bulk edits `Edit` structurally cannot do (docs/design/process/enixedit.md,
//! tracker 01M0ZT0WJ).
//!
//! SCOPE, deliberately narrow: multi-file, regex-driven and programmatic edits, plus per-hunk merge
//! conflict resolution. It is NOT for single-site edits — the harness's own `Edit` does those with no
//! shell, no quoting and no heredoc, and 543 of the 721 measured shell-routed edits were exactly that
//! shape. Building a CLI for them would institutionalise the detour instead of removing it.
//!
//! TRANSPORT RULING (enixedit.md): only a file, or an fd the shell did not populate from text, gets
//! bytes past the shell untouched. So: single-line args for the simple verbs, a JSON plan for the
//! compound case, and NO heredoc path at all. The simple verbs desugar to a one-edit plan so there is
//! exactly one execution path.
//!
//! STRICTNESS IS THE PRODUCT. A permissive bulk editor is MORE dangerous than the inline Python it
//! replaces, because it will be trusted more. An anchor matching a number of times other than `count`
//! is a refusal, never a guess — that is precisely what `str.replace` gets wrong in both directions
//! (silently rewriting every occurrence, or silently doing nothing).

const std = @import("std");
const Io = std.Io;
const rx = @import("rx.zig");

pub const Op = enum { replace, insert_after, insert_before, delete, append, regex, replace_between };

/// One edit against one file (or, with `glob` set, against every file the glob discovers — see
/// `glob`'s doc comment). `count` is the REQUIRED number of matches: the run fails unless the anchor
/// matches exactly this many times. Default 1. `count = 0` is not "any" — it is a genuine assertion
/// that the anchor is absent, which makes an idempotence check expressible.
pub const Edit = struct {
    /// Target file. Exactly one of `file` / `glob` is set on the plan JSON an agent writes; `glob`
    /// is expanded into one concrete `Edit` per matched file (with `file` filled in and `glob`
    /// cleared) BEFORE validation runs — see `glob`'s doc comment for why that makes `count`
    /// per-file automatically, with no separate code path.
    file: []const u8 = "",
    /// A file-discovery glob in place of a literal `file` (docs/design/process/enixedit.md's
    /// `--glob`). Supports `*` within one path segment and `**` matching zero or more whole
    /// segments (so it crosses directories); no `?`, no classes, no brace expansion — the same
    /// evidence-minimal-subset stance as the regex op. RULING: `count` is enforced PER FILE, not
    /// aggregated. Expansion turns one glob-edit into N ordinary file-edits sharing the same
    /// op/find/until/replace/count, and the EXISTING whole-plan atomicity (one edit's count wrong
    /// fails everything, nothing written) then makes per-file strictness fall out for free — an
    /// aggregate count would let a zero-match file hide behind a two-match file, which is exactly
    /// the silent-wrong `count` exists to prevent. A glob matching zero files is itself a refusal
    /// (the "silently doing nothing" failure class), never a silent no-op.
    glob: []const u8 = "",
    op: Op = .replace,
    /// Literal anchor text, or a pattern when `op == .regex`, or the START anchor when
    /// `op == .replace_between`. Ignored by `.append`.
    find: []const u8 = "",
    /// The END anchor, used only when `op == .replace_between` (docs/design/process/enixedit.md's
    /// `replace_between`). RULING: the end anchor is searched FORWARD FROM the start anchor and
    /// paired with the NEAREST following match — nesting-naive, not "first start .. last end". The
    /// rejected shape silently swallows everything between two regions as if it were one, which is
    /// exactly the over-broad rewrite this tool exists to refuse; see `regionsOf`'s doc comment.
    until: []const u8 = "",
    /// Replacement / inserted / appended text. Empty for `.delete`. For `op == .replace_between`
    /// this replaces ONLY the interior between the two anchors — both anchors themselves are left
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
    while (std.mem.indexOfPos(u8, hay, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// How many times this edit's anchor matches `src`. `.append` has no anchor, so its count is
/// definitionally 1. `.replace_between`'s count is the number of (start, end) REGIONS `regionsOf`
/// finds, not a byte-anchor count.
pub fn matchCount(gpa: std.mem.Allocator, src: []const u8, e: Edit) !usize {
    return switch (e.op) {
        .append => 1,
        .regex => blk: {
            var re = try rx.compile(gpa, e.find);
            defer re.deinit(gpa);
            break :blk rx.count(re, src);
        },
        .replace_between => blk: {
            var regions = try regionsOf(gpa, src, e.find, e.until);
            defer regions.deinit(gpa);
            break :blk regions.items.len;
        },
        else => countOccurrences(src, e.find),
    };
}

// ---- replace_between: paired-anchor regions ------------------------------------------------------

pub const Region = struct { start: usize, s_end: usize, e_start: usize, e_end: usize };

/// Every (start, end) region of `find .. until` in `src`, RULED nesting-naive: scan left to right,
/// pair each `find` match with the NEAREST following `until` match, then resume scanning immediately
/// after that `until` for the next region.
///
/// This is the deliberate alternative to "first `find` .. LAST `until`", which was rejected because
/// it silently treats N separate regions as one giant region spanning everything between the first
/// start and the last end — swallowing the content BETWEEN regions, which is exactly the over-broad
/// silent rewrite this whole tool exists to refuse. Nesting-naive means a `find` match that falls
/// INSIDE an already-open region is not treated as a separate region — this op serves the corpus's
/// "scan lines, rewrite the block between two headings" shape, not bracket-matching, and a state
/// machine for the latter is deliberately out of scope (enixedit.md "Not built, and why").
///
/// A `find` match with no `until` anywhere after it is simply not counted — that surfaces as an
/// ordinary `count` mismatch (a REFUSAL) rather than a distinct error, the same policy as every other
/// anchor in this file. An empty `find` or `until` matches nothing, same policy as `countOccurrences`.
pub fn regionsOf(gpa: std.mem.Allocator, src: []const u8, find: []const u8, until: []const u8) !std.ArrayList(Region) {
    var out: std.ArrayList(Region) = .empty;
    errdefer out.deinit(gpa);
    if (find.len == 0 or until.len == 0) return out;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, find)) |s| {
        const s_end = s + find.len;
        const e_start = std.mem.indexOfPos(u8, src, s_end, until) orelse break;
        const e_end = e_start + until.len;
        try out.append(gpa, .{ .start = s, .s_end = s_end, .e_start = e_start, .e_end = e_end });
        i = e_end;
    }
    return out;
}

/// Apply one edit to `src`, returning freshly-allocated content. Caller frees. Assumes the count has
/// ALREADY been verified against `src` specifically — `validate` calls this only once its own
/// `matchCount` check on the SAME buffer it is about to fold has already passed. Nothing this
/// buffer feeds ever reaches disk until the whole plan has validated (a failed run leaves the tree
/// byte-identical) — see `validate`'s doc comment for how N edits on the SAME file chain through
/// this function in sequence rather than each reading a stale on-disk snapshot.
pub fn applyToBuf(gpa: std.mem.Allocator, src: []const u8, e: Edit) ![]u8 {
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
        var re = try rx.compile(gpa, e.find);
        defer re.deinit(gpa);
        var i: usize = 0;
        while (i <= src.len) {
            const m = rx.find(re, src, i) orelse break;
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
    while (std.mem.indexOfPos(u8, src, i, e.find)) |at| {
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
    /// order. Only meaningful — and the only thing `main` ever writes to disk — when `ok`. The
    /// caller frees each `.data` and then `files.deinit(gpa)`.
    files: std.ArrayList(FileResult),
};

/// Validate EVERY edit's anchor count, folding each into a PER-FILE in-memory buffer chained in
/// plan order, before any file is written. This is the whole safety story, now including N edits
/// against the SAME file: a plan wrong in its sixth edit never half-applies its first five, AND a
/// second edit that targets a file an earlier edit already touched — a literal duplicate `file` in
/// the plan, or two `--glob`s whose matched sets overlap — is asserted against what the EARLIER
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
pub fn validate(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) !ValidateResult {
    std.debug.assert(out.len >= plan.edits.len);
    var bufs: std.StringArrayHashMapUnmanaged([]u8) = .empty;
    defer bufs.deinit(gpa);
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
        const n = matchCount(gpa, cur, e) catch |err| {
            out[idx] = .{
                .file = e.file,
                .matches = 0,
                .required = e.count,
                .ok = false,
                .note = if (err == rx.Error.UnsupportedPattern)
                    "pattern uses groups/alternation/{m,n} -- unsupported, refused not guessed"
                else
                    "malformed pattern",
            };
            all_ok = false;
            continue;
        };
        const ok = (n == e.count);
        out[idx] = .{ .file = e.file, .matches = n, .required = e.count, .ok = ok };
        if (!ok) {
            all_ok = false;
            continue; // a non-matching edit never folds in; this file's buffer is left as-is
        }
        const next = try applyToBuf(gpa, cur, e);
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

// ---- merge-conflict hunks -----------------------------------------------------------------------

pub const Hunk = struct {
    start: usize,
    mid: usize,
    tail: usize,
    end: usize,
    head_from: usize,
    head_to: usize,
    inc_from: usize,
    inc_to: usize,
};

pub const ConflictError = error{ Unbalanced, Nested };

fn lineEnd(s: []const u8, from: usize) usize {
    const nl = std.mem.indexOfScalarPos(u8, s, from, '\n') orelse return s.len;
    return nl + 1;
}

/// Parse every conflict hunk. REFUSES on unbalanced or nested markers rather than guessing: a
/// malformed conflict is exactly where a resolver must stop, not improvise.
pub fn hunksOf(gpa: std.mem.Allocator, src: []const u8) !std.ArrayList(Hunk) {
    var out: std.ArrayList(Hunk) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < src.len) {
        const at_line_start = (i == 0) or (src[i - 1] == '\n');
        if (at_line_start and std.mem.startsWith(u8, src[i..], "<<<<<<<")) {
            const start = i;
            const head_from = lineEnd(src, i);
            var j = head_from;
            var mid: ?usize = null;
            var tail: ?usize = null;
            while (j < src.len) {
                const ls = (j == 0) or (src[j - 1] == '\n');
                if (ls and std.mem.startsWith(u8, src[j..], "<<<<<<<")) return ConflictError.Nested;
                if (ls and mid == null and std.mem.startsWith(u8, src[j..], "=======")) mid = j;
                if (ls and std.mem.startsWith(u8, src[j..], ">>>>>>>")) {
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
                .head_to = m,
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
pub fn resolveHunk(gpa: std.mem.Allocator, src: []const u8, h: Hunk, keep: Keep, flip: bool) ![]u8 {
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

// ---- glob discovery (docs/design/process/enixedit.md's --glob) ----------------------------------
//
// Deliberately small, the same evidence-minimal stance as the regex subset: `*` matches any run
// (zero or more) of bytes WITHIN one `/`-separated path segment; `**` as a whole segment matches
// zero or more whole segments, so it is the only way to cross a directory boundary. No `?`, no `[...]`
// classes, no brace expansion — none of the 9 corpus glob-discovery cases needed them.

fn globSegMatch(pat: []const u8, s: []const u8) bool {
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

/// `**` matches zero or more WHOLE path segments — the only construct that crosses a `/`. Every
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

fn splitSegs(gpa: std.mem.Allocator, s: []const u8) ![]const []const u8 {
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
/// build cache/output, and the fan-out worktree/scratch dirs — exactly the set `.gitignore` already
/// excludes for "looks like the source tree, isn't" reasons (01M125V5Z). `.claude/worktrees` alone
/// can hold 10+ full checkouts of this same repo during a live fan-out wave; a leading-`**` pattern
/// (`**/*.zig`) is natural to type and would otherwise walk into every one of them, and the per-file
/// `count` assertion matches identically in each, so they would all get EDITED.
///
/// Deliberately NOT "skip every dot-directory": `.claude/skills/`, `.claude/settings.local.json` etc.
/// are tracked, legitimate glob-edit targets (only `worktrees/`, `tmp-agent/` and `gate-preserved/`
/// under `.claude/` are excluded, matching `.gitignore` exactly), so a blanket dot-dir rule would be
/// WRONG, not just imprecise — it would silently make `.claude/skills/**/*.md` match nothing.
///
/// No opt-out flag: nothing in this list is ever a legitimate glob-edit target (a build artifact, a
/// VCS internal, or another agent's live, possibly-mid-edit worktree), and `--file` still reaches
/// any individual path inside one directly if a caller genuinely needs to. A permissive escape hatch
/// on a strictness tool is exactly the kind of addition this tool exists to avoid absent a
/// demonstrated need, and no corpus case has ever needed one.
const excluded_dirs = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    ".claude/worktrees",
    ".claude/tmp-agent",
    ".claude/gate-preserved",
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
///   * a BARE name (`.git`, `.zig-cache`, `zig-out`) matches at ANY depth — `.gitignore`'s `zig-out/`
///     is likewise unanchored. This is 01M16AP06: the original matcher compared the whole relative
///     path with `mem.eql`, so exclusion was root-anchored and `annex/prism/zig-out` —
///     `annex/prism` is a sub-project with its own build outputs — was walked and writable by a `**`
///     glob-edit. A write into a build tree silently rewrites generated artifacts; a write into
///     `.zig-cache` corrupts content-addressed state the compiler trusts to decide what to rebuild.
///   * a '/'-BEARING entry (`.claude/worktrees`) stays ROOT-ANCHORED, because a `.gitignore` pattern
///     containing a slash is anchored to the file's directory. Nothing is lost: the only way a
///     nested `.claude/worktrees` exists is inside another checkout, which is itself under the
///     root-level `.claude/worktrees` and therefore already pruned before the walk gets there.
fn isExcludedDir(path: []const u8) bool {
    for (excluded_dirs) |p| {
        if (std.mem.indexOfScalar(u8, p, '/') != null) {
            if (matchesSegsAt(path, p)) return true;
            continue;
        }
        var it: SegIter = .{ .rest = path };
        while (it.next()) |seg| if (std.mem.eql(u8, seg, p)) return true;
    }
    return false;
}

/// Every regular file under `dir`, `/`-normalized relative path, matching `pattern`, PRUNING
/// `excluded_dirs` — the walk never descends into them at all (not a post-hoc filter), which is what
/// also fixes the secondary "walks the whole `.zig-cache` on every glob-edit" slowness. Sorted so a
/// glob-edit's expansion order — and therefore its reported outcomes — is deterministic across runs,
/// since the walker's own order is documented undefined.
pub fn globFiles(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, pattern: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    const pat_segs = try splitSegs(gpa, pattern);

    var root = try dir.openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walkSelectively(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |ent| {
        if (ent.kind == .directory) {
            if (!isExcludedDir(ent.path)) try walker.enter(io, ent);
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
    /// Glob patterns that matched zero files — each one is its own refusal (see `Edit.glob`'s doc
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
pub fn expandGlobs(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, plan: Plan) !GlobExpansion {
    var edits: std.ArrayList(Edit) = .empty;
    errdefer edits.deinit(gpa);
    var empty: std.ArrayList([]const u8) = .empty;
    errdefer empty.deinit(gpa);
    for (plan.edits) |e| {
        if (e.glob.len == 0) {
            try edits.append(gpa, e);
            continue;
        }
        const files = try globFiles(io, gpa, dir, e.glob);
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

// ---- help ---------------------------------------------------------------------------------------

const VerbHelp = struct { verb: []const u8, text: []const u8 };

/// Per-verb help. Every verb MUST have an entry -- the test below enumerates `verbs` and asserts it,
/// so "every verb supports --help" is structural rather than aspirational.
///
/// Why this exists (trk's lesson, its cli.zig:228): agents reach for `<tool> <verb> --help`
/// reflexively, and without routing it BEFORE dispatch the flag is parsed as a VALUE. In trk that
/// minted a task literally named "--help"; here `enixedit replace --find --help` would search for the
/// literal string "--help". Explaining instead of executing is the only safe reading.
pub const verb_help = [_]VerbHelp{
    .{ .verb = "apply", .text =
    \\enixedit apply --plan <plan.json> [--dry-run]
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
    \\         replace_between it counts REGIONS (see `enixedit help replace_between`), and for a
    \\         glob-edit it is enforced PER FILE (see below), not summed across the set. When TWO
    \\         edits target the same file, the second's count is checked against the FIRST's output,
    \\         not the original file -- chaining is a supported feature, not just a non-crash.
    \\  glob   in place of `file`: discovers the file set instead of naming it (see below). Exactly
    \\         one of file/glob per edit.
    \\
    \\Write the plan with the Write tool, never a heredoc; the content then never touches the shell.
    \\
    \\  enixedit apply --plan /tmp/p.json --dry-run
    \\
    \\--glob (docs/design/process/enixedit.md): `{"glob":"docs/**/*.md","find":"old","replace":"new"}`
    \\expands into one concrete file-edit per match (`*` within a path segment, `**` across segments)
    \\BEFORE validation, so every existing guarantee applies unchanged: `count` is required PER FILE
    \\-- one matched file with the wrong count fails the WHOLE run, same as any other edit -- and a
    \\glob matching ZERO files is its own refusal, never a silent no-op. The walk NEVER descends into
    \\`.git`, `.zig-cache`, `zig-out`, or `.claude/worktrees|tmp-agent|gate-preserved` -- a leading
    \\`**` cannot reach another agent's live worktree or a build artifact, no opt-out.
    },
    .{ .verb = "replace", .text =
    \\enixedit replace --file <f>|--glob <g> --find <s> --to <s> [--count N] [--dry-run]
    \\
    \\Sugar for a one-edit plan. It desugars into the SAME strict path, so it cannot be used to skip
    \\validation: an anchor matching a number of times other than --count fails and writes nothing.
    \\With --glob, --count is enforced PER FILE across every match (see `enixedit help apply`).
    \\
    \\  enixedit replace --file build.zig --find old_name --to new_name --count 3
    \\  enixedit replace --glob "src/**/*.zig" --find old_name --to new_name --count 1
    },
    .{ .verb = "regex", .text =
    \\enixedit regex --file <f>|--glob <g> --find <pattern> --to <s> [--count N] [--dry-run]
    \\
    \\Regex replace over a whole file. SUPPORTED: literals, . [...] (ranges, ^ negation), * + ?,
    \\anchors ^ $, escapes \d \D \w \W \s \S.
    \\
    \\NOT SUPPORTED, and REFUSED rather than mis-parsed: capture groups, alternation |, {m,n}.
    \\Measured over 104 real regex edits in this repo's history, only 5 used a group and 2 a
    \\backreference -- groups buy ~5% of the need at most of an engine's complexity. A pattern using
    \\them is an ERROR, because a silently mis-parsed pattern is a confidently wrong edit.
    \\
    \\  enixedit regex --file x.zig --find f[0-9]+ --to bar --count 2
    },
    .{ .verb = "replace_between", .text =
    \\enixedit replace_between --file <f>|--glob <g> --find <start> --until <end> --to <s>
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
    \\  enixedit replace_between --file docs/CHANGELOG.md --find "## 2026-08-20" --until "## 2026-08-19" --to "- item\n" --count 1
    },
    .{ .verb = "append", .text =
    \\enixedit append --file <f>|--glob <g> --to <s> [--dry-run]
    \\
    \\Append text to the end of a file. There is no anchor, so --count does not apply.
    \\
    \\  enixedit append --file docs/NOTES.md --to "a trailing line"
    },
    .{ .verb = "conflict", .text =
    \\enixedit conflict list    --file <f>
    \\enixedit conflict resolve --file <f> --hunk N --keep head|incoming|both [--flip] [--count M]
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
    \\  enixedit conflict list --file Makefile
    \\  enixedit conflict resolve --file Makefile --hunk 0 --keep both --flip
    },
};

pub const verbs = [_][]const u8{ "apply", "replace", "regex", "replace_between", "append", "conflict" };

const usage =
    \\enixedit — strict bulk edits (docs/design/process/enixedit.md)
    \\
    \\  enixedit apply            --plan <plan.json> [--dry-run]
    \\  enixedit replace          --file <f>|--glob <g> --find <s> --to <s> [--count N]
    \\  enixedit regex            --file <f>|--glob <g> --find <pat> --to <s> [--count N]
    \\  enixedit replace_between  --file <f>|--glob <g> --find <s> --until <s> --to <s> [--count N]
    \\  enixedit append           --file <f>|--glob <g> --to <s>
    \\  enixedit conflict list|resolve --file <f> ...
    \\
    \\  enixedit help [<verb>]      every verb also takes --help
    \\
    \\STRICT BY DESIGN: `count` is an ASSERTION, not a limit. An anchor matching any other number of
    \\times fails the WHOLE run and writes nothing. count:0 asserts absence (an idempotence check).
    \\Nothing is written unless every edit validates. --glob discovers the file set instead of naming
    \\it; count is then enforced PER FILE, and a glob matching zero files is its own refusal.
;

fn helpFor(verb: []const u8) ?[]const u8 {
    for (verb_help) |h| if (std.mem.eql(u8, h.verb, verb)) return h.text;
    return null;
}

fn wantsHelp(args: []const []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    return false;
}

var prevbuf: [72]u8 = undefined;

/// One-line, whitespace-collapsed teaser of a hunk side, so `conflict list` stays scannable.
fn preview(s: []const u8) []const u8 {
    var n: usize = 0;
    var sp = false;
    for (s) |c| {
        if (n + 4 >= prevbuf.len) {
            prevbuf[n] = '.';
            prevbuf[n + 1] = '.';
            prevbuf[n + 2] = '.';
            return prevbuf[0 .. n + 3];
        }
        if (c == '\n' or c == '\t' or c == ' ') {
            if (!sp and n > 0) {
                prevbuf[n] = ' ';
                n += 1;
                sp = true;
            }
            continue;
        }
        sp = false;
        prevbuf[n] = c;
        n += 1;
    }
    if (n == 0) return "(empty)";
    return prevbuf[0..n];
}

// ---- driver -------------------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    // STREAMING, not the default positional `writer()` — the same load-bearing choice enixdeploy's
    // `main` documents at length (01M1G7F9K, measured 2026-09-02; enixnet-zig's `sink.zig` carries
    // the full argument). `Io.File.writer()` writes POSITIONALLY: each writer owns a `pos` starting
    // at 0 and issues `pwrite`. On a TTY or a pipe that silently degrades to streaming, so the bug
    // is invisible; under `> log 2>&1` both fds are ONE regular file and `out` and `err_out` each
    // overwrite the other from offset 0. Constructing them once does not help — the collision is
    // BETWEEN the two writers.
    //
    // enixedit measures clean today only because no single invocation puts bytes on both streams
    // (the report goes to `err_out` and exits, or to `out` and returns) and every failure is an
    // explicit message plus `std.process.exit`, so no `error:` return trace ever reaches fd 2.
    // Both are accidents of the current control flow, not invariants: one warning printed beside a
    // report, or one `try` propagating out of `main`, reproduces 01M1G7F9K with no test that would
    // notice. Streaming removes the trap rather than documenting it, and costs nothing here —
    // single-threaded diagnostics, never the concurrent positional writes positional mode exists for.
    var out_buf: [4096]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    var err_buf: [4096]u8 = undefined;
    var err_w = Io.File.stderr().writerStreaming(io, &err_buf);
    const err_out = &err_w.interface;
    defer err_out.flush() catch {};

    var argl: std.ArrayList([]const u8) = .empty;
    var args_it = init.minimal.args.iterate();
    while (args_it.next()) |a| try argl.append(gpa, a);
    const argv = argl.items;

    if (argv.len < 2) {
        try err_out.writeAll(usage ++ "\n");
        try err_out.flush();
        std.process.exit(2);
    }

    // Help routing BEFORE dispatch, so `--help` is never parsed as a flag VALUE.
    const verb = argv[1];
    if (std.mem.eql(u8, verb, "help") or std.mem.eql(u8, verb, "-h") or std.mem.eql(u8, verb, "--help")) {
        if (argv.len > 2) {
            if (helpFor(argv[2])) |t| {
                try out.writeAll(t);
                try out.writeAll("\n");
                return;
            }
        }
        try out.writeAll(usage ++ "\n");
        return;
    }
    if (wantsHelp(argv[2..])) {
        try out.writeAll(helpFor(verb) orelse usage);
        try out.writeAll("\n");
        return;
    }

    var dry_run = false;
    var flip = false;
    var plan_path: ?[]const u8 = null;
    var f_file: ?[]const u8 = null;
    var f_glob: ?[]const u8 = null;
    var f_find: ?[]const u8 = null;
    var f_until: ?[]const u8 = null;
    var f_to: []const u8 = "";
    var f_count: ?usize = null;
    var f_hunk: ?usize = null;
    var f_keep: ?Keep = null;
    var sub: ?[]const u8 = null;

    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--flip")) {
            flip = true;
        } else if (std.mem.eql(u8, a, "--plan") and i + 1 < argv.len) {
            i += 1;
            plan_path = argv[i];
        } else if (std.mem.eql(u8, a, "--file") and i + 1 < argv.len) {
            i += 1;
            f_file = argv[i];
        } else if (std.mem.eql(u8, a, "--glob") and i + 1 < argv.len) {
            i += 1;
            f_glob = argv[i];
        } else if (std.mem.eql(u8, a, "--find") and i + 1 < argv.len) {
            i += 1;
            f_find = argv[i];
        } else if (std.mem.eql(u8, a, "--until") and i + 1 < argv.len) {
            i += 1;
            f_until = argv[i];
        } else if (std.mem.eql(u8, a, "--to") and i + 1 < argv.len) {
            i += 1;
            f_to = argv[i];
        } else if (std.mem.eql(u8, a, "--count") and i + 1 < argv.len) {
            i += 1;
            f_count = std.fmt.parseInt(usize, argv[i], 10) catch {
                try err_out.writeAll("enixedit: --count must be a non-negative integer\n");
                try err_out.flush();
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--hunk") and i + 1 < argv.len) {
            i += 1;
            f_hunk = std.fmt.parseInt(usize, argv[i], 10) catch {
                try err_out.writeAll("enixedit: --hunk must be a non-negative integer\n");
                try err_out.flush();
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--keep") and i + 1 < argv.len) {
            i += 1;
            if (std.mem.eql(u8, argv[i], "head")) {
                f_keep = .head;
            } else if (std.mem.eql(u8, argv[i], "incoming")) {
                f_keep = .incoming;
            } else if (std.mem.eql(u8, argv[i], "both")) {
                f_keep = .both;
            } else {
                try err_out.writeAll("enixedit: --keep must be head, incoming or both\n");
                try err_out.flush();
                std.process.exit(2);
            }
        } else if (sub == null and a.len > 0 and a[0] != '-') {
            sub = a;
        } else {
            var buf: [256]u8 = undefined;
            const m = try std.fmt.bufPrint(&buf, "enixedit: unknown argument '{s}' (try: enixedit {s} --help)\n", .{ a, verb });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
    }

    const cwd = Io.Dir.cwd();
    var line: [2048]u8 = undefined;

    if (std.mem.eql(u8, verb, "conflict")) {
        const file = f_file orelse {
            try err_out.writeAll("enixedit conflict: --file is required (try: enixedit conflict --help)\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const src = cwd.readFileAlloc(io, file, gpa, .limited(64 << 20)) catch {
            const m = try std.fmt.bufPrint(&line, "enixedit: cannot read '{s}'\n", .{file});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        var hs = hunksOf(gpa, src) catch |err| {
            const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- {s} conflict markers in '{s}'; nothing written.\n", .{ if (err == ConflictError.Nested) "nested" else "unbalanced", file });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(1);
        };
        defer hs.deinit(gpa);

        const s = sub orelse "list";
        if (std.mem.eql(u8, s, "list")) {
            const m0 = try std.fmt.bufPrint(&line, "{s}: {d} conflict hunk(s)\n", .{ file, hs.items.len });
            try out.writeAll(m0);
            for (hs.items, 0..) |h, idx| {
                const hp = preview(src[h.head_from..h.head_to]);
                const m1 = try std.fmt.bufPrint(&line, "  hunk {d}  bytes {d}..{d}\n    head    : {s}\n", .{ idx, h.start, h.end, hp });
                try out.writeAll(m1);
                const ip = preview(src[h.inc_from..h.inc_to]);
                const m2 = try std.fmt.bufPrint(&line, "    incoming: {s}\n", .{ip});
                try out.writeAll(m2);
            }
            return;
        }
        if (!std.mem.eql(u8, s, "resolve")) {
            try err_out.writeAll("enixedit conflict: subcommand must be `list` or `resolve`\n");
            try err_out.flush();
            std.process.exit(2);
        }
        const keep = f_keep orelse {
            try err_out.writeAll("enixedit conflict resolve: --keep head|incoming|both is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        // Silently ignoring a flag that cannot apply is the anti-pattern this tool exists to avoid.
        if (flip and keep != .both) {
            try err_out.writeAll("enixedit: --flip only applies to --keep both (it selects which side comes FIRST)\n");
            try err_out.flush();
            std.process.exit(2);
        }
        if (f_count) |want| {
            if (hs.items.len != want) {
                const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- '{s}' has {d} conflict(s), --count asserted {d}; nothing written.\n", .{ file, hs.items.len, want });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            }
        }
        const hn = f_hunk orelse {
            try err_out.writeAll("enixedit conflict resolve: --hunk N is required (see `conflict list`)\n");
            try err_out.flush();
            std.process.exit(2);
        };
        if (hn >= hs.items.len) {
            const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- '{s}' has {d} hunk(s); --hunk {d} does not exist.\n", .{ file, hs.items.len, hn });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(1);
        }
        const next = try resolveHunk(gpa, src, hs.items[hn], keep, flip);
        if (dry_run) {
            const m = try std.fmt.bufPrint(&line, "DRY RUN -- would resolve '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) would remain.\n", .{ file, hn, @tagName(keep), if (flip) " (flipped)" else "", hs.items.len - 1 });
            try out.writeAll(m);
            return;
        }
        try cwd.writeFile(io, .{ .sub_path = file, .data = next });
        const m = try std.fmt.bufPrint(&line, "resolved '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) remain.\n", .{ file, hn, @tagName(keep), if (flip) " (flipped)" else "", hs.items.len - 1 });
        try out.writeAll(m);
        return;
    }

    if (flip) {
        try err_out.writeAll("enixedit: --flip only applies to `conflict resolve --keep both`\n");
        try err_out.flush();
        std.process.exit(2);
    }

    var plan: Plan = undefined;
    if (std.mem.eql(u8, verb, "apply")) {
        const p = plan_path orelse {
            try err_out.writeAll("enixedit apply: --plan <file.json> is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const text = cwd.readFileAlloc(io, p, gpa, .limited(16 << 20)) catch {
            const m = try std.fmt.bufPrint(&line, "enixedit: cannot read plan '{s}'\n", .{p});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        const parsed = std.json.parseFromSlice(Plan, gpa, text, .{}) catch |err| {
            const m = try std.fmt.bufPrint(&line, "enixedit: plan '{s}' is not valid JSON ({s})\n", .{ p, @errorName(err) });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        plan = parsed.value;
    } else if (std.mem.eql(u8, verb, "replace") or std.mem.eql(u8, verb, "regex") or std.mem.eql(u8, verb, "append") or std.mem.eql(u8, verb, "replace_between")) {
        if (f_file != null and f_glob != null) {
            const m = try std.fmt.bufPrint(&line, "enixedit {s}: --file and --glob are mutually exclusive\n", .{verb});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
        if (f_file == null and f_glob == null) {
            const m = try std.fmt.bufPrint(&line, "enixedit {s}: --file or --glob is required (try: enixedit {s} --help)\n", .{ verb, verb });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
        const is_append = std.mem.eql(u8, verb, "append");
        const is_between = std.mem.eql(u8, verb, "replace_between");
        if (!is_append and f_find == null) {
            const m = try std.fmt.bufPrint(&line, "enixedit {s}: --find is required\n", .{verb});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
        if (is_between and f_until == null) {
            try err_out.writeAll("enixedit replace_between: --until is required (try: enixedit replace_between --help)\n");
            try err_out.flush();
            std.process.exit(2);
        }
        const one = try gpa.alloc(Edit, 1);
        one[0] = .{
            .file = f_file orelse "",
            .glob = f_glob orelse "",
            .op = if (is_append) .append else if (is_between) .replace_between else if (std.mem.eql(u8, verb, "regex")) .regex else .replace,
            .find = f_find orelse "",
            .until = f_until orelse "",
            .replace = f_to,
            .count = if (is_append) 1 else (f_count orelse 1),
        };
        plan = .{ .edits = one };
    } else {
        try err_out.writeAll(usage ++ "\n");
        try err_out.flush();
        std.process.exit(2);
    }

    if (plan.edits.len == 0) {
        try err_out.writeAll("enixedit: plan contains no edits\n");
        try err_out.flush();
        std.process.exit(2);
    }
    for (plan.edits) |e| {
        if (e.file.len != 0 and e.glob.len != 0) {
            try err_out.writeAll("enixedit: an edit cannot set both `file` and `glob`\n");
            try err_out.flush();
            std.process.exit(2);
        }
        if (e.file.len == 0 and e.glob.len == 0) {
            try err_out.writeAll("enixedit: every edit needs `file` or `glob`\n");
            try err_out.flush();
            std.process.exit(2);
        }
    }

    // Glob expansion runs BEFORE validation: every glob-edit becomes N ordinary file-edits, so
    // validate()/applyToBuf() need no glob-awareness and per-file `count` strictness + whole-plan
    // atomicity fall out of the existing one-edit-per-file machinery unchanged.
    const expansion = try expandGlobs(io, gpa, cwd, plan);
    const expanded: Plan = .{ .edits = expansion.edits.items };

    var report: std.ArrayList(u8) = .empty;
    var nfail: usize = expansion.empty.items.len;
    for (expansion.empty.items) |pat| {
        const t = try std.fmt.bufPrint(&line, "  FAIL {s}  (glob matched no files)\n", .{pat});
        try report.appendSlice(gpa, t);
    }

    var outcomes: []Outcome = &.{};
    var vres: ValidateResult = .{ .ok = true, .files = .empty };
    if (expanded.edits.len != 0) {
        outcomes = try gpa.alloc(Outcome, expanded.edits.len);
        vres = try validate(io, gpa, cwd, expanded, outcomes);
    }
    const all_ok = expansion.empty.items.len == 0 and vres.ok;

    for (outcomes) |o| {
        if (!o.ok) nfail += 1;
        const t = if (o.note.len != 0)
            try std.fmt.bufPrint(&line, "{s} {s}  matches={d} required={d}  ({s})\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required, o.note })
        else
            try std.fmt.bufPrint(&line, "{s} {s}  matches={d} required={d}\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required });
        try report.appendSlice(gpa, t);
    }

    if (!all_ok) {
        const t = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- {d} edit(s) did not match exactly; NOTHING was written.\n", .{nfail});
        try report.appendSlice(gpa, t);
        try err_out.writeAll(report.items);
        try err_out.flush();
        std.process.exit(1);
    }
    if (dry_run) {
        try report.appendSlice(gpa, "enixedit: DRY RUN -- all edits validated; nothing written.\n");
        try out.writeAll(report.items);
        return;
    }
    // ONE write per distinct FILE (not per edit): `vres.files` already holds each file's content
    // with every edit that targeted it folded in, in order, by `validate` -- there is no separate
    // read-modify-write pass here to re-diverge from what was validated (01M125V5V).
    for (vres.files.items) |fr| {
        try cwd.writeFile(io, .{ .sub_path = fr.file, .data = fr.data });
    }
    const done = try std.fmt.bufPrint(&line, "enixedit: applied {d} edit(s) across {d} file(s).\n", .{ expanded.edits.len, vres.files.items.len });
    try report.appendSlice(gpa, done);
    try out.writeAll(report.items);
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;

/// Test helper: run `validate`, free every returned buffer immediately, and hand back just the
/// bool. Most `validate` tests below only care about `.ok` plus the `out` outcomes array they
/// already pass in; this keeps those assertions one-line even though `validate` now also returns
/// owned per-file buffers (needed by the tests that DO inspect final content -- see the
/// same-file-chaining tests, which call `validate` directly instead).
fn validOk(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) !bool {
    var r = try validate(io, gpa, dir, plan, out);
    for (r.files.items) |f| gpa.free(f.data);
    r.files.deinit(gpa);
    return r.ok;
}

test "every verb has a --help entry (structural, not aspirational)" {
    // trk's lesson: agents type `<tool> <verb> --help` reflexively, and a verb without an entry
    // silently falls back to generic usage, which reads as "this verb has no options".
    try testing.expectEqual(verbs.len, verb_help.len);
    for (verbs) |v| try testing.expect(helpFor(v) != null);
    for (verb_help) |h| {
        try testing.expect(h.text.len > 80); // a stub is not help
        try testing.expect(std.mem.indexOf(u8, h.text, "enixedit ") != null); // carries a synopsis
    }
}

test "wantsHelp finds the flag anywhere in the args" {
    try testing.expect(wantsHelp(&.{ "--file", "x", "--help" }));
    try testing.expect(wantsHelp(&.{"-h"}));
    try testing.expect(!wantsHelp(&.{ "--file", "x" }));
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
    const a = try applyToBuf(gpa, src, .{ .file = "x", .op = .replace, .find = "WORLD", .replace = "zig" });
    defer gpa.free(a);
    try testing.expectEqualStrings("hello zig end", a);
    const b = try applyToBuf(gpa, src, .{ .file = "x", .op = .delete, .find = "WORLD " });
    defer gpa.free(b);
    try testing.expectEqualStrings("hello end", b);
    const c = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_after, .find = "WORLD", .replace = "!" });
    defer gpa.free(c);
    try testing.expectEqualStrings("hello WORLD! end", c);
    const d = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_before, .find = "WORLD", .replace = ">" });
    defer gpa.free(d);
    try testing.expectEqualStrings("hello >WORLD end", d);
    const e = try applyToBuf(gpa, src, .{ .file = "x", .op = .append, .replace = "!!" });
    defer gpa.free(e);
    try testing.expectEqualStrings("hello WORLD end!!", e);
}

test "regex op replaces every match and counts them" {
    const gpa = testing.allocator;
    const e: Edit = .{ .file = "x", .op = .regex, .find = "f[0-9]+", .replace = "N", .count = 2 };
    try testing.expectEqual(@as(usize, 2), try matchCount(gpa, "f1 and f22 and g3", e));
    const got = try applyToBuf(gpa, "f1 and f22 and g3", e);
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
    try testing.expect(std.mem.indexOf(u8, out[0].note, "unsupported") != null);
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
    try testing.expectEqual(@as(usize, 2), try matchCount(gpa, src, e));
    const got = try applyToBuf(gpa, src, e);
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

    const files = try globFiles(io, gpa, tmp.dir, "**/*.zig");
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("a.zig", files[0]);
    try testing.expectEqualStrings("sub/b.zig", files[1]);
}

test "globFiles: 01M125V5Z -- a leading ** NEVER reaches .claude/worktrees, .zig-cache or zig-out, but DOES reach a legitimate dot-dir child like .claude/skills" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Stand-in for a live fan-out wave: a whole second checkout of this same repo nested under
    // .claude/worktrees, plus the other two excluded dirs and a build artifact tree.
    try tmp.dir.createDirPath(io, ".claude/worktrees/agent-1/tools/enixedit");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/worktrees/agent-1/tools/enixedit/main.zig", .data = "1" });
    try tmp.dir.createDirPath(io, ".claude/tmp-agent");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/tmp-agent/scratch.zig", .data = "1" });
    try tmp.dir.createDirPath(io, ".claude/gate-preserved");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/gate-preserved/evidence.zig", .data = "1" });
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

    const files = try globFiles(io, gpa, tmp.dir, "**/*.zig");
    for (files) |f| {
        try testing.expect(!std.mem.startsWith(u8, f, ".claude/worktrees/"));
        try testing.expect(!std.mem.startsWith(u8, f, ".claude/tmp-agent/"));
        try testing.expect(!std.mem.startsWith(u8, f, ".claude/gate-preserved/"));
        try testing.expect(!std.mem.startsWith(u8, f, ".zig-cache/"));
        try testing.expect(!std.mem.startsWith(u8, f, "zig-out/"));
        try testing.expect(!std.mem.startsWith(u8, f, ".git/"));
    }
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings(".claude/skills/foo.zig", files[0]);
    try testing.expectEqualStrings("real.zig", files[1]);
}

test "isExcludedDir: segment-aligned match only -- a directory merely PREFIXED by an excluded name is not excluded" {
    try testing.expect(isExcludedDir(".git"));
    try testing.expect(isExcludedDir(".claude/worktrees"));
    try testing.expect(!isExcludedDir(".claude"));
    try testing.expect(!isExcludedDir(".claude/skills"));
    try testing.expect(!isExcludedDir("zig-out-old")); // name PREFIX, not the real dir
}

test "isExcludedDir: 01M16AP06 -- a bare name is DEPTH-INDEPENDENT, a multi-segment entry stays root-anchored (gitignore parity)" {
    // EXCLUDES: the nested build dirs the root-anchored matcher walked straight into.
    try testing.expect(isExcludedDir("annex/prism/zig-out"));
    try testing.expect(isExcludedDir("annex/prism/.zig-cache"));
    try testing.expect(isExcludedDir("annex/prism/.git"));
    try testing.expect(isExcludedDir("a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/s/t/u/v/zig-out")); // past the old 64-byte cap
    try testing.expect(isExcludedDir("zig-out/bin")); // an excluded name as an ANCESTOR, not just the leaf
    try testing.expect(isExcludedDir("annex\\prism\\zig-out")); // backslashes normalize the same as at root

    // INCLUDES: ordinary source dirs, including ones whose names merely resemble an excluded entry,
    // at the SAME nesting depth. Without these the exclusion could be "return true" and still pass.
    try testing.expect(!isExcludedDir("annex/prism/src"));
    try testing.expect(!isExcludedDir("annex/prism/zig-out-old")); // segment PREFIX
    try testing.expect(!isExcludedDir("annex/prism/my-zig-out")); // segment SUFFIX
    try testing.expect(!isExcludedDir("annex/zig-outer/prism"));
    try testing.expect(!isExcludedDir("annex/prism/.zig-cache-notes"));

    // A '/'-bearing entry keeps .gitignore's own rule: `.claude/worktrees/` is anchored to the repo
    // root, so a `.claude/worktrees` appearing INSIDE some other directory is not it.
    try testing.expect(!isExcludedDir("annex/prism/.claude/worktrees"));
    try testing.expect(!isExcludedDir("worktrees"));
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
    // excluded name. A matcher that excluded by substring — or by "any dot-dir" — would eat these.
    try tmp.dir.createDirPath(io, "annex/prism/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/src/prism.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "annex/prism/zig-out-old");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/zig-out-old/keep.zig", .data = "1" });
    try tmp.dir.createDirPath(io, "annex/prism/.zig-cache-notes");
    try tmp.dir.writeFile(io, .{ .sub_path = "annex/prism/.zig-cache-notes/keep.zig", .data = "1" });

    const files = try globFiles(io, gpa, tmp.dir, "**/*.zig");
    for (files) |f| {
        try testing.expect(std.mem.indexOf(u8, f, "/zig-out/") == null);
        try testing.expect(std.mem.indexOf(u8, f, "/.zig-cache/") == null);
        try testing.expect(std.mem.indexOf(u8, f, "/.git/") == null);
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
    const expansion = try expandGlobs(io, gpa, tmp.dir, plan);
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
    const expansion = try expandGlobs(io, gpa, tmp.dir, plan);
    try testing.expectEqual(@as(usize, 1), expansion.empty.items.len);
    try testing.expectEqualStrings("*.md", expansion.empty.items[0]);
    try testing.expectEqual(@as(usize, 0), expansion.edits.items.len);
}
