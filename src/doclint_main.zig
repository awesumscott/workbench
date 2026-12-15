// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `doclint` -- the CLI / git-invoking shell around `doclint.zig`'s pure `evaluate()` (see that
//! file's module doc for the rule itself and the tracker/decision ids behind it).
//!
//! WHERE THIS RUNS (the design question `01M31GS8R` left open -- "a `zig build` step, a git hook,
//! or a check `merge-lane.sh --repo` invokes"): a `pre-merge-commit` git hook
//! (`githooks/pre-merge-commit`, enabled per-clone with `git config core.hooksPath githooks` --
//! see `docs/server.md` "Merge-time doc lint" for the full argument). That hook fires for any
//! ordinary `git merge` that creates a merge commit, which is exactly what Enix's
//! `scripts/merge-lane.sh --repo` runs against this repository today (`git merge --no-ff <branch>
//! -m "merge lane: <branch>"`, no `--no-verify`) -- so wiring the hook covers the one real merge
//! path this repository has with NO change to that shared, cross-lane Enix script, and no
//! dependency on a lane remembering to invoke anything.
//!
//! `doclint check [<base> <head>]` walks the non-merge commits in `<base>..<head>` (default base
//! `HEAD`: the tree the merge is landing INTO. Default head: a `GITHEAD_<sha>` environment
//! variable name when the caller sets exactly one, else the literal ref `MERGE_HEAD` -- see
//! `doclint.githeadSha`'s doc comment for why the default is NOT simply `MERGE_HEAD`: that pseudo-
//! ref is measured absent from `.git/MERGE_HEAD` at the exact instant git invokes
//! `pre-merge-commit`, even though `GITHEAD_<sha>` is already set in that hook's own environment)
//! oldest-first, evaluates each with `doclint.evaluate`, and prints one line per commit. Exit 0 iff
//! every commit is clean, has a same-commit `docs/` hunk, or carries a `Doc-Exempt:` line; exit 1
//! naming every violation (this is what makes `git merge` abort when this runs as
//! `pre-merge-commit`); exit 2 on a git failure (e.g. `check` run outside any merge, with neither a
//! `GITHEAD_*` variable nor a resolvable `MERGE_HEAD`).
//!
//! `--no-merges`: a merge commit WITHIN the incoming range (a lane that merged `main` into its own
//! branch before landing) is not itself diffed -- its own patch against its first parent is
//! usually just conflict resolution, not new work, and would otherwise force every such sync merge
//! to carry a doc hunk of its own for no reason. A stated, accepted simplification, not an oversight.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Child = std.process.Child;
const doclint = @import("doclint");
const platform = @import("platform");

const Allocator = std.mem.Allocator;

