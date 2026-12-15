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

/// The file that IS the Linux implementation of the platform layer: the one place `std.os.linux` is
/// reached by design (docs/server.md "Platforms").
pub const linux_layer_file = "src/platform_linux.zig";

/// How much of a file an allowlist entry exempts.
pub const ReachScope = enum {
    /// Every line.
    whole_file,
    /// Only the lines from the file's first top-level `test` on: its test section, including the helpers
    /// the tests use. Production code above it still may not name `std.os.linux`.
    from_first_test,
};

/// Files other than the layer that may name `std.os.linux`, each with the reason. Every entry is a
/// debt or a fixture, never a convenience: a new tool-module use is moved behind `platform`, not added
/// here.
pub const linux_reach_allowlist = [_]struct { path: []const u8, scope: ReachScope, reason: []const u8 }{
    .{
        .path = "src/test_support.zig",
        .scope = .whole_file,
        .reason = "imported by tests only and unreachable from an executable; its `mkfifo` fixture makes a FIFO " ++
            "with `mknod(2)`, which `Io.Dir` has no wrapper for, and skips on Windows",
    },
    .{
        .path = "src/proc.zig",
        .scope = .from_first_test,
        .reason = "its test section's `linux` alias is used only by the host tests of the Linux implementation " ++
            "(pidfd, waitid, signal and pipe tests), which skip on Windows",
    },
};

/// The 1-based line of the first top-level `test` in `source` (a line that starts, at column 0, with
/// `test` and a space or a quote), or null when there is none. A multi-line string line starts with
/// `\\` after its indent, so it can never be mistaken for one.
pub fn firstTestLine(source: []const u8) ?usize {
    var it = std.mem.splitScalar(u8, source, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        n += 1;
        if (std.mem.startsWith(u8, line, "test ") or std.mem.startsWith(u8, line, "test\"")) return n;
    }
    return null;
}

/// Whether line `line` of `source`, the file at `path` (relative to the repository root, `/`-separated),
/// may name `std.os.linux`.
pub fn linuxReachAllowed(path: []const u8, source: []const u8, line: usize) bool {
    if (std.mem.eql(u8, path, linux_layer_file)) return true;
    for (linux_reach_allowlist) |a| {
        if (!std.mem.eql(u8, path, a.path)) continue;
        switch (a.scope) {
            .whole_file => return true,
            .from_first_test => return if (firstTestLine(source)) |t| line >= t else false,
        }
    }
    return false;
}

/// One `std.os.linux` reach: the 1-based line it is on.
pub const LinuxReach = struct { line: usize, text: []const u8 };

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Zig source `text` with every `//` comment, every string or character literal body and every
/// multi-line string line (`\\ ...`) blanked to spaces: the same length, with newlines and so every
/// offset and line number kept, so a mention in prose or in a message never counts as code.
/// `literal_starts` holds the offset of the opening quote of each string literal (and of each
/// multi-line string line) whose content starts with the `literal_prefix` the caller asked for.
pub const MaskedSource = struct {
    code: []u8,
    literal_starts: []usize,

    pub fn deinit(self: MaskedSource, gpa: std.mem.Allocator) void {
        gpa.free(self.code);
        gpa.free(self.literal_starts);
    }
};

/// The one Zig source masker: `doclint`'s `std.os.linux` reach scan and the procfs read guard both
/// read their code through it. Works on the whole file, so a line of any length is masked whole.
pub fn maskZigSource(gpa: std.mem.Allocator, text: []const u8, literal_prefix: []const u8) !MaskedSource {
    const out = try gpa.dupe(u8, text);
    errdefer gpa.free(out);
    var starts: std.ArrayList(usize) = .empty;
    errdefer starts.deinit(gpa);

    const n = text.len;
    var i: usize = 0;
    while (i < n) {
        const c = text[i];
        if (std.mem.startsWith(u8, text[i..], "//")) {
            const j = std.mem.findScalarPos(u8, text, i, '\n') orelse n;
            blankRange(out, i, j);
            i = j;
        } else if (std.mem.startsWith(u8, text[i..], "\\\\")) { // a multi-line string line
            const j = std.mem.findScalarPos(u8, text, i, '\n') orelse n;
            if (literal_prefix.len > 0 and std.mem.startsWith(u8, text[i + 2 .. j], literal_prefix)) try starts.append(gpa, i);
            blankRange(out, i, j);
            i = j;
        } else if (c == '"' or c == '\'') {
            var j = i + 1;
            while (j < n and text[j] != c and text[j] != '\n') j += if (text[j] == '\\') 2 else 1;
            j = @min(j, n);
            if (c == '"' and literal_prefix.len > 0 and std.mem.startsWith(u8, text[i + 1 .. j], literal_prefix)) try starts.append(gpa, i);
            blankRange(out, i + 1, j);
            i = j + 1;
        } else {
            i += 1;
        }
    }
    return .{ .code = out, .literal_starts = try starts.toOwnedSlice(gpa) };
}

