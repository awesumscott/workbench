// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Two things docs/server.md's `roots` module row covers:
//!
//!   * The two-way git-worktree membership check a `tree`-taking server validates its required
//!     parameter against: `"main"` (a repository's main checkout) or the absolute path of one of its
//!     linked git worktrees -- required, with no default (the rule itself is trk's,
//!     `../trk/src/mcp.zig`'s `Server.init`/`resolveTree`, cited rather than restated, and Enix's
//!     `tools/enixdev/tree.zig` is the faithful std-only reimplementation this module was lifted from
//!     -- see that file's own doc comment for why it was a reimplementation rather than an import
//!     before this package existed). Worktree membership is checked from git's own on-disk
//!     registration, BOTH directions, with no `git` binary spawned: `<tree>/.git` is a file naming
//!     `<common-dir>/worktrees/<name>`, whose own `gitdir` file names `<tree>/.git` back. Anything
//!     else is refused.
//!   * **Explicit-root validation and confinement** (docs/server.md "Paths: every path is absolute
//!     or relative to an explicit root"): the containment primitives every `root`-confined write
//!     (`edt_*`, `git_*`'s index-changing verbs, and the scratch fs family) resolves its target
//!     through, moved here (01M2JCA4H) from the scratch-fs lane's own `scratch_paths.zig` so `edt_*`,
//!     `git_*` and `fs_*` share one implementation rather than each growing a copy. `scratch` now
//!     imports this module (as `roots`) for exactly these functions, keeping no local copy.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const edt = @import("edt");

/// The characters that separate path segments on this platform: `/` everywhere, and `\` too on
/// Windows. Every segment split of a path in this layer uses these, never a bare `/`, so a `..`
/// written `..\` on Windows is the same refused segment as `../`.
pub const path_seps: []const u8 = if (builtin.os.tag == .windows) "/\\" else "/";

/// Is `child` equal to `parent` or lying inside it, compared SEGMENT-aligned: `/a/scratch-evil` is
/// never inside `/a/scratch` despite the shared byte prefix. A `parent` that ends in a separator
/// (`/`, `C:\`) contains everything that starts with it, since its own boundary is already the last
/// byte. An empty `parent` contains nothing, not even an empty `child`. Pure string comparison: both sides must already be in the same normalized form.
pub fn isWithinOrEqual(parent: []const u8, child: []const u8) bool {
    if (parent.len == 0) return false;
    if (!std.mem.startsWith(u8, child, parent)) return false;
    if (child.len == parent.len) return true;
    if (std.mem.findScalar(u8, path_seps, parent[parent.len - 1]) != null) return true;
    return std.mem.findScalar(u8, path_seps, child[parent.len]) != null;
}

/// What a directory's `.git` entry is, once any symlink is followed.
pub const DotGitKind = enum {
    /// A directory: a main checkout (an Android repo checkout's `.git` is a symlink to one).
    dir,
    /// A regular file: the `gitdir:` file of a linked worktree or a submodule.
    file,
};