const usage =
    \\doclint linux-reach [<repo>]  -- refuse any `std.os.linux` (or a `linux.` alias of it) in <repo>/src
    \\                                  outside src/platform_linux.zig and the justified allowlist
    \\                                  (doclint.zig), printing file:line (default repo: the cwd)
    \\doclint spawn-reach [<repo>]  -- refuse any `std.process.spawn`/`run` in <repo>/src outside
    \\                                  src/platform.zig (no allowlist), printing file:line
    \\doclint check [<base> <head>]  -- refuse src/** commits with no same-commit docs/ hunk
    \\                                  and no `Doc-Exempt: <reason>` line (default base HEAD;
    \\                                  default head a GITHEAD_<sha> env var if the caller set
    \\                                  exactly one, a pre-merge-commit hook always does, else
    \\                                  the literal ref MERGE_HEAD)
    \\
;

pub const Violation = struct { sha: []const u8, subject: []const u8 };

pub const Outcome = struct {
    checked: usize = 0,
    escaped: usize = 0,
    documented: usize = 0,
    violations: std.ArrayList(Violation) = .empty,

    pub fn deinit(self: *Outcome, gpa: std.mem.Allocator) void {
        for (self.violations.items) |v| {
            gpa.free(v.sha);
            gpa.free(v.subject);
        }
        self.violations.deinit(gpa);
    }
};

/// Runs `git <args>` with `cwd`, returning stdout (caller-owned) on a clean exit. On a nonzero
/// exit or an abnormal termination, writes git's stderr to `err_out` and returns `error.GitFailed`
/// -- the one error this whole CLI reports specially (exit 2), since it means the range or the
/// repository itself is the problem, not a commit's content.
fn gitCapture(gpa: std.mem.Allocator, io: Io, cwd: Child.Cwd, args: []const []const u8, err_out: *Io.Writer) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, args);

    const r = try platform.run(gpa, io, .{ .argv = argv.items, .cwd = cwd });
    defer gpa.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        gpa.free(r.stdout);
        try err_out.print("doclint: `git {s}` failed: {s}\n", .{ args[0], r.stderr });
        return error.GitFailed;
    }
    return r.stdout;
}

/// Splits `text` on '\n' into trimmed, non-empty lines: the `rev-list` sha list. Commit MESSAGES are
/// evaluated whole, never line-split by this helper, so `doclint.isEscaped`'s own per-line walk is the
/// only place a message's line structure matters; paths come from `diff-tree -z` through `splitNul`.
fn splitLines(gpa: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) try list.append(gpa, trimmed);
    }
    return list.toOwnedSlice(gpa);
}

/// Splits NUL-terminated `git -z` output into its non-empty entries, byte for byte: a `-z` path is
/// never quoted or escaped, so a non-ASCII `src/` path stays what it is.
fn splitNul(gpa: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |entry| if (entry.len > 0) try list.append(gpa, entry);
    return list.toOwnedSlice(gpa);
}

/// The whole `linux-reach` verb: every `src/**.zig` under `repo` that names `std.os.linux` outside the
/// layer and the allowlist is reported to `out` as `<path>:<line>: <text>`; returns how many were. Built
/// into `zig build check` because `windows-check` cannot see this reach: syscall wrappers in
/// `std.os.linux` compile for any x86_64 target (docs/server.md "Platforms", "The check").
pub fn linuxReach(gpa: Allocator, io: Io, repo: Io.Dir, out: *Io.Writer) !usize {
    var src = try repo.openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(gpa);
    defer walker.deinit();
    var found: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const rel = try gpa.print("src/{s}", .{entry.path});
        defer gpa.free(rel);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        const source = try src.readFileAlloc(io, entry.path, gpa, .limited(16 << 20));
        defer gpa.free(source);
        const hits = try doclint.findLinuxReach(gpa, source);
        defer gpa.free(hits);
        for (hits) |h| {
            if (doclint.linuxReachAllowed(rel, source, h.line)) continue;
            try out.print("{s}:{d}: {s}\n", .{ rel, h.line, h.text });
            found += 1;
        }
    }
    return found;
}

/// The whole `spawn-reach` verb: every `src/**.zig` under `repo` other than `src/platform.zig` that names
/// `std.process.spawn` or `std.process.run` is reported to `out` as `<path>:<line>: <text>`; returns how
/// many were. There is no allowlist (`doclint.spawn_layer_file`).
pub fn spawnReach(gpa: Allocator, io: Io, repo: Io.Dir, out: *Io.Writer) !usize {
    var src = try repo.openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(gpa);
    defer walker.deinit();
    var found: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const rel = try gpa.print("src/{s}", .{entry.path});
        defer gpa.free(rel);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        if (std.mem.eql(u8, rel, doclint.spawn_layer_file)) continue;
        const source = try src.readFileAlloc(io, entry.path, gpa, .limited(16 << 20));
        defer gpa.free(source);
        const hits = try doclint.findSpawnReach(gpa, source);
        defer gpa.free(hits);
        for (hits) |h| {
            try out.print("{s}:{d}: {s}\n", .{ rel, h.line, h.text });
            found += 1;
        }
    }
    return found;
}

/// The whole `check` verb, parametrized on `cwd` so a test can point it at a throwaway repo
/// instead of the real process cwd `main` uses.
pub fn check(gpa: std.mem.Allocator, io: Io, cwd: Child.Cwd, out: *Io.Writer, err_out: *Io.Writer, base: []const u8, head: []const u8) !Outcome {
    var outcome: Outcome = .{};
    errdefer outcome.deinit(gpa);

    const range = try gpa.print("{s}..{s}", .{ base, head });
    defer gpa.free(range);

    const rev_list_out = try gitCapture(gpa, io, cwd, &.{ "rev-list", "--no-merges", "--reverse", range }, err_out);
    defer gpa.free(rev_list_out);
    const shas = try splitLines(gpa, rev_list_out);
    defer gpa.free(shas);

    for (shas) |sha| {
        const paths_raw = try gitCapture(gpa, io, cwd, &.{ "diff-tree", "-z", "--no-commit-id", "--name-only", "-r", sha }, err_out);
        defer gpa.free(paths_raw);
        const paths = try splitNul(gpa, paths_raw);
        defer gpa.free(paths);

        const message = try gitCapture(gpa, io, cwd, &.{ "log", "-1", "--format=%B", sha }, err_out);
        defer gpa.free(message);

        const subject_raw = try gitCapture(gpa, io, cwd, &.{ "log", "-1", "--format=%s", sha }, err_out);
        defer gpa.free(subject_raw);
        const subject = std.mem.trim(u8, subject_raw, " \t\r\n");

        const v = doclint.evaluate(paths, message);
        outcome.checked += 1;
        if (v.escaped) outcome.escaped += 1;
        if (v.touches_docs) outcome.documented += 1;

        const short = if (sha.len > 12) sha[0..12] else sha;
        if (v.violates()) {
            try out.print("doclint: VIOLATION {s} {s} -- touches src/** with no same-commit docs/ hunk and no Doc-Exempt: line\n", .{ short, subject });
            try outcome.violations.append(gpa, .{ .sha = try gpa.dupe(u8, sha), .subject = try gpa.dupe(u8, subject) });
        } else if (v.touches_src and v.escaped) {
            try out.print("doclint: escaped   {s} {s} -- Doc-Exempt: line present, src/** change allowed through\n", .{ short, subject });
        } else if (v.touches_src) {
            try out.print("doclint: pass      {s} {s} -- src/** change carries a same-commit docs/ hunk\n", .{ short, subject });
        } else {
            try out.print("doclint: pass      {s} {s} -- no src/** change\n", .{ short, subject });
        }
    }

    try out.print("doclint: {d} commit(s) checked, {d} violation(s), {d} escaped, {d} carrying a docs/ hunk\n", .{ outcome.checked, outcome.violations.items.len, outcome.escaped, outcome.documented });
    return outcome;
}

/// `GitFailed` already printed git's own stderr; any other error would otherwise be a silent exit 2.
fn reportCheckFailure(err_out: *Io.Writer, e: anyerror) !void {
    if (e != error.GitFailed) try err_out.print("doclint: check failed: {s}\n", .{@errorName(e)});
}

/// The head `check` uses when none is given: the `GITHEAD_<sha>` variable's sha (see the comment in
/// `main`), else the literal ref `MERGE_HEAD`.
fn defaultHead(environ_names: []const []const u8) []const u8 {
    return doclint.githeadSha(environ_names) orelse "MERGE_HEAD";
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    var argl: std.ArrayList([]const u8) = .empty;
    // `iterateAllocator`, not `iterate`: the Windows command line must be decoded into a buffer.
    var args_it = try init.minimal.args.iterateAllocator(arena);
    defer args_it.deinit();
    while (args_it.next()) |a| try argl.append(arena, a);
    const argv = argl.items;

    var out_buf: [4096]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    var err_buf: [4096]u8 = undefined;
    var err_w = Io.File.stderr().writerStreaming(io, &err_buf);
    const err_out = &err_w.interface;
    defer err_out.flush() catch {};

    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "linux-reach")) {
        var repo = Io.Dir.cwd().openDir(io, if (argv.len > 2) argv[2] else ".", .{}) catch |e| {
            try err_out.print("doclint: cannot open the repository: {s}\n", .{@errorName(e)});
            std.process.exit(2);
        };
        defer repo.close(io);
        const n = linuxReach(gpa, io, repo, out) catch |e| {
            try err_out.print("doclint: linux-reach failed: {s}\n", .{@errorName(e)});
            std.process.exit(2);
        };
        if (n != 0) {
            try out.print(
                \\doclint: REFUSING -- {d} `std.os.linux` reach(es) outside src/platform_linux.zig: a tool module goes through `platform`
                \\doclint: (docs/server.md "Platforms"); `zig build windows-check` cannot see these, so this does.
                \\
            , .{n});
            try out.flush();
            std.process.exit(1);
        }
        try out.flush();
        return;
    }

    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "spawn-reach")) {
        var repo = Io.Dir.cwd().openDir(io, if (argv.len > 2) argv[2] else ".", .{}) catch |e| {
            try err_out.print("doclint: cannot open the repository: {s}\n", .{@errorName(e)});
            std.process.exit(2);
        };
        defer repo.close(io);
        const n = spawnReach(gpa, io, repo, out) catch |e| {
            try err_out.print("doclint: spawn-reach failed: {s}\n", .{@errorName(e)});
            std.process.exit(2);
        };
        if (n != 0) {
            try out.print(
                \\doclint: REFUSING -- {d} raw `std.process.spawn`/`run` outside src/platform.zig: use `platform.spawn`,
                \\doclint: `platform.spawnGroupLeader` or `platform.run` (a raw `.ignore` opens std's non-CLOEXEC /dev/null,
                \\doclint: which every later child of this process then inherits; docs/upstream/zig-0.17.1-devnull-leak.md).
                \\
            , .{n});
            try out.flush();
            std.process.exit(1);
        }
        try out.flush();
        return;
    }

    if (argv.len < 2 or !std.mem.eql(u8, argv[1], "check")) {
        try err_out.writeAll(usage);
        try err_out.flush();
        std.process.exit(2);
    }

    const base = if (argv.len > 2) argv[2] else "HEAD";
    // The default head: a `GITHEAD_<sha>` environment variable name when the caller (a real
    // `pre-merge-commit` invocation) sets exactly one -- MEASURED to be present at hook time when
    // the `MERGE_HEAD` pseudo-ref this CLI's usage text also documents is NOT (see
    // `doclint.githeadSha`'s doc comment). Falls back to the literal ref `MERGE_HEAD` when no such
    // variable exists (a manual `git merge --no-commit` followed by a direct `doclint check`, where
    // `.git/MERGE_HEAD` genuinely is on disk by then), so a caller outside the automatic hook path
    // still gets the right default.
    const head = if (argv.len > 3) argv[3] else defaultHead(init.environ_map.keys());

    var outcome = check(gpa, io, .inherit, out, err_out, base, head) catch |e| {
        try reportCheckFailure(err_out, e);
        try out.flush();
        try err_out.flush();
        std.process.exit(2);
    };
    defer outcome.deinit(gpa);

    if (outcome.violations.items.len > 0) {
        try out.writeAll(
            \\doclint: REFUSING -- add a docs/CHANGELOG.md or design-doc hunk to the commit(s) named
            \\doclint: above, IN THE SAME COMMIT, or add a line 'Doc-Exempt: <reason>' to that
            \\doclint: commit's message for a genuinely doc-free change (a pure refactor, a
            \\doclint: test-only fix).
            \\
        );
        try out.flush();
        try err_out.flush();
        std.process.exit(1);
    }

    try out.flush();
    try err_out.flush();
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

const TestRepo = ts.GitTestRepo;

test "linux-reach: a raw std.os.linux outside the layer is reported with file:line; the layer, the allowlist and a clean tree are not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/platform_linux.zig", .data = "const l = std.os.linux;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/proc.zig", .data = "const x = 1;\ntest \"t\" {\n    _ = std.os.linux.getpid();\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = "const ok = platform.selfPid();\n// std.os.linux in a comment\n" });

    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try testing.expectEqual(@as(usize, 0), try linuxReach(testing.allocator, io, tmp.dir, &w));
    try testing.expectEqual(@as(usize, 0), w.buffered().len);

    // The paired sabotage: a raw reach in a tool module.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = "const ok = platform.selfPid();\nconst pid = std.os.linux.getpid();\n" });
    var w2: Io.Writer = .fixed(&buf);
    try testing.expectEqual(@as(usize, 1), try linuxReach(testing.allocator, io, tmp.dir, &w2));
    try testing.expectEqualStrings("src/tool.zig:2: const pid = std.os.linux.getpid();\n", w2.buffered());

    // proc.zig is exempt in its test section only: the same reach above its first test is reported.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = "const ok = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/proc.zig", .data = "const linux = std.os.linux;\ntest \"t\" {\n    _ = linux.getpid();\n}\n" });
    var w3: Io.Writer = .fixed(&buf);
    try testing.expectEqual(@as(usize, 1), try linuxReach(testing.allocator, io, tmp.dir, &w3));
    try testing.expectEqualStrings("src/proc.zig:1: const linux = std.os.linux;\n", w3.buffered());
}

test "spawn-reach: a raw std.process spawn/run outside the layer is reported with file:line; the layer and a clean tree are not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/platform.zig", .data = "const c = std.process.spawn(io, o);\nconst r = std.process.run(g, io, o);\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = "const c = platform.spawn(io, o);\n// std.process.spawn in prose\n" });

    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try testing.expectEqual(@as(usize, 0), try spawnReach(testing.allocator, io, tmp.dir, &w));

    // The paired sabotage: a raw run in a tool module, and in a test file (no allowlist).
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = "const ok = 1;\nconst r = try std.process.run(gpa, io, .{});\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool_test.zig", .data = "test \"t\" { _ = std.process.spawn(io, .{}); }\n" });
    var w2: Io.Writer = .fixed(&buf);
    try testing.expectEqual(@as(usize, 2), try spawnReach(testing.allocator, io, tmp.dir, &w2));
}

test "check: a src-only commit with no docs/ hunk is a VIOLATION (the RED case)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(io);
    defer repo.deinit();

    try repo.commitFiles(io, &.{.{ .path = "src/foo.zig", .data = "pub fn foo() void {}\n" }}, "add foo");

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);

    var outcome = try check(gpa, io, .{ .dir = repo.tmp.dir }, &out_w, &err_w, "HEAD~1", "HEAD");
    defer outcome.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), outcome.checked);
    try testing.expectEqual(@as(usize, 1), outcome.violations.items.len);
    try testing.expectEqual(@as(usize, 0), outcome.escaped);
    try testing.expect(std.mem.find(u8, out_w.buffered(), "VIOLATION") != null);
}

test "check: the SAME src change with a same-commit docs/CHANGELOG.md hunk PASSES (the paired GREEN)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(io);
    defer repo.deinit();

    try repo.commitFiles(io, &.{
        .{ .path = "src/foo.zig", .data = "pub fn foo() void {}\n" },
        .{ .path = "docs/CHANGELOG.md", .data = "# Changelog\n\n- added foo\n" },
    }, "add foo, document it");

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);

    var outcome = try check(gpa, io, .{ .dir = repo.tmp.dir }, &out_w, &err_w, "HEAD~1", "HEAD");
    defer outcome.deinit(gpa);

    try testing.expectEqual(@as(usize, 0), outcome.violations.items.len);
    try testing.expectEqual(@as(usize, 1), outcome.documented);
    try testing.expect(std.mem.find(u8, out_w.buffered(), "VIOLATION") == null);
}

test "check: a Doc-Exempt escape line PASSES a doc-free src-only commit AND is visible in the output" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(io);
    defer repo.deinit();

    try repo.commitFiles(
        io,
        &.{.{ .path = "src/foo.zig", .data = "pub fn foo() void {}\n" }},
        "pure rename, no behavior change\n\nDoc-Exempt: mechanical rename, nothing to document",
    );

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);

    var outcome = try check(gpa, io, .{ .dir = repo.tmp.dir }, &out_w, &err_w, "HEAD~1", "HEAD");
    defer outcome.deinit(gpa);

    try testing.expectEqual(@as(usize, 0), outcome.violations.items.len);
    try testing.expectEqual(@as(usize, 1), outcome.escaped);
    // "visible in the output" (the task's own requirement on the escape hatch): the report line
    // itself names both the fact that it escaped and the marker that did it.
    const printed = out_w.buffered();
    try testing.expect(std.mem.find(u8, printed, "escaped") != null);
    try testing.expect(std.mem.find(u8, printed, "Doc-Exempt") != null);
}

test "check: a multi-commit range only PASSES if EVERY src-touching commit is paired or escaped" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(io);
    defer repo.deinit();

    try repo.commitFiles(io, &.{.{ .path = "src/a.zig", .data = "a\n" }}, "add a, no doc"); // violation
    try repo.commitFiles(io, &.{
        .{ .path = "src/b.zig", .data = "b\n" },
        .{ .path = "docs/server.md", .data = "extra\n" },
    }, "add b, documented"); // clean

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);

    var outcome = try check(gpa, io, .{ .dir = repo.tmp.dir }, &out_w, &err_w, "HEAD~2", "HEAD");
    defer outcome.deinit(gpa);

    try testing.expectEqual(@as(usize, 2), outcome.checked);
    try testing.expectEqual(@as(usize, 1), outcome.violations.items.len);
    try testing.expectEqualStrings("add a, no doc", outcome.violations.items[0].subject);
}

test "check: a non-ASCII src path is a VIOLATION (git's default core.quotePath would quote it past the src/ check)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(io);
    defer repo.deinit();
    // Pinned, not inherited from the host's git config: the quoting is what this test is about.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "core.quotePath", "true" });

    try repo.commitFiles(io, &.{.{ .path = "src/caf\xc3\xa9.zig", .data = "pub fn f() void {}\n" }}, "add a non-ASCII source file");

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);

    var outcome = try check(gpa, io, .{ .dir = repo.tmp.dir }, &out_w, &err_w, "HEAD~1", "HEAD");
    defer outcome.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), outcome.violations.items.len);
    try testing.expect(std.mem.find(u8, out_w.buffered(), "VIOLATION") != null);
}

test "check, end to end over a merge: the head defaults to the GITHEAD_<sha> variable and the incoming src commit with no docs hunk is a VIOLATION" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(io);
    defer repo.deinit();

    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "lane" });
    try repo.commitFiles(io, &.{.{ .path = "src/lane.zig", .data = "pub fn f() void {}\n" }}, "lane work, no docs");
    const rev = try platform.run(gpa, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .dir = repo.tmp.dir } });
    defer gpa.free(rev.stdout);
    defer gpa.free(rev.stderr);
    const sha = std.mem.trim(u8, rev.stdout, " \n");
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "main" });

    const var_name = try gpa.print("GITHEAD_{s}", .{sha});
    defer gpa.free(var_name);
    const head = defaultHead(&.{ "PATH", var_name });
    try testing.expectEqualStrings(sha, head);
    try testing.expectEqualStrings("MERGE_HEAD", defaultHead(&.{"PATH"}));

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.Writer = .fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w: Io.Writer = .fixed(&err_buf);
    var outcome = try check(gpa, io, .{ .dir = repo.tmp.dir }, &out_w, &err_w, "HEAD", head);
    defer outcome.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), outcome.checked);
    try testing.expectEqual(@as(usize, 1), outcome.violations.items.len);
}

test "reportCheckFailure: a failure that is not GitFailed prints its error name; GitFailed prints nothing more" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try reportCheckFailure(&w, error.OutOfMemory);
    try testing.expectEqualStrings("doclint: check failed: OutOfMemory\n", w.buffered());
    var w2: Io.Writer = .fixed(&buf);
    try reportCheckFailure(&w2, error.GitFailed);
    try testing.expectEqual(@as(usize, 0), w2.buffered().len);
}
