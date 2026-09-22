// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `doclint` -- the merge-time doc-landing lint (Enix decision `01M31EFPH`, ruled 2026-09-21;
//! built under Enix tracker task `01M31GS8R`). It exists to refuse a merge whose incoming commits
//! touch `src/**` with no same-commit `docs/**` hunk -- the measured failure this closes: 36
//! merges (34 substantive) landed undocumented across ONE continuous session before this existed,
//! spanning the birth of this whole MCP server plus two external hardening review waves.
//! `01M31EFPH`'s tracker body carries the full rationale and the reasoning for why a NORM (a
//! `workbench/CLAUDE.md` line alone) cannot fix this -- do not re-derive it here, and do not
//! re-open the fork it already closed.
//!
//! THE RULE, per COMMIT, never per branch or per merge: CLAUDE.md's landing-time rule is "the
//! commit that lands a mechanism updates its doc, in that SAME commit" -- pairing at branch
//! granularity would let doc and code drift apart WITHIN a multi-commit lane and still pass, which
//! defeats the whole point (a reviewer or a future `git bisect` reading one commit's diff must see
//! the doc update beside the code it describes, not three commits later). A commit whose changed
//! paths include one under `src/` is a VIOLATION unless the SAME commit also changes a path under
//! `docs/` (either `docs/CHANGELOG.md` or a design doc -- this repo's whole `docs/` tree today is
//! exactly those two kinds of file, `CHANGELOG.md` plus `design.md`/`server.md`, so "any path under
//! `docs/`" is the doc-hunk test and needs no per-filename allowlist that a future new design doc
//! would otherwise have to be added to), OR the commit message carries the `Doc-Exempt:` escape
//! line (see `isEscaped`).
//!
//! PURE LOGIC ONLY -- this module does no I/O and spawns nothing. `evaluate` takes a commit's
//! already-read changed-path list and message text and returns a verdict, the same split
//! `git_tools.zig`'s `classifyPush` already uses in this repository ("a pure function ... tested
//! directly against canned ... text, with no process spawned at all"), so the decision logic is
//! unit-tested without a real git child. `doclint_main.zig` is the thin git-invoking shell around
//! it (`git rev-list` / `git diff-tree` / `git log`) plus the CLI and the git-hook entry point.
const std = @import("std");

/// The escape hatch (`01M31EFPH`'s own body: "a commit-message token is the obvious one," made
/// concrete here). Matched as a whole LINE, never a substring anywhere in the message, so the word
/// "exempt" appearing in ordinary prose can never accidentally disable the lint. Spelled as a
/// git-trailer (`Key: value`, the same shape as `Co-Authored-By:`) so a plain `git log --grep
/// '^Doc-Exempt:'` (or `git interpret-trailers --parse`) can count real usage on demand -- the
/// task's own requirement that the escape "must itself be greppable."
pub const escape_prefix = "Doc-Exempt:";

/// True iff `message` carries a `Doc-Exempt:` line with a non-empty reason after the colon. A bare
/// `Doc-Exempt:` with nothing after it is refused as a rubber stamp, not an exemption -- the same
/// shape `docs/debugging.md` rule 5 already forbids for an assertion carrying no real content.
pub fn isEscaped(message: []const u8) bool {
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, escape_prefix)) {
            const rest = std.mem.trim(u8, trimmed[escape_prefix.len..], " \t");
            if (rest.len > 0) return true;
        }
    }
    return false;
}

/// True iff any entry in `paths` falls under `prefix` (`"src/"` or `"docs/"`). A plain path-PREFIX
/// match, not a glob: `git diff-tree --name-only`'s output is already a flat repo-relative path
/// list, so no glob engine is needed for a single fixed top-level directory.
pub fn touchesPrefix(paths: []const []const u8, prefix: []const u8) bool {
    for (paths) |p| if (std.mem.startsWith(u8, p, prefix)) return true;
    return false;
}

pub const Verdict = struct {
    touches_src: bool,
    touches_docs: bool,
    escaped: bool,

    /// A violation is a `src/**` change with no same-commit `docs/**` hunk and no escape line.
    pub fn violates(self: Verdict) bool {
        return self.touches_src and !self.touches_docs and !self.escaped;
    }
};

pub fn evaluate(paths: []const []const u8, message: []const u8) Verdict {
    return .{
        .touches_src = touchesPrefix(paths, "src/"),
        .touches_docs = touchesPrefix(paths, "docs/"),
        .escaped = isEscaped(message),
    };
}

const testing = std.testing;

test "a src-only commit with no doc hunk and no escape violates (the RED case)" {
    const paths = [_][]const u8{"src/foo.zig"};
    const v = evaluate(&paths, "add a thing\n");
    try testing.expect(v.violates());
}

test "a src commit carrying a docs/CHANGELOG.md hunk in the SAME commit does not violate" {
    const paths = [_][]const u8{ "src/foo.zig", "docs/CHANGELOG.md" };
    const v = evaluate(&paths, "add a thing, document it\n");
    try testing.expect(!v.violates());
    try testing.expect(v.touches_docs);
}