/// The kind of `<dir_abs>/.git`, FOLLOWING a symlink, or null when there is none (or it is a dangling
/// link); `error.UnsupportedDotGit` for anything but a directory or a regular file. The one place the
/// "is this a work tree top, and which kind" stat lives: scope's deny policy, the `Resolver`,
/// `git_*`'s root validation and `config.findWorkTreeTop` all ask it.
pub fn dotGitKind(io: Io, dir_abs: []const u8) !?DotGitKind {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const dotgit = Io.Dir.path.join(fba.allocator(), &.{ dir_abs, ".git" }) catch return error.NameTooLong;
    const st = Io.Dir.cwd().statFile(io, dotgit, .{ .follow_symlinks = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return null,
        else => return e,
    };
    return switch (st.kind) {
        .directory => .dir,
        .file => .file,
        // A device, socket or a Windows cloud placeholder is neither: an error, so a caller deciding
        // whether a write lands in a main checkout denies rather than guessing.
        else => error.UnsupportedDotGit,
    };
}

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

        // A ceiling with a trailing slash would never byte-compare equal to `dir` (which
        // `Io.Dir.path.dirname` never returns with one), silently making the upward search
        // UNBOUNDED past the caller's intended stop (Opus review finding 12, 2026-09-15; the same
        // fix as tools/enixdev/tree.zig's `Resolver.initCeiling`, cited rather than restated) --
        // normalize once, up front. `assert`, not a refusal: `ceiling` is a TEST-ONLY fixturing
        // knob (this fn's own doc-comment: "so a test can fixture 'outside git' at all"), never
        // live argv, so a `ceiling` that isn't an ancestor of `start` is a bug in this binary's OWN
        // test suite to catch loudly, not runtime input to validate.
        // A bare root (`/`, `C:\`) keeps its separator: trimmed it would be empty (or a drive with no
        // root), which contains nothing.
        const norm_ceiling: ?[]const u8 = if (ceiling) |c| blk: {
            const t = std.mem.trimEnd(u8, c, path_seps);
            const bare_root = t.len == 0 or (builtin.os.tag == .windows and t.len == 2 and t[1] == ':');
            break :blk if (bare_root) c else t;
        } else null;
        if (norm_ceiling) |c| {
            std.debug.assert(isWithinOrEqual(c, start));
        }

        var dir: []const u8 = start;
        while (true) {
            const dotgit = try Io.Dir.path.join(gpa, &.{ dir, ".git" });
            defer gpa.free(dotgit);
            if (try dotGitKind(io, dir)) |kind| {
                if (kind == .dir) {
                    self.common_dir = try realPath(gpa, io, dotgit);
                    self.main_root = try gpa.dupe(u8, dir);
                    return self;
                }
                const gitdir = try readGitdirFile(gpa, io, dotgit, dir);
                defer gpa.free(gitdir);
                const commondir_file = try Io.Dir.path.join(gpa, &.{ gitdir, "commondir" });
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
                const common = try Io.Dir.path.resolveAlloc(gpa, &.{ gitdir, rel });
                defer gpa.free(common);
                self.common_dir = try realPath(gpa, io, common);
                if (std.mem.eql(u8, Io.Dir.path.basename(self.common_dir.?), ".git"))
                    self.main_root = try gpa.dupe(u8, Io.Dir.path.dirname(self.common_dir.?).?);
                return self;
            }
            if (norm_ceiling) |c| if (std.mem.eql(u8, dir, c)) break;
            dir = Io.Dir.path.dirname(dir) orelse break;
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
    /// reason appended to `msg`. The returned slice is always `arena`-owned (a copy of
    /// `main_root` for "main", never a borrow of `self`), so it lives exactly as long as `arena`.
    pub fn resolve(self: *const Resolver, arena: Allocator, io: Io, tree: []const u8, msg: *std.ArrayList(u8)) error{ Refused, OutOfMemory }![]const u8 {
        if (std.mem.eql(u8, tree, "main")) {
            const m = self.main_root orelse
                return refuse(arena, msg, "this repository is bare -- there is no \"main\" tree", .{});
            return arena.dupe(u8, m);
        }
        const common = self.common_dir orelse
            return refuse(arena, msg, "tree '{s}' refused: not in a git repository, so \"main\" is the only tree", .{tree});

        const base = self.main_root orelse common;
        const joined = try Io.Dir.path.resolveAlloc(arena, &.{ base, tree });
        const p = realPath(arena, io, joined) catch
            return refuse(arena, msg, "tree '{s}' refused: no such directory", .{tree});
        if (self.main_root) |m| if (std.mem.eql(u8, p, m)) return p;

        const not_worktree = "tree '{s}' refused: not \"main\" and not a linked worktree of this repository ({s})";
        const dotgit = try Io.Dir.path.join(arena, &.{ p, ".git" });
        const kind = (dotGitKind(io, p) catch |e|
            return refuse(arena, msg, not_worktree, .{ tree, try arena.print("its .git could not be read: {s}", .{@errorName(e)}) })) orelse
            return refuse(arena, msg, not_worktree, .{ tree, "it has no .git" });
        if (kind != .file)
            return refuse(arena, msg, not_worktree, .{ tree, "its .git is a directory -- a separate repository" });
        const gitdir = readGitdirFile(arena, io, dotgit, p) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its .git file names no gitdir" });
        const gitdir_real = realPath(arena, io, gitdir) catch
            return refuse(arena, msg, not_worktree, .{ tree, "its gitdir does not exist" });
        const worktrees = try Io.Dir.path.join(arena, &.{ common, "worktrees" });
        if (!std.mem.eql(u8, Io.Dir.path.dirname(gitdir_real) orelse "", worktrees))
            return refuse(arena, msg, not_worktree, .{ tree, "its gitdir belongs to a different repository" });

        // The registration must point back at this very tree.
        const back_file = try Io.Dir.path.join(arena, &.{ gitdir_real, "gitdir" });
        const back = readTrimmed(arena, io, back_file) catch
            return refuse(arena, msg, not_worktree, .{ tree, "the repository has no registration for it" });
        const back_abs = try Io.Dir.path.resolveAlloc(arena, &.{ gitdir_real, back });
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
    return Io.Dir.path.resolveAlloc(gpa, &.{ base, rel });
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

// ── explicit-root confinement (docs/server.md "Paths") ────────────────────────────────────────────
// Moved verbatim from the scratch-fs lane's `scratch_paths.zig` (01M2JCA4H): two rules from that doc
// drive every function below.
//
//   * "Resolve with realpath BEFORE the containment check" -- so a `..` segment, an intermediate
//     symlink, and a root-prefix trick (`/a/scratch-evil` vs `/a/scratch`) cannot escape an
//     allowlisted root.
//   * "Confinement is checked on real paths: the deepest existing ancestor of a target is
//     resolved." This resolves a target's PARENT chain through realpath but never dereferences the
//     target's own final path component, even when that component exists and is itself a symlink --
//     every root-confined write operates on the directory ENTRY named by that final component
//     (unlink, rename, mkdir, or the file `edt`/`git` writes), never on whatever it points to, which
//     is what lets `fs_rm` remove a symlink inside a root that points outside it (the link's dirent
//     lives inside root; removing it never follows the link) while still refusing a target reached
//     THROUGH a symlinked ancestor that leads outside every root. The one exception is a write that
//     opens its target by path and so follows a final-component link (`edt`'s `file`): that caller
//     uses `resolveForWriteThrough`, which follows the final link too.

/// Resolve `abs_path` (`error.RelativePath` if it is not absolute) to the canonical form every containment check
/// compares against: lexically normalize `.`/`..` first (so a `..` chain under a not-yet-existing
/// ancestor -- which the filesystem cannot resolve for us -- collapses exactly like one under an
/// existing ancestor does), then realpath the deepest EXISTING ancestor of the normalized path's
/// PARENT directory (following any symlinks along the way), and join the literal basename back on
/// unresolved. Caller owns the returned slice (`gpa.free`).
pub fn resolveForContainment(io: Io, gpa: Allocator, abs_path: []const u8) ![]const u8 {
    if (!Io.Dir.path.isAbsolute(abs_path)) return error.RelativePath;
    // Refused OUTRIGHT, never lexically collapsed (review finding 1, 01M2JCA4H): a literal `..`
    // segment in the CALLER'S raw string is exactly what makes a later lexical-only normalization
    // disagree with the kernel's own PHYSICAL resolution of that same raw string whenever an
    // earlier segment is a symlink. `/s/link/..` collapses lexically to `/s` (unaware `link` is a
    // symlink), but the kernel resolves it by first following `link` to wherever it points, then
    // applying `..` relative to THAT real location -- a different directory entirely. Banning `..`
    // outright (as `edt_*` already does, per docs/server.md's "Paths" table) removes the segment
    // that makes the two interpretations able to diverge at all, rather than trying to make the
    // lexical collapse "correct" (it cannot be, without itself walking the filesystem).
    var segs = std.mem.splitAny(u8, abs_path, path_seps);
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.DotDotSegment;
    }
    const normalized = try Io.Dir.path.resolveAlloc(gpa, &.{abs_path});
    defer gpa.free(normalized);
    const parent = Io.Dir.path.dirname(normalized) orelse "/";
    const base = Io.Dir.path.basename(normalized);
    const real_parent = try resolveExistingAncestorReal(io, gpa, parent);
    defer gpa.free(real_parent);
    if (base.len == 0) return gpa.dupe(u8, real_parent); // abs_path normalized to "/" itself
    return Io.Dir.path.join(gpa, &.{ real_parent, base });
}

/// `resolveForContainment` for a target the caller will open and write THROUGH rather than act on
/// as a dirent: `edt`'s `file`, which `Dir.readFileAlloc`/`Dir.writeFile` open by path, following a
/// symlink at the final component to wherever it points. Containment must therefore be judged on
/// that final destination, not on where the link's own dirent lives (review-2 finding A5: root R's
/// `docs/x.md -> /elsewhere/CLAUDE.md` passed `resolveForContainment` as `R/docs/x.md`, and
/// `edt_replace` then rewrote `/elsewhere/CLAUDE.md`). Same `..` refusal and parent-chain
/// resolution as `resolveForContainment`; then, only when the final component exists and IS a
/// symlink, it is followed (through any chain of links) to its real path. A final component that
/// does not exist, or is not a symlink, resolves exactly as `resolveForContainment` does. A symlink
/// whose target does not exist is `error.DanglingSymlink`: a write through it would CREATE the
/// target wherever it points, and there is no real path to check that against. Caller owns the
/// returned slice (`gpa.free`).
pub fn resolveForWriteThrough(io: Io, gpa: Allocator, abs_path: []const u8) ![]const u8 {
    const entry = try resolveForContainment(io, gpa, abs_path);
    const st = Io.Dir.cwd().statFile(io, entry, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return entry,
        else => {
            gpa.free(entry);
            return err;
        },
    };
    if (st.kind != .sym_link) return entry;
    defer gpa.free(entry);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = Io.Dir.realPathFileAbsolute(io, entry, &buf) catch |err| switch (err) {
        error.FileNotFound => return error.DanglingSymlink,
        else => return err,
    };
    return gpa.dupe(u8, buf[0..n]);
}

/// Resolve `abs_path` fully, INCLUDING its final component, following every symlink along the
/// way -- for resolving a configured root (a place things live in, not a dirent whose identity as a
/// link matters) rather than a write TARGET. Falls back to a lexically normalized literal when
/// `abs_path` (or some suffix of it) does not exist yet, so a root that will be created later (e.g.
/// a project's `zig-out` before the first build) still resolves to something usable. Caller owns the
/// returned slice.
pub fn resolveRoot(io: Io, gpa: Allocator, abs_path: []const u8) ![]const u8 {
    if (!Io.Dir.path.isAbsolute(abs_path)) return error.RelativePath;
    const normalized = try Io.Dir.path.resolveAlloc(gpa, &.{abs_path});
    defer gpa.free(normalized);
    return resolveExistingAncestorReal(io, gpa, normalized);
}

/// Resolve the deepest existing ancestor of `dir_abs` (`dir_abs` itself included, if it exists) to
/// its canonical real path, following symlinks; any missing trailing segments are joined back on
/// literally afterward, since there is nothing on disk for them to resolve through.
fn resolveExistingAncestorReal(io: Io, gpa: Allocator, dir_abs: []const u8) ![]const u8 {
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);
    var cur: []const u8 = dir_abs;
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    while (true) {
        if (Io.Dir.realPathFileAbsolute(io, cur, &buf)) |n| {
            var result = try gpa.dupe(u8, buf[0..n]);
            var i = missing.items.len;
            while (i > 0) {
                i -= 1;
                const joined = try Io.Dir.path.join(gpa, &.{ result, missing.items[i] });
                gpa.free(result);
                result = joined;
            }
            return result;
        } else |err| switch (err) {
            // `BadPathName`: a name Windows cannot hold at all (a glob root's `*`) is as absent as one
            // that is merely missing.
            error.FileNotFound, error.NotDir, error.BadPathName => {
                const next_parent = Io.Dir.path.dirname(cur) orelse return err;
                const base = Io.Dir.path.basename(cur);
                try missing.append(gpa, base);
                cur = next_parent;
            },
            else => return err,
        }
    }
}

/// A configured root `containingRoot` matched, and whether `resolved_abs` IS that root (no further
/// segments) or lies properly inside it (further segments beyond the root's own boundary).
/// `fs_rm`'s "refuses a scratch root itself" rule keys on this bit; every other verb only cares
/// whether a match happened at all.
pub const Containment = struct {
    /// The matching entry from `roots` (borrowed) -- a literal absolute path, or a glob-segment
    /// pattern (`docs/server.md`, "Config": `/tmp/claude-*/*/*/scratchpad`).
    root: []const u8,
    is_root_itself: bool,
};

/// Does `resolved_abs` (as returned by `resolveForContainment`/`resolveRoot`) lie at or inside one
/// of `roots` (each already resolved/normalized the same way)? Two matching shapes per root entry:
///
///   * a LITERAL root (no `*`): segment-aligned byte comparison -- `/a/scratch-evil` is never
///     "inside" `/a/scratch` even though it shares that literal byte prefix (the root-prefix trick
///     `docs/server.md` names explicitly).
///   * a GLOB-SEGMENT root (contains `*`, e.g. the harness scratchpad's
///     `/tmp/claude-*/*/*/scratchpad`, `docs/server.md`'s "Config"): each `/`-separated pattern
///     segment is matched independently against the resolved path's corresponding segment by
///     `edt.edit.globSegMatch` (`*` matches WITHIN one segment, never across a `/` -- reused from
///     `edt`'s own `--glob` rule, docs/design.md, rather than a second matcher). The match is
///     applied to the resolved path's LEADING segments: a shorter path than the pattern never
///     matches, so this cannot reopen the prefix-sibling hole (`.../scratchpad-evil`'s final
///     segment fails the exact-match `globSegMatch("scratchpad", "scratchpad-evil")`).
///
/// Returns the matching root's `Containment` (see its doc comment for `is_root_itself`), or null.
pub fn containingRoot(gpa: Allocator, resolved_abs: []const u8, roots: []const []const u8) !?Containment {
    for (roots) |root| {
        if (std.mem.findScalar(u8, root, '*') == null) {
            if (isWithinOrEqual(root, resolved_abs))
                return .{ .root = root, .is_root_itself = resolved_abs.len == root.len };
            continue;
        }
        if (try globRootMatch(gpa, resolved_abs, root)) |is_root_itself| {
            return .{ .root = root, .is_root_itself = is_root_itself };
        }
    }
    return null;
}

fn splitAbsSegs(gpa: Allocator, abs: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitAny(u8, abs, path_seps);
    while (it.next()) |seg| {
        if (seg.len == 0) continue; // the leading "" before an absolute path's first '/'
        try out.append(gpa, seg);
    }
    return out.toOwnedSlice(gpa);
}

/// Does glob-segment `pattern` match `resolved_abs`'s LEADING segments? Null if it does not match
/// at all (including when `pattern` has more segments than `resolved_abs`); otherwise true iff
/// `resolved_abs` has EXACTLY the pattern's segment count (the pattern names the root itself),
/// false iff it has further segments (something properly inside the root).
fn globRootMatch(gpa: Allocator, resolved_abs: []const u8, pattern: []const u8) !?bool {
    const path_segs = try splitAbsSegs(gpa, resolved_abs);
    defer gpa.free(path_segs);
    const pat_segs = try splitAbsSegs(gpa, pattern);
    defer gpa.free(pat_segs);
    if (pat_segs.len > path_segs.len) return null;
    for (pat_segs, 0..) |ps, i| {
        if (!edt.edit.globSegMatch(ps, path_segs[i])) return null;
    }
    return path_segs.len == pat_segs.len;
}

// ── module-boundary tests ──────────────────────────────────────────────────────────────────────
// Mirrors trk's own fixture technique (../trk/src/mcp_test.zig "tree: ...") and enixdev's tree.zig:
// real `git init`/`git worktree add` in a tmpDir, never a hand-crafted .git file, so the test
// exercises the exact on-disk shapes git itself writes.

const testing = std.testing;
const ts = @import("test_support");

fn runGit(dir: Io.Dir, argv: []const []const u8) !void {
    try ts.skipIfUnc(testing.io, dir); // Git for Windows cannot run inside a \\wsl.localhost checkout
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
    return std.mem.find(u8, hay, needle) != null;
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
    const wt_abs = try Io.Dir.path.join(gpa, &.{ root, "wt", "lane-1" });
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
    const forged_gitdir = try gpa.print("gitdir: {s}/.git/worktrees/lane-1\n", .{root});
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
    const wt_abs = try Io.Dir.path.join(gpa, &.{ root, "wt", "lane-1" });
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
    const inner = try Io.Dir.path.join(gpa, &.{ root, "inner" });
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

test "tree: initCeiling normalizes a trailing slash on the ceiling instead of silently becoming unbounded" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try runGit(tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.createDirPath(io, "inner");

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const inner = try Io.Dir.path.join(gpa, &.{ root, "inner" });
    defer gpa.free(inner);
    const ceiling_with_slash = try gpa.print("{s}/", .{inner});
    defer gpa.free(ceiling_with_slash);

    var r = try Resolver.initCeiling(gpa, io, inner, ceiling_with_slash);
    defer r.deinit();
    // Without normalizing the trailing slash, `inner` never byte-compares equal to the raw
    // ceiling argument, so the search would not stop there -- it would keep walking up, find the
    // real git repository at `root`, and wrongly return ITS common_dir/main_root instead of
    // treating `inner` as outside any repository up to its own ceiling.
    try testing.expect(r.common_dir == null);
    try testing.expectEqualStrings(inner, r.main_root.?);
}

// ── explicit-root confinement tests (moved verbatim from scratch_paths.zig, 01M2JCA4H) ───────────

test "resolveForContainment: a `..` segment is refused outright, never lexically collapsed (review finding 1)" {
    // Lexically collapsing `..` (the pre-fix behaviour) makes this function's answer disagree with
    // the kernel's own PHYSICAL resolution of the same raw string whenever an earlier segment is a
    // symlink: `/s/link/..` collapses to `/s`, but the kernel resolves it by following `link`
    // first. Refusing any `..` segment removes the divergence instead of trying to make the lexical
    // collapse "correct" (see scratch.zig's "a symlink-then-`..` escape" test for the full exploit
    // this closes).
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    const escape = try Io.Dir.path.join(gpa, &.{ root_real, "nonexistent", "..", "..", "outside-target" });
    defer gpa.free(escape);
    try testing.expectError(error.DotDotSegment, resolveForContainment(io, gpa, escape));

    // Even a `..` that would stay INSIDE the same directory after a lexical collapse is refused --
    // the ban is on the segment appearing at all, not on where it would lexically land.
    const benign = try Io.Dir.path.join(gpa, &.{ root_real, "sub", "..", "newdir" });
    defer gpa.free(benign);
    try testing.expectError(error.DotDotSegment, resolveForContainment(io, gpa, benign));

    // A path with no `..` segment at all still resolves normally.
    const clean = try Io.Dir.path.join(gpa, &.{ root_real, "newdir" });
    defer gpa.free(clean);
    const resolved = try resolveForContainment(io, gpa, clean);
    defer gpa.free(resolved);
    try testing.expectEqualStrings(clean, resolved);
}

test "resolveForContainment: a symlinked ancestor resolves through to its real target" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.createDir(io, "root", .default_dir);
    const outside_dir = try Io.Dir.path.join(gpa, &.{ root_real, "outside" });
    defer gpa.free(outside_dir);
    const link_path = try Io.Dir.path.join(gpa, &.{ root_real, "root", "escape-link" });
    defer gpa.free(link_path);
    try ts.symLinkAbsolute(io, outside_dir, link_path, .{ .is_directory = true });

    const target = try Io.Dir.path.join(gpa, &.{ root_real, "root", "escape-link", "newdir" });
    defer gpa.free(target);
    const resolved = try resolveForContainment(io, gpa, target);
    defer gpa.free(resolved);

    const expected = try Io.Dir.path.join(gpa, &.{ root_real, "outside", "newdir" });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, resolved);
}