fn blankRange(out: []u8, a: usize, b: usize) void {
    for (out[a..b]) |*ch| {
        if (ch.* != '\n') ch.* = ' ';
    }
}

/// Whether the code text `code` names `std.os.linux`: `os.linux` (so `std.os.linux`, `@import("std").os.linux`
/// and an `os` alias alike) or a bare `linux.` -- the alias `const linux = std.os.linux;` leaves behind.
fn namesLinux(code: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "linux")) |at| : (from = at + 1) {
        const end = at + "linux".len;
        if (end < code.len and isIdent(code[end])) continue;
        if (at == 0) {
            if (end < code.len and code[end] == '.') return true;
            continue;
        }
        const before = code[at - 1];
        if (isIdent(before)) continue;
        if (before == '.') {
            if (at >= 3 and std.mem.eql(u8, code[at - 3 .. at], "os.") and (at == 3 or !isIdent(code[at - 4]))) return true;
        } else if (end < code.len and code[end] == '.') return true;
    }
    return false;
}

/// The one file that may call `std.process.spawn` / `std.process.run`: it wraps them as `platform.spawn`
/// and `platform.run`. Every other file goes through those, so no `.ignore` ever reaches std's non-CLOEXEC
/// cached `/dev/null` (docs/upstream/zig-0.17.1-devnull-leak.md). There is no other entry, and none is
/// to be added: a new caller uses `platform.spawn`, `platform.spawnGroupLeader` or `platform.run`.
pub const spawn_layer_file = "src/platform.zig";

/// One raw std spawn: the 1-based line it is on.
pub const SpawnReach = struct { line: usize, text: []const u8 };

/// Whether masked code line `code` names `process.spawn` or `process.run` (so `std.process.spawn`, and an
/// alias such as `const process = std.process;`), with identifier boundaries on both sides.
fn namesRawSpawn(code: []const u8) bool {
    inline for (.{ "process.spawn", "process.run" }) |needle| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, needle)) |at| : (from = at + 1) {
            const before_ok = at == 0 or !isIdent(code[at - 1]);
            const end = at + needle.len;
            const after_ok = end >= code.len or !isIdent(code[end]);
            if (before_ok and after_ok) return true;
        }
    }
    return false;
}

/// Every line of Zig `source` that names `process.spawn` or `process.run`, outside comments and string
/// literals. Caller frees the result.
pub fn findSpawnReach(gpa: std.mem.Allocator, source: []const u8) ![]SpawnReach {
    var out: std.ArrayList(SpawnReach) = .empty;
    errdefer out.deinit(gpa);
    const masked = try maskZigSource(gpa, source, "");
    defer masked.deinit(gpa);
    var lines = std.mem.splitScalar(u8, source, '\n');
    var code_lines = std.mem.splitScalar(u8, masked.code, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        const code = code_lines.next().?;
        n += 1;
        if (namesRawSpawn(code)) try out.append(gpa, .{ .line = n, .text = std.mem.trim(u8, line, " \t\r") });
    }
    return out.toOwnedSlice(gpa);
}

test "findSpawnReach: raw spawn/run calls and a process alias are found; prose, strings, platform.* and look-alikes are not" {
    const gpa = std.testing.allocator;
    const src =
        \\var c = try std.process.spawn(io, .{});
        \\const r = try std.process.run(gpa, io, .{});
        \\const process = std.process;
        \\_ = process.spawn(io, o);
        \\var d = try platform.spawn(io, .{});
        \\const e = try platform.run(gpa, io, .{});
        \\// std.process.spawn in a comment
        \\const s = "std.process.run in a string";
        \\const t = std.process.SpawnOptions;
        \\const u = std.process.spawnPath(io, x);
        \\const w = myprocess.spawn(x) + process.running;
        \\
    ;
    const got = try findSpawnReach(gpa, src);
    defer gpa.free(got);
    const want = [_]usize{ 1, 2, 4 };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqual(w, g.line);
}

