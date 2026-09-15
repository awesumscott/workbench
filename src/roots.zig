// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The two-way git-worktree membership check a `tree`-taking server validates its required
//! parameter against: `"main"` (a repository's main checkout) or the absolute path of one of its
//! linked git worktrees -- required, with no default (docs/server.md "Long runs" table cites this
//! module as `roots`; the rule itself is trk's, `../trk/src/mcp.zig`'s `Server.init`/`resolveTree`,
//! cited rather than restated, and Enix's `tools/enixdev/tree.zig` is the faithful std-only
//! reimplementation this module was lifted from -- see that file's own doc comment for why it was a
//! reimplementation rather than an import before this package existed).
//!
//! Worktree membership is checked from git's own on-disk registration, BOTH directions, with no
//! `git` binary spawned: `<tree>/.git` is a file naming `<common-dir>/worktrees/<name>`, whose own
//! `gitdir` file names `<tree>/.git` back. Anything else is refused.
//!
//! This module covers exactly the tree/worktree membership check. The broader "explicit root,
//! confined writes" rule server.md also assigns to `roots` (any absolute directory, `edt`/git/fs
//! confinement) is workbench's own server-side policy, not a primitive a second server composes --
//! out of scope here (docs/server.md "Paths").

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const tree_param_desc =
    "Which checkout to act on: \"main\" (this repository's main checkout) or the absolute path " ++
    "of one of its linked git worktrees. Required -- there is no default tree.";

/// Locates a repository's main checkout + common git dir once (at CLI/server start, from the
/// process's own cwd), then resolves each call's `tree` argument against that fixed vantage
/// point -- a stdio server's cwd stays the main checkout even while subagents work in worktrees, so
/// "where am I" and "is this tree valid" are two different questions asked at two different times.
pub const Resolver = struct {
    gpa: Allocator,
    /// The main checkout's root, or the start dir when `start` is not inside a git repository at
    /// all (then "main" is the only tree that will ever resolve). Null only for a bare repository
    /// (no main checkout exists) -- trk's own documented edge case, preserved here.
    main_root: ?[]const u8,
    /// The repository's common git dir (real path), or null outside git.
    common_dir: ?[]const u8,

    /// Locate the repository enclosing `start` (an absolute path).
    pub fn init(gpa: Allocator, io: Io, start: []const u8) !Resolver {
        return initCeiling(gpa, io, start, null);
    }

    /// `init`, but the upward search examines `ceiling` (an ancestor of `start`, or `start`
    /// itself) last and never its parents -- git's `GIT_CEILING_DIRECTORIES` bound. A test's
    /// tmpDir sits inside the enclosing checkout's `.zig-cache`, so without a bound "outside git"
    /// cannot be fixtured at all.
    pub fn initCeiling(gpa: Allocator, io: Io, start: []const u8, ceiling: ?[]const u8) !Resolver {
        var self: Resolver = .{ .gpa = gpa, .main_root = null, .common_dir = null };
        errdefer self.deinit();

        var dir: []const u8 = start;
        while (true) {
            const dotgit = try std.fs.path.join(gpa, &.{ dir, ".git" });
            defer gpa.free(dotgit);
            if (Io.Dir.cwd().statFile(io, dotgit, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .directory) {
                    self.common_dir = try realPath(gpa, io, dotgit);
                    self.main_root = try gpa.dupe(u8, dir);
                    return self;
                }
                const gitdir = try readGitdirFile(gpa, io, dotgit, dir);
                defer gpa.free(gitdir);
                const commondir_file = try std.fs.path.join(gpa, &.{ gitdir, "commondir" });
                defer gpa.free(commondir_file);
                const rel = readTrimmed(gpa, io, commondir_file) catch |e| switch (e) {
                    // No `commondir`: not a linked worktree (a submodule's `.git` file) -- this
                    // dir is its own main checkout.
                    error.FileNotFound => {
                        self.common_dir = try gpa.dupe(u8, gitdir);
                        self.main_root = try gpa.dupe(u8, dir);
                        return self;
                    },
                    else => return e,
                };
                defer gpa.free(rel);
                const common = try std.fs.path.resolve(gpa, &.{ gitdir, rel });
                defer gpa.free(common);
                self.common_dir = try realPath(gpa, io, common);
                if (std.mem.eql(u8, std.fs.path.basename(self.common_dir.?), ".git"))
                    self.main_root = try gpa.dupe(u8, std.fs.path.dirname(self.common_dir.?).?);
                return self;
            } else |_| {}
            if (ceiling) |c| if (std.mem.eql(u8, dir, c)) break;
            dir = std.fs.path.dirname(dir) orelse break;
        }
        // Not in a git repository: the start dir is "main", and no other tree exists.
        self.main_root = try gpa.dupe(u8, start);
        return self;
    }

    pub fn deinit(self: *Resolver) void {
        if (self.main_root) |p| self.gpa.free(p);
        if (self.common_dir) |p| self.gpa.free(p);
        self.* = undefined;
    }

    /// The absolute root of `tree` ("main" or a linked worktree path), or `error.Refused` with the
    /// reason appended to `msg`. `arena` backs every intermediate allocation; only the returned
    /// slice (owned by `self.main_root`/`self.gpa`-caller-owned strings, never freed by this call)
    /// needs to outlive it.
    pub fn resolve(self: *const Resolver, arena: Allocator, io: Io, tree: []const u8, msg: *std.ArrayList(u8)) error{ Refused, OutOfMemory }![]const u8 {
        if (std.mem.eql(u8, tree, "main")) {
            return self.main_root orelse refuse(arena, msg, "this repository is bare -- there is no \"main\" tree", .{});
        }
        const common = self.common_dir orelse
            return refuse(arena, msg, "tree '{s}' refused: not in a git repository, so \"main\" is the only tree", .{tree});

        const base = self.main_root orelse common;
        const joined = try std.fs.path.resolve(arena, &.{ base, tree });
        const p = realPath(arena, io, joined) catch
            return refuse(arena, msg, "tree '{s}' refused: no such directory", .{tree});
        if (self.main_root) |m| if (std.mem.eql(u8, p, m)) return m;

        const not_worktree = "tree '{s}' refused: not \"main\" and not a linked worktree of this repository ({s})";
        const dotgit = try std.fs.path.join(arena, &.{ p, ".git" });
        const st = Io.Dir.cwd().statFile(io, dotgit, .{ .follow_symlinks = false }) catch
            return refuse(arena, msg, not_worktree, .{ tree, "it has no .git" });
        if (st.kind != .file)
            return refuse(arena, msg, not_worktree, .{ tree, "its .git is a directory -- a separate repository" });
        const gitdir = readGitdirFile(arena, io, dotgit, p) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its .git file names no gitdir" });
        const gitdir_real = realPath(arena, io, gitdir) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its gitdir does not exist" });
        const worktrees = try std.fs.path.join(arena, &.{ common, "worktrees" });
        if (!std.mem.eql(u8, std.fs.path.dirname(gitdir_real) orelse "", worktrees))
            return refuse(arena, msg, not_worktree, .{ tree, "its gitdir belongs to a different repository" });

        // The registration must point back at this very tree.
        const back_file = try std.fs.path.join(arena, &.{ gitdir_real, "gitdir" });
        const back = readTrimmed(arena, io, back_file) catch
            return refuse(arena, msg, not_worktree, .{ tree, "the repository has no registration for it" });
        const back_abs = try std.fs.path.resolve(arena, &.{ gitdir_real, back });
        const back_real = realPath(arena, io, back_abs) catch
            return refuse(arena, msg, not_worktree, .{ tree, "the repository's registration points at a missing path" });
        const dotgit_real = realPath(arena, io, dotgit) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its .git could not be resolved" });
        if (!std.mem.eql(u8, back_real, dotgit_real))
            return refuse(arena, msg, not_worktree, .{ tree, "the repository registers that worktree at a different path" });
        return p;
    }
};