test "resolveForContainment: never dereferences the target's OWN final symlink component" {
    // fs_rm removes the link, never what it points to -- so containment of the LINK itself must be
    // judged by where its dirent lives (inside root), not by where it points (outside root).
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    try tmp.dir.createDir(io, "root", .default_dir);
    const link_path = try Io.Dir.path.join(gpa, &.{ root_real, "root", "outward-link" });
    defer gpa.free(link_path);
    try ts.symLinkAbsolute(io, "/etc", link_path, .{ .is_directory = true });

    const resolved = try resolveForContainment(io, gpa, link_path);
    defer gpa.free(resolved);
    try testing.expectEqualStrings(link_path, resolved);
}

test "resolveForWriteThrough: follows a final-component symlink to its real target (review-2 A5), leaves a plain file, a missing file and an in-root link where they really are" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = buf[0..n];

    try tmp.dir.createDirPath(io, "root/docs");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/victim.md", .data = "v" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/docs/plain.md", .data = "p" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/real.md", .data = "r" });

    const victim = try Io.Dir.path.join(gpa, &.{ base, "outside", "victim.md" });
    defer gpa.free(victim);
    const out_link = try Io.Dir.path.join(gpa, &.{ base, "root", "docs", "x.md" });
    defer gpa.free(out_link);
    try ts.symLinkAbsolute(io, victim, out_link, .{});
    // A chain: docs/chain.md -> docs/x.md -> outside/victim.md.
    const chain = try Io.Dir.path.join(gpa, &.{ base, "root", "docs", "chain.md" });
    defer gpa.free(chain);
    try ts.symLink(io, "x.md", chain, .{});
    // An in-root relative link: docs/in.md -> ../real.md.
    const in_link = try Io.Dir.path.join(gpa, &.{ base, "root", "docs", "in.md" });
    defer gpa.free(in_link);
    try ts.symLink(io, "../real.md", in_link, .{});
    const dangling = try Io.Dir.path.join(gpa, &.{ base, "root", "docs", "dangling.md" });
    defer gpa.free(dangling);
    try ts.symLink(io, "../../outside/not-yet.md", dangling, .{});

    // The escaping link and the chain both resolve to the victim OUTSIDE root.
    for ([_][]const u8{ out_link, chain }) |p| {
        const r = try resolveForWriteThrough(io, gpa, p);
        defer gpa.free(r);
        try testing.expectEqualStrings(victim, r);
    }
    // Contrast: the dirent-level primitive keeps the link where its dirent lives (fs_rm's rule).
    {
        const r = try resolveForContainment(io, gpa, out_link);
        defer gpa.free(r);
        try testing.expectEqualStrings(out_link, r);
    }
    // An in-root link resolves to its in-root target.
    {
        const r = try resolveForWriteThrough(io, gpa, in_link);
        defer gpa.free(r);
        const want = try Io.Dir.path.join(gpa, &.{ base, "root", "real.md" });
        defer gpa.free(want);
        try testing.expectEqualStrings(want, r);
    }
    // A plain file and a missing file resolve exactly as resolveForContainment does.
    const plain = try Io.Dir.path.join(gpa, &.{ base, "root", "docs", "plain.md" });
    defer gpa.free(plain);
    const missing = try Io.Dir.path.join(gpa, &.{ base, "root", "docs", "missing.md" });
    defer gpa.free(missing);
    for ([_][]const u8{ plain, missing }) |p| {
        const r = try resolveForWriteThrough(io, gpa, p);
        defer gpa.free(r);
        try testing.expectEqualStrings(p, r);
    }
    // A dangling link has no real path to check.
    try testing.expectError(error.DanglingSymlink, resolveForWriteThrough(io, gpa, dangling));
    // `..` is refused exactly as resolveForContainment refuses it.
    const dotdot = try Io.Dir.path.join(gpa, &.{ base, "root", "docs", "..", "real.md" });
    defer gpa.free(dotdot);
    try testing.expectError(error.DotDotSegment, resolveForWriteThrough(io, gpa, dotdot));
}