test "a src commit carrying a design-doc hunk (not CHANGELOG) does not violate" {
    const paths = [_][]const u8{ "src/foo.zig", "docs/server.md" };
    const v = evaluate(&paths, "add a thing\n");
    try testing.expect(!v.violates());
}

test "a doc-only commit never violates (there is no src/** change to pair)" {
    const paths = [_][]const u8{"docs/CHANGELOG.md"};
    const v = evaluate(&paths, "curate the changelog\n");
    try testing.expect(!v.violates());
    try testing.expect(!v.touches_src);
}

test "the Doc-Exempt escape line clears an otherwise-violating src-only commit" {
    const paths = [_][]const u8{"src/foo.zig"};
    const v = evaluate(&paths, "pure refactor, no behavior change\n\nDoc-Exempt: mechanical rename, no doc content changed\n");
    try testing.expect(!v.violates());
    try testing.expect(v.escaped);
}

test "a bare Doc-Exempt with no reason is NOT an escape -- rubber stamp refused (paired positive/negative)" {
    const paths = [_][]const u8{"src/foo.zig"};
    const v = evaluate(&paths, "add a thing\n\nDoc-Exempt:\n");
    try testing.expect(v.violates());
    try testing.expect(!v.escaped);
}

test "Doc-Exempt appearing mid-sentence, not starting its own line, is not an escape" {
    const paths = [_][]const u8{"src/foo.zig"};
    const v = evaluate(&paths, "we discussed Doc-Exempt: markers today but this is prose, not the trailer\n");
    try testing.expect(v.violates());
}

/// The sha named by a `GITHEAD_<40-hex-sha>` environment variable, when `names` (the caller's
/// environment variable NAMES -- never values) carries EXACTLY one. Git sets one such variable per
/// merge parent, keyed by commit sha with the branch name as ITS value, and it is set at
/// `pre-merge-commit` hook time -- unlike `MERGE_HEAD`, MEASURED live (git 2.47.3, 2026-09-22) to
/// NOT YET be written to `.git/MERGE_HEAD` at that instant: `git rev-parse MERGE_HEAD` inside a
/// real `pre-merge-commit` hook returned "ambiguous argument ... unknown revision", even though
/// `.git/AUTO_MERGE` and the updated index already existed, and `.git/MERGE_HEAD` did not appear on
/// disk until AFTER the hook returned. `doclint_main.zig`'s `main` uses this as the head default
/// instead of `MERGE_HEAD` for exactly that reason. Returns `null` on zero matches (no merge in
/// progress -- the caller falls back to trying the literal ref `MERGE_HEAD`, which IS what exists
/// outside the automatic hook path, e.g. after a manual `git merge --no-commit`) or more than one
/// (an octopus merge; out of scope for a two-parent lane-merge lint, so the caller refuses rather
/// than guessing which parent to check).
pub fn githeadSha(names: []const []const u8) ?[]const u8 {
    const prefix = "GITHEAD_";
    var found: ?[]const u8 = null;
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        const rest = name[prefix.len..];
        if (rest.len != 40) continue;
        var all_hex = true;
        for (rest) |c| {
            if (!std.ascii.isHex(c)) {
                all_hex = false;
                break;
            }
        }
        if (!all_hex) continue;
        if (found != null) return null; // ambiguous (octopus merge) -- refuse to guess
        found = rest;
    }
    return found;
}

test "githeadSha: exactly one GITHEAD_<sha> name resolves to its sha" {
    const names = [_][]const u8{ "PATH", "GITHEAD_2593eee60c6a3310e69563567da50017a201b6c8", "HOME" };
    try testing.expectEqualStrings("2593eee60c6a3310e69563567da50017a201b6c8", githeadSha(&names).?);
}

test "githeadSha: no GITHEAD_ name -- not a merge -- is null, not a guess" {
    const names = [_][]const u8{ "PATH", "HOME" };
    try testing.expect(githeadSha(&names) == null);
}

test "githeadSha: two GITHEAD_<sha> names (an octopus merge) is null, not a silent pick of one" {
    const names = [_][]const u8{
        "GITHEAD_2593eee60c6a3310e69563567da50017a201b6c8",
        "GITHEAD_1111111111111111111111111111111111111111",
    };
    try testing.expect(githeadSha(&names) == null);
}

test "githeadSha: a wrong-length or non-hex suffix does not match" {
    const names = [_][]const u8{ "GITHEAD_tooshort", "GITHEAD_gggggggggggggggggggggggggggggggggggggggg" };
    try testing.expect(githeadSha(&names) == null);
}

test "touchesPrefix: exact directory prefix, not a substring of a sibling name" {
    // 'srcfoo/x' must NOT be confused with 'src/x' -- startsWith on the prefix WITH its trailing
    // slash is what makes this exact rather than a bare substring match.
    const paths = [_][]const u8{"srcfoo/x.zig"};
    try testing.expect(!touchesPrefix(&paths, "src/"));
}