fn refuse(arena: Allocator, msg: *std.ArrayList(u8), comptime fmt: []const u8, a: anytype) error{ Refused, OutOfMemory } {
    msg.print(arena, "roots: " ++ fmt ++ "\n", a) catch return error.OutOfMemory;
    return error.Refused;
}

fn readGitdirFile(gpa: Allocator, io: Io, path: []const u8, base: []const u8) ![]u8 {
    const content = try readTrimmed(gpa, io, path);
    defer gpa.free(content);
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, content, prefix)) return error.NotAGitdirFile;
    const rel = std.mem.trim(u8, content[prefix.len..], " \t");
    return std.fs.path.resolve(gpa, &.{ base, rel });
}

fn readTrimmed(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024));
    defer gpa.free(bytes);
    return gpa.dupe(u8, std.mem.trim(u8, bytes, " \t\r\n"));
}

fn realPath(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const z = try Io.Dir.realPathFileAbsoluteAlloc(io, path, gpa);
    defer gpa.free(z);
    return gpa.dupe(u8, z);
}

// ── module-boundary tests ──────────────────────────────────────────────────────────────────────
// Mirrors trk's own fixture technique (../trk/src/mcp_test.zig "tree: ...") and enixdev's tree.zig:
// real `git init`/`git worktree add` in a tmpDir, never a hand-crafted .git file, so the test
// exercises the exact on-disk shapes git itself writes.

const testing = std.testing;