test "containingRoot: the root-prefix-sibling trick is refused" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/a/scratch"};
    try testing.expect(try containingRoot(gpa, "/a/scratch-evil/file", &roots) == null);
    try testing.expect(try containingRoot(gpa, "/a/scratch/file", &roots) != null);
}

test "containingRoot: a path equal to the root itself is contained, and marked is_root_itself" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/a/scratch"};
    const c = (try containingRoot(gpa, "/a/scratch", &roots)).?;
    try testing.expectEqualStrings("/a/scratch", c.root);
    try testing.expect(c.is_root_itself);

    const inside = (try containingRoot(gpa, "/a/scratch/file", &roots)).?;
    try testing.expect(!inside.is_root_itself);
}

test "containingRoot: unrelated path is refused" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{ "/a/scratch", "/b/cache" };
    try testing.expect(try containingRoot(gpa, "/c/other", &roots) == null);
}

test "containingRoot: a glob-segment root (the harness scratchpad shape) matches its leading segments" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/tmp/claude-*/*/*/scratchpad"};

    // Inside: enough segments beyond the pattern's own boundary.
    const inside = (try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad/file.txt", &roots)).?;
    try testing.expect(!inside.is_root_itself);

    // The scratchpad directory itself: exactly the pattern's segment count.
    const itself = (try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad", &roots)).?;
    try testing.expect(itself.is_root_itself);
}

test "containingRoot: a glob segment's `*` never spans a `/` -- a short path is outside" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/tmp/claude-*/*/*/scratchpad"};
    // Only 3 segments after "tmp" instead of the pattern's 4: no `*` may absorb the missing "/".
    try testing.expect(try containingRoot(gpa, "/tmp/claude-1000/abc/scratchpad", &roots) == null);
}