/// Every line of Zig `source` that reaches `std.os.linux`, in order. Syscall wrappers there compile for
/// any x86_64 target, so `zig build windows-check` cannot see them; this is the check that does. Caller
/// frees the result.
pub fn findLinuxReach(gpa: std.mem.Allocator, source: []const u8) ![]LinuxReach {
    var out: std.ArrayList(LinuxReach) = .empty;
    errdefer out.deinit(gpa);
    const masked = try maskZigSource(gpa, source, "");
    defer masked.deinit(gpa);
    var lines = std.mem.splitScalar(u8, source, '\n');
    var code_lines = std.mem.splitScalar(u8, masked.code, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        const code = code_lines.next().?; // the mask keeps every newline, so the two split alike
        n += 1;
        if (namesLinux(code)) try out.append(gpa, .{ .line = n, .text = std.mem.trim(u8, line, " \t\r") });
    }
    return out.toOwnedSlice(gpa);
}

test "findLinuxReach: std.os.linux, an os alias and a bare linux alias are found; prose, strings and look-alikes are not" {
    const gpa = std.testing.allocator;
    const src =
        \\const a = std.os.linux; // the alias
        \\const b = @import("std").os.linux.getpid();
        \\const os = std.os;
        \\const c = os.linux.close(fd);
        \\_ = linux.kill(pid, .KILL);
        \\fn f() void { _ = (linux.getpid()); }
        \\// std.os.linux is named only in this comment
        \\const s = "std.os.linux in a string";
        \\const t = builtin.os.tag == .linux;
        \\switch (tag) { .linux => {}, else => {} }
        \\const u = Tag.linux;
        \\const v = my_linux.x + linux_x.y + oslinux.z + pos.linux;
        \\const w = "a\"b" ++ std.os.linux.getpid();
        \\
    ;
    const got = try findLinuxReach(gpa, src);
    defer gpa.free(got);
    const want = [_]usize{ 1, 2, 4, 5, 6, 13 };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqual(w, g.line);
}

test "findLinuxReach: a reach past byte 4096 of a long line is found, and a multi-line string mid-line is blank" {
    const gpa = std.testing.allocator;
    const pad = try gpa.alloc(u8, 5000);
    defer gpa.free(pad);
    @memset(pad, ' ');
    const src = try std.fmt.allocPrint(gpa, "const x = 1;{s}_ = std.os.linux.getpid();\nconst s = \\\\ std.os.linux in a multi-line string\nconst y = 2;\n", .{pad});
    defer gpa.free(src);
    const got = try findLinuxReach(gpa, src);
    defer gpa.free(got);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(@as(usize, 1), got[0].line);
}

test "linuxReachAllowed: the layer everywhere, a listed file only in its allowed scope, nothing else" {
    const src =
        \\const linux = std.os.linux;
        \\fn prod() void { _ = linux.getpid(); }
        \\
        \\test "t" {
        \\    _ = linux.getpid();
        \\}
        \\
    ;
    try std.testing.expectEqual(@as(?usize, 4), firstTestLine(src));
    try std.testing.expect(firstTestLine("const a = 1;\n") == null);
    try std.testing.expect(linuxReachAllowed("src/platform_linux.zig", src, 1));
    // proc.zig: its test section only; the alias and a production call above the first test are not.
    try std.testing.expect(!linuxReachAllowed("src/proc.zig", src, 1));
    try std.testing.expect(!linuxReachAllowed("src/proc.zig", src, 2));
    try std.testing.expect(linuxReachAllowed("src/proc.zig", src, 5));
    try std.testing.expect(!linuxReachAllowed("src/proc.zig", "const a = 1;\n", 1));
    try std.testing.expect(!linuxReachAllowed("src/workbench_main.zig", src, 5));
    try std.testing.expect(!linuxReachAllowed("src/platform.zig", src, 5));
    for (linux_reach_allowlist) |a| try std.testing.expect(a.reason.len > 20);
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

test "CRLF input (a Windows checkout with core.autocrlf) is read the same as LF: trailers, test lines and linux reach" {
    try std.testing.expect(isEscaped("subject\r\n\r\nDoc-Exempt: mechanical\r\n"));
    try std.testing.expect(!isEscaped("subject\r\n\r\nDoc-Exempt:\r\n"));
    const src = "const a = 1;\r\n\\\\ std.os.linux in a string\r\ntest \"x\" {}\r\n_ = std.os.linux.getpid();\r\n";
    try std.testing.expectEqual(@as(?usize, 3), firstTestLine(src));
    const reach = try findLinuxReach(std.testing.allocator, src);
    defer std.testing.allocator.free(reach);
    try std.testing.expectEqual(@as(usize, 1), reach.len);
    try std.testing.expectEqual(@as(usize, 4), reach[0].line);
    try std.testing.expectEqualStrings("_ = std.os.linux.getpid();", reach[0].text);
}