fn runGit(dir: Io.Dir, argv: []const []const u8) !void {
    const r = try std.process.run(testing.allocator, testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return error.GitCommandFailed;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "tree: \"main\" resolves to the main checkout from either vantage point, worktrees resolve to themselves, and everything else is refused" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try runGit(tmp.dir, &.{ "git", "init", "-q" });
    try runGit(tmp.dir, &.{ "git", "config", "user.email", "roots-test@example.com" });
    try runGit(tmp.dir, &.{ "git", "config", "user.name", "roots test" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "x" });
    try runGit(tmp.dir, &.{ "git", "add", "README" });
    try runGit(tmp.dir, &.{ "git", "commit", "-q", "-m", "base" });
    try runGit(tmp.dir, &.{ "git", "worktree", "add", "-q", "wt/lane-1" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const wt_abs = try std.fs.path.join(gpa, &.{ root, "wt", "lane-1" });
    defer gpa.free(wt_abs);

    var r = try Resolver.init(gpa, io, root);
    defer r.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msg: std.ArrayList(u8) = .empty;

    // "main" resolves to the root, from a resolver started AT the root.
    {
        const p = try r.resolve(arena, io, "main", &msg);
        try testing.expectEqualStrings(root, p);
    }
    // The worktree resolves, by absolute path and by a main-relative one.
    for ([_][]const u8{ wt_abs, "wt/lane-1" }) |t| {
        const p = try r.resolve(arena, io, t, &msg);
        try testing.expectEqualStrings(wt_abs, p);
    }

    // A separate repository, a plain directory, a missing path, and a forged `.git` file
    // claiming this repo's own registration are all refused -- and named why.
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try runGit(other.dir, &.{ "git", "init", "-q" });
    const other_abs = try other.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(other_abs);

    try tmp.dir.createDirPath(io, "wt/not-a-worktree");
    try tmp.dir.createDirPath(io, "wt/forged");
    const forged_gitdir = try std.fmt.allocPrint(gpa, "gitdir: {s}/.git/worktrees/lane-1\n", .{root});
    defer gpa.free(forged_gitdir);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/forged/.git", .data = forged_gitdir });

    const refusals = [_]struct { tree: []const u8, says: []const u8 }{
        .{ .tree = other_abs, .says = "separate repository" },
        .{ .tree = "wt/not-a-worktree", .says = "it has no .git" },
        .{ .tree = "wt/nope", .says = "no such directory" },
        .{ .tree = "wt/forged", .says = "registers that worktree at a different path" },
    };
    for (refusals) |ref| {
        msg.clearRetainingCapacity();
        const res = r.resolve(arena, io, ref.tree, &msg);
        try testing.expectError(error.Refused, res);
        if (!contains(msg.items, ref.says)) {
            std.debug.print("tree {s}: got {s}\n", .{ ref.tree, msg.items });
            return error.WrongMessage;
        }
    }
}

test "tree: a resolver started INSIDE a linked worktree still resolves \"main\" to the main checkout" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try runGit(tmp.dir, &.{ "git", "init", "-q" });
    try runGit(tmp.dir, &.{ "git", "config", "user.email", "roots-test@example.com" });
    try runGit(tmp.dir, &.{ "git", "config", "user.name", "roots test" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "x" });
    try runGit(tmp.dir, &.{ "git", "add", "README" });
    try runGit(tmp.dir, &.{ "git", "commit", "-q", "-m", "base" });
    try runGit(tmp.dir, &.{ "git", "worktree", "add", "-q", "wt/lane-1" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const wt_abs = try std.fs.path.join(gpa, &.{ root, "wt", "lane-1" });
    defer gpa.free(wt_abs);

    var r = try Resolver.init(gpa, io, wt_abs);
    defer r.deinit();
    try testing.expectEqualStrings(root, r.main_root.?);
}

test "tree: a start dir with no repository up to the ceiling makes \"main\" the only resolvable tree -- and a repository AT the ceiling is still found" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "inner");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const inner = try std.fs.path.join(gpa, &.{ root, "inner" });
    defer gpa.free(inner);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msg: std.ArrayList(u8) = .empty;

    {
        var r = try Resolver.initCeiling(gpa, io, inner, root);
        defer r.deinit();
        try testing.expectEqual(@as(?[]const u8, null), r.common_dir);
        try testing.expectEqualStrings(inner, r.main_root.?);

        const p = try r.resolve(arena, io, "main", &msg);
        try testing.expectEqualStrings(inner, p);

        msg.clearRetainingCapacity();
        const res = r.resolve(arena, io, "anything-else", &msg);
        try testing.expectError(error.Refused, res);
        try testing.expect(contains(msg.items, "\"main\" is the only tree"));
    }

    // The ceiling itself is examined: the same search finds a repository initialised there.
    try runGit(tmp.dir, &.{ "git", "init", "-q" });
    {
        var r = try Resolver.initCeiling(gpa, io, inner, root);
        defer r.deinit();
        try testing.expect(r.common_dir != null);
        try testing.expectEqualStrings(root, r.main_root.?);
    }
}