test "containingRoot: a glob root's final segment is exact -- a sibling suffix is outside" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/tmp/claude-*/*/*/scratchpad"};
    try testing.expect(try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad-evil", &roots) == null);
    try testing.expect(try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad-evil/file", &roots) == null);
}

test "containingRoot: a root of `/` (or a drive root) contains everything beneath it, and only itself is the root itself" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/"};
    const below = (try containingRoot(gpa, "/a/b", &roots)).?;
    try testing.expect(!below.is_root_itself);
    try testing.expect((try containingRoot(gpa, "/a", &roots)) != null);
    try testing.expect((try containingRoot(gpa, "/", &roots)).?.is_root_itself);
    if (ts.is_windows) {
        const drive = [_][]const u8{"C:\\"};
        try testing.expect(!(try containingRoot(gpa, "C:\\x\\y", &drive)).?.is_root_itself);
        try testing.expect((try containingRoot(gpa, "C:\\", &drive)).?.is_root_itself);
        try testing.expect(try containingRoot(gpa, "D:\\x", &drive) == null);
    }
}

test "isWithinOrEqual: segment-aligned, equal counts, a trailing-separator parent contains its children" {
    try testing.expect(isWithinOrEqual("/a/b", "/a/b"));
    try testing.expect(isWithinOrEqual("/a/b", "/a/b/c"));
    try testing.expect(!isWithinOrEqual("/a/b", "/a/bc"));
    try testing.expect(!isWithinOrEqual("/a/b", "/a"));
    try testing.expect(isWithinOrEqual("/", "/a"));
    try testing.expect(isWithinOrEqual("/a/", "/a/b"));
    if (ts.is_windows) {
        try testing.expect(isWithinOrEqual("C:\\a", "C:\\a\\b"));
        try testing.expect(isWithinOrEqual("C:\\", "C:\\a"));
        try testing.expect(!isWithinOrEqual("C:\\a", "C:\\ab"));
    }
}

test "resolveRoot, resolveForContainment, resolveForWriteThrough: a relative path is error.RelativePath, never an assert" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testing.expectError(error.RelativePath, resolveRoot(io, gpa, "rel/dir"));
    try testing.expectError(error.RelativePath, resolveRoot(io, gpa, ""));
    try testing.expectError(error.RelativePath, resolveForContainment(io, gpa, "rel/dir"));
    try testing.expectError(error.RelativePath, resolveForWriteThrough(io, gpa, "rel/dir"));
}

test "dotGitKind: a directory, a gitdir file, a symlink to a directory and nothing are told apart" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git");
    try tmp.dir.createDirPath(io, "wt");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: /x\n" });
    try tmp.dir.createDirPath(io, "android");
    try tmp.dir.createDirPath(io, "store/gitdir");
    try tmp.dir.createDirPath(io, "none");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const link = try Io.Dir.path.join(gpa, &.{ root, "android", ".git" });
    defer gpa.free(link);
    try ts.dirLink(io, "../store/gitdir", link);

    for ([_]struct { sub: []const u8, want: ?DotGitKind }{
        .{ .sub = "main", .want = .dir },
        .{ .sub = "wt", .want = .file },
        .{ .sub = "android", .want = .dir },
        .{ .sub = "none", .want = null },
    }) |c| {
        const dir = try Io.Dir.path.join(gpa, &.{ root, c.sub });
        defer gpa.free(dir);
        try testing.expectEqual(c.want, try dotGitKind(io, dir));
    }
}

test "Resolver: a main checkout whose .git is a symlink to a directory is its own main, not a gitdir file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "android");
    try tmp.dir.createDirPath(io, "store/gitdir");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const link = try Io.Dir.path.join(gpa, &.{ root, "android", ".git" });
    defer gpa.free(link);
    try ts.dirLink(io, "../store/gitdir", link);
    const android = try Io.Dir.path.join(gpa, &.{ root, "android" });
    defer gpa.free(android);

    var r = try Resolver.initCeiling(gpa, io, android, root);
    defer r.deinit();
    try testing.expectEqualStrings(android, r.main_root.?);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var msg: std.ArrayList(u8) = .empty;
    try testing.expectEqualStrings(android, try r.resolve(arena_state.allocator(), io, "main", &msg));
}

test "Resolver.resolve: the \"main\" result is arena-owned, still valid after the resolver is gone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/.git");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const proj = try Io.Dir.path.join(gpa, &.{ root, "proj" });
    defer gpa.free(proj);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var msg: std.ArrayList(u8) = .empty;
    var r = try Resolver.initCeiling(gpa, io, proj, root);
    const got = try r.resolve(arena_state.allocator(), io, "main", &msg);
    r.deinit();
    try testing.expectEqualStrings(proj, got);
}

test "isWithinOrEqual: an empty parent contains nothing, not even an empty child" {
    try testing.expect(!isWithinOrEqual("", "/a"));
    try testing.expect(!isWithinOrEqual("", ""));
}

test "dotGitKind: a .git that is neither a directory nor a regular file (a FIFO) is error.UnsupportedDotGit; Resolver.resolve refuses naming it and initCeiling propagates it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git");
    try tmp.dir.createDirPath(io, "main/wt/lane");
    try tmp.dir.createDirPath(io, "odd");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const main = try Io.Dir.path.join(gpa, &.{ root, "main" });
    defer gpa.free(main);
    const lane = try Io.Dir.path.join(gpa, &.{ main, "wt", "lane" });
    defer gpa.free(lane);
    const odd = try Io.Dir.path.join(gpa, &.{ root, "odd" });
    defer gpa.free(odd);
    const lane_git = try Io.Dir.path.join(gpa, &.{ lane, ".git" });
    defer gpa.free(lane_git);
    const odd_git = try Io.Dir.path.join(gpa, &.{ odd, ".git" });
    defer gpa.free(odd_git);
    try ts.mkfifo(lane_git);
    try ts.mkfifo(odd_git);

    try testing.expectError(error.UnsupportedDotGit, dotGitKind(io, lane));
    try testing.expectError(error.UnsupportedDotGit, Resolver.initCeiling(gpa, io, odd, root));

    var r = try Resolver.initCeiling(gpa, io, main, root);
    defer r.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var msg: std.ArrayList(u8) = .empty;
    try testing.expectError(error.Refused, r.resolve(arena_state.allocator(), io, lane, &msg));
    try testing.expect(contains(msg.items, "UnsupportedDotGit"));
}

test "Resolver.initCeiling: a ceiling of `/` (a bare root) is kept as is, not trimmed to an empty string that fails the ancestor assert" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/.git");
    try tmp.dir.createDirPath(io, "proj/sub");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const proj = try Io.Dir.path.join(gpa, &.{ root, "proj" });
    defer gpa.free(proj);
    const sub = try Io.Dir.path.join(gpa, &.{ proj, "sub" });
    defer gpa.free(sub);
    const bare_root = try gpa.dupe(u8, Io.Dir.path.diskDesignator(root));
    defer gpa.free(bare_root);
    const ceiling = if (ts.is_windows) try std.fmt.allocPrint(gpa, "{s}\\", .{bare_root}) else try gpa.dupe(u8, "/");
    defer gpa.free(ceiling);

    var r = try Resolver.initCeiling(gpa, io, sub, ceiling);
    defer r.deinit();
    try testing.expectEqualStrings(proj, r.main_root.?);
}
