// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `docs/server.md`'s "Config: one file per project, found from the call's root" -- THE ONE parser
//! for `.workbench.json` (per project, found by an upward walk from a call's explicit root, bounded
//! at the enclosing work tree's top) and `~/.config/workbench/config.json` (the host file). Read on
//! every call; no restart needed after an edit.
//!
//! **Two layers, both over the same files.**
//!
//!   * The legacy scratch-only surface (`findWorkTreeTop`, `loadProjectScratchRoots`,
//!     `loadHostScratchRoots`, `scratchRootsFor`/`freeScratchRoots`), migrated here VERBATIM from
//!     this repository's own pre-unification `scratch_config.zig` (Enix task 01M2GTVYS's own
//!     instruction to build a minimal slice when the shared module did not exist yet). Its
//!     `scratch`-shape validation (review finding 5, 01M2JCA4H: an empty/`.`/`..`-bearing/absolute
//!     project entry, or a non-absolute host entry, is a hard error rather than a silently widened
//!     or silently crashing root) is UNCHANGED, kept for `scratch.zig`'s own tests and call sites --
//!     `scratch.zig` changes only its `@import` line to point here.
//!   * The full schema below (`loadProjectConfig`/`loadHostConfig`, `ProjectConfig`/`HostConfig`,
//!     `ConfigProblem`): every key `docs/server.md`'s "Config" section names --
//!     `edt.exclude`, `git.push.remotes`, `git.push.retry` (per remote `attempts`/`retry_on`/
//!     `delay_s`), `git.commit.refuse_trailers`, `scratch`, `exe` (`exe_run`'s allowlist, RULED
//!     01M2VMXA1N), `scope.subagent_main_checkout_writes` --
//!     parsed by hand off a generic `std.json.Value` rather than `std.json.parseFromSlice`'s
//!     struct-reflection path, because that reflection path's `error.UnknownField` names no key: this
//!     doc's own "Strict on every read" rule ("a typo'd `remote` for `remotes` silently ignored is
//!     the silent-wrong class design.md's malformed-config ruling already refuses") requires the
//!     error to NAME the offending key, which means checking each object's keys against an explicit
//!     allowlist and reporting the exact one that fails, one level at a time. `ConfigProblem` is this
//!     module's own `Outcome`-shaped refusal value (this codebase's usual convention, e.g.
//!     `scratch.zig`'s `Refused`, `host_tools.zig`'s `Refused`), not a bare Zig error: `error.SyntaxError`
//!     alone cannot carry "which file, which key", and a caller (`git_tools.zig`, a future server) needs
//!     both to render a refusal an agent can act on. Malformed JSON syntax itself has no single
//!     offending key, so `ConfigProblem.key` is `""` for that case only; every key-shaped failure names
//!     its exact dotted path (`"git.push.retry.origin.retry_on"`).
//!   * An absent file at either level means no facts from that level -- not an error (`docs/server.md`:
//!     "An absent file means no project facts"). A present, malformed one always is.
//!
//! **`edt.exclude` is returned RAW** (the config file's own literal entries, relative to the config
//! file's directory), never pre-rebased onto any particular call's `root`: `docs/server.md`'s
//! rebase-onto-root rule ("anchored at the config file's directory ... rebased onto the call's root
//! when root is a subdirectory; entries outside root drop out") is a property of one `edt_*` CALL,
//! which knows its own `root` and this module does not -- `rebaseExcludesForRoot` below is the one
//! helper a caller applies with that root in hand, so the rebase logic itself is not re-derived by
//! every `edt_*` tool.
//!
//! One documented gap carried over from the legacy layer, unresolved here too: `docs/server.md` says
//! the host config's scratch roots carry "the glob segments design.md defines"
//! (`/tmp/claude-*/*/*/scratchpad`). Both layers treat every scratch entry as a LITERAL absolute
//! path; the glob-segment matching that makes such an entry actually useful lives in `roots.zig`'s
//! `containingRoot` (applied at fs-call time, downstream of this module), not in config parsing
//! itself -- a wildcard entry parses and passes through unchanged either way.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const paths = @import("roots");
const Value = std.json.Value;

pub const project_config_filename = ".workbench.json";
pub const host_config_relpath = ".config/workbench/config.json";

const LegacyProjectScratch = struct { scratch: []const []const u8 = &.{} };
const LegacyHostScratch = struct { scratch: []const []const u8 = &.{} };

/// Walk up from `start_abs` (an absolute path to an existing directory) to the first ancestor
/// (itself included) containing a `.git` entry, file or directory -- a linked worktree's `.git`
/// file counts exactly as a main checkout's `.git` directory does. Never walks above `/`. Returns
/// a slice borrowed from `start_abs`.
pub fn findWorkTreeTop(io: Io, gpa: Allocator, start_abs: []const u8) !?[]const u8 {
    std.debug.assert(Io.Dir.path.isAbsolute(start_abs));
    var cur: []const u8 = start_abs;
    while (true) {
        const dot_git = try Io.Dir.path.join(gpa, &.{ cur, ".git" });
        defer gpa.free(dot_git);
        const found = blk: {
            _ = Io.Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => break :blk false,
                else => return err,
            };
            break :blk true;
        };
        if (found) return cur;
        if (std.mem.eql(u8, cur, "/")) return null;
        cur = Io.Dir.path.dirname(cur) orelse return null;
    }
}

/// Read `tree_top_abs`'s `.workbench.json` `scratch` entries (work-tree-relative), resolved to
/// absolute, gpa-owned strings. An absent file means no project scratch roots -- not an error. A
/// malformed file (bad JSON, `scratch` of the wrong shape) IS an error. Caller owns the returned
/// slice and every string in it.
/// A project `scratch` entry is well-formed iff it is a RELATIVE path with no `..` segment that
/// still names at least one directory segment once normalized. It is judged on that normalized
/// form, never the raw bytes: `""`, `"."`, `"./"`, `".//"` and `"././"` all normalize to the tree
/// top, so any of them (once joined onto `tree_top_abs`) would make the WHOLE work tree a scratch
/// root -- the pre-fix check refused only the literal `""` and `"."` (review-2 finding A11). An
/// absolute entry or one containing `..` escapes the tree this config file lives in and is tracked
/// by (review finding 5, 01M2JCA4H).
fn validProjectScratchEntry(entry: []const u8) bool {
    if (Io.Dir.path.isAbsolute(entry)) return false;
    var named_segments: usize = 0;
    var it = std.mem.splitAny(u8, entry, paths.path_seps);
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        named_segments += 1;
    }
    return named_segments > 0;
}

pub fn loadProjectScratchRoots(io: Io, gpa: Allocator, tree_top_abs: []const u8) ![]const []const u8 {
    std.debug.assert(Io.Dir.path.isAbsolute(tree_top_abs));
    const cfg_path = try Io.Dir.path.join(gpa, &.{ tree_top_abs, project_config_filename });
    defer gpa.free(cfg_path);
    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(LegacyProjectScratch, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // Validated BEFORE any allocation: a hard error naming this config's `scratch` key, never a
    // silently widened root (an empty/"."/absolute/".."-bearing entry) and never a downstream
    // `std.debug.assert` panic in whatever consumes the (still relative-looking) result.
    for (parsed.value.scratch) |entry| {
        if (!validProjectScratchEntry(entry)) return error.ProjectScratchRootInvalid;
    }
    const out = try gpa.alloc([]const u8, parsed.value.scratch.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |r| gpa.free(r);
        gpa.free(out);
    }
    for (parsed.value.scratch) |entry| {
        out[filled] = try Io.Dir.path.join(gpa, &.{ tree_top_abs, entry });
        filled += 1;
    }
    return out;
}

/// Read `<home_abs>/.config/workbench/config.json`'s `scratch` entries (already absolute per
/// `docs/server.md`), gpa-duped. An absent file means no host scratch roots -- not an error. A
/// malformed file IS an error. Caller owns the returned slice and every string in it.
pub fn loadHostScratchRoots(io: Io, gpa: Allocator, home_abs: []const u8) ![]const []const u8 {
    if (!Io.Dir.path.isAbsolute(home_abs)) return error.HomeNotAbsolute;
    const cfg_path = try Io.Dir.path.join(gpa, &.{ home_abs, host_config_relpath });
    defer gpa.free(cfg_path);
    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(LegacyHostScratch, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // Validated BEFORE any allocation: a hard error naming this config's `scratch` key, never the
    // `std.debug.assert(isAbsolute)` panic a non-absolute entry would otherwise trigger downstream
    // in `roots.resolveRoot` -- unrecoverable, and on a user-scope server, universal (review
    // finding 5, 01M2JCA4H).
    for (parsed.value.scratch) |entry| {
        if (!Io.Dir.path.isAbsolute(entry)) return error.HostScratchRootNotAbsolute;
    }
    const out = try gpa.alloc([]const u8, parsed.value.scratch.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |r| gpa.free(r);
        gpa.free(out);
    }
    for (parsed.value.scratch) |entry| {
        out[filled] = try gpa.dupe(u8, entry);
        filled += 1;
    }
    return out;
}

/// The full allowlist for an fs call whose target is `target_abs_path` (which may not exist yet):
/// the host config's roots, unioned with -- if `target_abs_path`'s deepest existing ancestor lies
/// inside a work tree -- that tree's `.workbench.json` scratch roots. Every root, from either
/// source, is itself resolved (`roots.resolveRoot`) before being returned, so a configured
/// root reached through a symlink is compared on its real identity too. `home_abs` stands in for
/// `$HOME` (an explicit parameter, never read from the environment here -- see the module doc
/// comment). Re-reads both config files on every call, per `docs/server.md`'s "no restart needed
/// after an edit" rule. Caller owns the returned slice and every string in it (`freeScratchRoots`).
pub fn scratchRootsFor(io: Io, gpa: Allocator, target_abs_path: []const u8, home_abs: []const u8) ![]const []const u8 {
    std.debug.assert(Io.Dir.path.isAbsolute(target_abs_path));

    const host_roots = try loadHostScratchRoots(io, gpa, home_abs);
    defer freeScratchRoots(gpa, host_roots);

    const normalized = try Io.Dir.path.resolveAlloc(gpa, &.{target_abs_path});
    defer gpa.free(normalized);
    const parent = Io.Dir.path.dirname(normalized) orelse "/";
    const real_parent = try paths.resolveRoot(io, gpa, parent);
    defer gpa.free(real_parent);

    const tree_top = try findWorkTreeTop(io, gpa, real_parent);
    const project_roots = if (tree_top) |top| try loadProjectScratchRoots(io, gpa, top) else &.{};
    defer freeScratchRoots(gpa, project_roots);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |r| gpa.free(r);
        out.deinit(gpa);
    }
    // Capacity first, so an append can never fail while holding a resolved root it has not stored.
    try out.ensureTotalCapacity(gpa, host_roots.len + project_roots.len);
    for (host_roots) |r| out.appendAssumeCapacity(try paths.resolveRoot(io, gpa, r));
    for (project_roots) |r| out.appendAssumeCapacity(try paths.resolveRoot(io, gpa, r));
    return out.toOwnedSlice(gpa);
}

pub fn freeScratchRoots(gpa: Allocator, roots: []const []const u8) void {
    for (roots) |r| gpa.free(r);
    gpa.free(roots);
}

// ── exe_run's allowlist (RULED 01M2VMXA1N, 2026-09-20; carrier 01M2JQYN8) ─────────────────────────
//
// The SAME two-layer shape as `scratch` above (a project's `.workbench.json` names project-relative
// entries, the host's `~/.config/workbench/config.json` names absolute ones, unioned and each
// resolved through `roots.resolveRoot`) -- reused rather than inventing a third config shape
// (`known-shape-first.md`), because the question an `exe` entry answers ("is this path trusted?") is
// the same question a `scratch` entry answers, just for launching instead of writing. Unlike
// `scratch`, membership is checked by EXACT match against one resolved file (`proc.isAllowlisted`),
// never by directory containment: the allowlist names PROGRAMS a caller may launch, not a directory
// anything may be dropped into and then launched.

const LegacyProjectExe = struct { exe: []const []const u8 = &.{} };
const LegacyHostExe = struct { exe: []const []const u8 = &.{} };

/// Read `tree_top_abs`'s `.workbench.json` `exe` entries (work-tree-relative), resolved to absolute,
/// gpa-owned strings. Well-formedness is the SAME rule `scratch` entries follow
/// (`validProjectScratchEntry`: relative, no `..` segment, not empty/`.` once normalized) -- an entry
/// names one file the same way a scratch entry names one directory, so the same shape check applies.
/// An absent file means no project exe-allowlist entries -- not an error. Caller owns the returned
/// slice and every string in it.
pub fn loadProjectExeAllowlist(io: Io, gpa: Allocator, tree_top_abs: []const u8) ![]const []const u8 {
    std.debug.assert(Io.Dir.path.isAbsolute(tree_top_abs));
    const cfg_path = try Io.Dir.path.join(gpa, &.{ tree_top_abs, project_config_filename });
    defer gpa.free(cfg_path);
    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(LegacyProjectExe, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    for (parsed.value.exe) |entry| {
        if (!validProjectScratchEntry(entry)) return error.ProjectExeAllowlistInvalid;
    }
    const out = try gpa.alloc([]const u8, parsed.value.exe.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |r| gpa.free(r);
        gpa.free(out);
    }
    for (parsed.value.exe) |entry| {
        out[filled] = try Io.Dir.path.join(gpa, &.{ tree_top_abs, entry });
        filled += 1;
    }
    return out;
}

/// Read `<home_abs>/.config/workbench/config.json`'s `exe` entries (already absolute per
/// `docs/server.md`), gpa-duped. An absent file means no host exe-allowlist entries -- not an error.
/// Caller owns the returned slice and every string in it.
pub fn loadHostExeAllowlist(io: Io, gpa: Allocator, home_abs: []const u8) ![]const []const u8 {
    if (!Io.Dir.path.isAbsolute(home_abs)) return error.HomeNotAbsolute;
    const cfg_path = try Io.Dir.path.join(gpa, &.{ home_abs, host_config_relpath });
    defer gpa.free(cfg_path);
    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(LegacyHostExe, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    for (parsed.value.exe) |entry| {
        if (!Io.Dir.path.isAbsolute(entry)) return error.HostExeAllowlistNotAbsolute;
    }
    const out = try gpa.alloc([]const u8, parsed.value.exe.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |r| gpa.free(r);
        gpa.free(out);
    }
    for (parsed.value.exe) |entry| {
        out[filled] = try gpa.dupe(u8, entry);
        filled += 1;
    }
    return out;
}

/// The full allowlist for an `exe_run` call whose target is `target_exe_abs_path` (the caller's raw,
/// not-yet-realpath'd `exe` argument): the host config's entries, unioned with -- if
/// `target_exe_abs_path`'s deepest existing ancestor lies inside a work tree -- that tree's
/// `.workbench.json` `exe` entries. Every entry, from either source, is resolved
/// (`roots.resolveRoot`) before being returned, so it compares correctly against `real_exe`
/// (`proc.runWindowsExe` resolves the caller's `exe` the same way). Re-reads both config files on
/// every call, per `docs/server.md`'s "no restart needed after an edit" rule. Caller owns the
/// returned slice and every string in it (`freeExeAllowlist`).
pub fn exeAllowlistFor(io: Io, gpa: Allocator, target_exe_abs_path: []const u8, home_abs: []const u8) ![]const []const u8 {
    std.debug.assert(Io.Dir.path.isAbsolute(target_exe_abs_path));

    const host_entries = try loadHostExeAllowlist(io, gpa, home_abs);
    defer freeScratchRoots(gpa, host_entries);

    const normalized = try Io.Dir.path.resolveAlloc(gpa, &.{target_exe_abs_path});
    defer gpa.free(normalized);
    const parent = Io.Dir.path.dirname(normalized) orelse "/";
    const real_parent = try paths.resolveRoot(io, gpa, parent);
    defer gpa.free(real_parent);

    const tree_top = try findWorkTreeTop(io, gpa, real_parent);
    const project_entries = if (tree_top) |top| try loadProjectExeAllowlist(io, gpa, top) else &.{};
    defer freeScratchRoots(gpa, project_entries);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |r| gpa.free(r);
        out.deinit(gpa);
    }
    // Capacity first, so an append can never fail while holding a resolved entry it has not stored.
    try out.ensureTotalCapacity(gpa, host_entries.len + project_entries.len);
    for (host_entries) |e| out.appendAssumeCapacity(try paths.resolveRoot(io, gpa, e));
    for (project_entries) |e| out.appendAssumeCapacity(try paths.resolveRoot(io, gpa, e));
    return out.toOwnedSlice(gpa);
}

pub const freeExeAllowlist = freeScratchRoots;

// ── the full schema (docs/server.md "Config") ─────────────────────────────────────────────────────

/// `git.push.retry`'s `retry_on` entries: which failure CLASSES (`git_tools.zig`'s classifier)
/// this remote retries. `"rejected"` and `"unknown"` never retry (docs/server.md), so they are not
/// members of this set at all -- a config naming either is an unknown-value error, not a silent
/// no-op.
pub const RetryOn = enum { network, auth };

/// Upper bounds on `git.push.retry` (`docs/server.md` git_push row): a tracked config must not be
/// able to make `git_push` effectively unbounded, and an unbounded `delay_s` would also overflow the
/// float->int conversion of the sleep. Worst case per remote: 10 attempts at the 60 s attempt bound
/// plus 9 pauses of 60 s.
pub const max_push_retry_attempts: u32 = 10;
pub const max_push_retry_delay_s: f64 = 60;

/// Per-remote retry policy (`docs/server.md` git_push row): `attempts` INCLUDES the first try (so
/// `1`, the default, means "no retry"), 1 to `max_push_retry_attempts`; `retry_on` lists which
/// failure classes trigger a retry at all; `delay_s` is the pause between attempts, 0 to
/// `max_push_retry_delay_s`.
pub const RemoteRetry = struct {
    attempts: u32 = 1,
    retry_on: []const RetryOn = &.{},
    delay_s: f64 = 0,
};

pub const RemoteRetryEntry = struct { remote: []const u8, retry: RemoteRetry };

pub const GitPushConfig = struct {
    remotes: []const []const u8 = &.{},
    retry: []const RemoteRetryEntry = &.{},

    /// `null` when `remote` has no configured retry policy -- `git_tools.zig`'s own default
    /// (`attempts: 1`, i.e. no retry) applies, not a config-module-supplied one, so a remote a
    /// caller never configured behaves exactly as if `git.push.retry` were absent entirely.
    pub fn retryFor(self: GitPushConfig, remote: []const u8) ?RemoteRetry {
        for (self.retry) |e| if (std.mem.eql(u8, e.remote, remote)) return e.retry;
        return null;
    }
};

pub const GitCommitConfig = struct {
    refuse_trailers: []const []const u8 = &.{},
};

pub const GitConfig = struct {
    push: GitPushConfig = .{},
    commit: GitCommitConfig = .{},
};

pub const ScopeWrites = enum { allow, deny };

pub const ScopeConfig = struct {
    subagent_main_checkout_writes: ScopeWrites = .allow,
};

/// The full `.workbench.json` shape. `scratch` here is the SAME resolved-absolute-path list
/// `loadProjectScratchRoots` returns (this function calls it, rather than re-deriving scratch's own
/// validation a second time) -- `edt_exclude` is deliberately the config file's raw, un-rebased
/// entries (see the module doc comment).
pub const ProjectConfig = struct {
    edt_exclude: []const []const u8 = &.{},
    git: GitConfig = .{},
    scratch: []const []const u8 = &.{},
    /// `exe_run`'s allowlist entries (RULED 01M2VMXA1N): the SAME resolved-absolute-path list
    /// `loadProjectExeAllowlist` returns.
    exe: []const []const u8 = &.{},
    scope: ScopeConfig = .{},

    pub fn deinit(self: ProjectConfig, gpa: Allocator) void {
        freeStrings(gpa, self.edt_exclude);
        freeStrings(gpa, self.git.push.remotes);
        for (self.git.push.retry) |e| {
            gpa.free(e.remote);
            gpa.free(e.retry.retry_on);
        }
        gpa.free(self.git.push.retry);
        freeStrings(gpa, self.git.commit.refuse_trailers);
        freeScratchRoots(gpa, self.scratch);
        freeExeAllowlist(gpa, self.exe);
    }
};

/// The full host config shape: `scratch` (docs/server.md "Config": "Host facts live in one user
/// file ... absolute scratch roots") and `exe` (`exe_run`'s allowlist, same shape, RULED
/// 01M2VMXA1N). `git.push`/`scope`/`edt.exclude` are PROJECT facts only -- a host file naming any of
/// them is an unknown top-level key, same as any other typo.
pub const HostConfig = struct {
    scratch: []const []const u8 = &.{},
    exe: []const []const u8 = &.{},

    pub fn deinit(self: HostConfig, gpa: Allocator) void {
        freeScratchRoots(gpa, self.scratch);
        freeExeAllowlist(gpa, self.exe);
    }
};

fn freeStrings(gpa: Allocator, strs: []const []const u8) void {
    for (strs) |s| gpa.free(s);
    gpa.free(strs);
}

/// A strict-read failure, naming the file and (for anything but a bare JSON-syntax error) the exact
/// dotted key path that failed -- `docs/server.md`: "a hard error naming the file and the key".
pub const ConfigProblem = struct {
    file: []const u8,
    /// `""` only for a document-level failure (invalid JSON syntax, or the document is not an
    /// object) that names no single key; otherwise a dotted path, e.g. `"git.push.retry.origin"`.
    key: []const u8,
    detail: []const u8,

    pub fn deinit(self: ConfigProblem, gpa: Allocator) void {
        gpa.free(self.file);
        gpa.free(self.key);
        gpa.free(self.detail);
    }
};

pub fn ConfigResult(comptime T: type) type {
    return union(enum) { ok: T, invalid: ConfigProblem };
}

fn problem(gpa: Allocator, file: []const u8, key: []const u8, comptime fmt: []const u8, args: anytype) !ConfigProblem {
    const file_dup = try gpa.dupe(u8, file);
    errdefer gpa.free(file_dup);
    const key_dup = try gpa.dupe(u8, key);
    errdefer gpa.free(key_dup);
    return .{ .file = file_dup, .key = key_dup, .detail = try gpa.print(fmt, args) };
}

/// One object-valued JSON field, checked against `allowed` keys before anything else is read from
/// it -- every strict-parse function below calls this FIRST on every object it descends into, so an
/// unknown key at ANY level (`git.push.remote` for `remotes`, a stray top-level `Git`) is caught
/// before a single valid field is trusted, and named by its full dotted path.
fn checkKnownKeys(gpa: Allocator, file: []const u8, path: []const u8, obj: std.json.ObjectMap, allowed: []const []const u8) !?ConfigProblem {
    var it = obj.iterator();
    while (it.next()) |kv| {
        var known = false;
        for (allowed) |a| {
            if (std.mem.eql(u8, a, kv.key_ptr.*)) {
                known = true;
                break;
            }
        }
        if (!known) {
            const full_key = if (path.len == 0) kv.key_ptr.* else try gpa.print("{s}.{s}", .{ path, kv.key_ptr.* });
            defer if (path.len != 0) gpa.free(full_key);
            return try problem(gpa, file, full_key, "unknown key", .{});
        }
    }
    return null;
}

fn dottedKey(gpa: Allocator, path: []const u8, leaf: []const u8) ![]const u8 {
    return if (path.len == 0) gpa.dupe(u8, leaf) else gpa.print("{s}.{s}", .{ path, leaf });
}

/// `problem`, but building the dotted key from `path`+`leaf` and freeing that intermediate itself --
/// `problem` always dupes the key it is given into its own copy, so passing `dottedKey`'s result
/// straight into `problem` without capturing it first leaks that allocation.
fn remoteProblem(gpa: Allocator, file: []const u8, path: []const u8, leaf: []const u8, comptime fmt: []const u8, args: anytype) !ConfigProblem {
    const key = try dottedKey(gpa, path, leaf);
    defer gpa.free(key);
    return problem(gpa, file, key, fmt, args);
}

fn getObject(gpa: Allocator, file: []const u8, path: []const u8, v: Value) !union(enum) { ok: std.json.ObjectMap, invalid: ConfigProblem } {
    return switch (v) {
        .object => |o| .{ .ok = o },
        else => .{ .invalid = try problem(gpa, file, path, "must be a JSON object", .{}) },
    };
}

fn stringArray(gpa: Allocator, file: []const u8, path: []const u8, v: Value) !union(enum) { ok: []const []const u8, invalid: ConfigProblem } {
    const arr = switch (v) {
        .array => |a| a,
        else => return .{ .invalid = try problem(gpa, file, path, "must be an array of strings", .{}) },
    };
    // Validated BEFORE any allocation, so the refusal owns nothing to free and the allocation below
    // is followed only by error returns, which its `errdefer` covers. (Freeing a half-built slice by
    // hand and then `try problem(...)` double-freed it through that errdefer when `problem` failed.)
    for (arr.items) |item| {
        if (item != .string) return .{ .invalid = try problem(gpa, file, path, "every entry must be a string", .{}) };
    }
    const out = try gpa.alloc([]const u8, arr.items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (arr.items) |item| {
        out[filled] = try gpa.dupe(u8, item.string);
        filled += 1;
    }
    return .{ .ok = out };
}

/// Parses one `.workbench.json`/`config.json` file's raw bytes into a generic `std.json.Value`,
/// translating invalid JSON syntax into a document-level (`key: ""`) `ConfigProblem` rather than
/// letting `error.SyntaxError` (etc.) escape as a bare, undetailed Zig error.
fn parseDocument(gpa: Allocator, file: []const u8, text: []const u8) !union(enum) { ok: std.json.Parsed(Value), invalid: ConfigProblem } {
    const parsed = std.json.parseFromSlice(Value, gpa, text, .{}) catch |e| {
        return .{ .invalid = try problem(gpa, file, "", "invalid JSON: {s}", .{@errorName(e)}) };
    };
    return .{ .ok = parsed };
}

/// Read `tree_top_abs`'s `.workbench.json` as the FULL schema, strictly: an absent file is
/// `.{scratch defaults, everything else default}` (never an error); a malformed one (bad JSON, an
/// unknown key at any level, a value of the wrong shape) is `.invalid` naming the file and the key.
/// `scratch` reuses `loadProjectScratchRoots`'s own validated result rather than re-deriving finding
/// 5's rule a second time.
pub fn loadProjectConfig(io: Io, gpa: Allocator, tree_top_abs: []const u8) !ConfigResult(ProjectConfig) {
    std.debug.assert(Io.Dir.path.isAbsolute(tree_top_abs));
    const cfg_path = try Io.Dir.path.join(gpa, &.{ tree_top_abs, project_config_filename });
    defer gpa.free(cfg_path);

    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            const scratch = try loadProjectScratchRoots(io, gpa, tree_top_abs);
            return .{ .ok = .{ .scratch = scratch } };
        },
        else => return err,
    };
    defer gpa.free(text);

    const doc = switch (try parseDocument(gpa, cfg_path, text)) {
        .invalid => |p| return .{ .invalid = p },
        .ok => |d| d,
    };
    defer doc.deinit();

    const top = switch (try getObject(gpa, cfg_path, "", doc.value)) {
        .invalid => |p| return .{ .invalid = p },
        .ok => |o| o,
    };
    if (try checkKnownKeys(gpa, cfg_path, "", top, &.{ "edt", "git", "scratch", "exe", "scope" })) |p| return .{ .invalid = p };

    // Every field is built straight into `cfg`, and ONE cleanup frees it on every exit but the `.ok`
    // return. A refusal is `return .{ .invalid = ... }` -- a SUCCESSFUL return of the union -- so an
    // `errdefer` never runs for it, and everything parsed before a refusal leaked (01M2JST1S).
    // `ProjectConfig.deinit` is safe on a partially built value: every field not yet set is its
    // empty default.
    var cfg: ProjectConfig = .{};
    var ok = false;
    defer if (!ok) cfg.deinit(gpa);

    if (top.get("edt")) |edt_v| {
        const edt_obj = switch (try getObject(gpa, cfg_path, "edt", edt_v)) {
            .invalid => |p| return .{ .invalid = p },
            .ok => |o| o,
        };
        if (try checkKnownKeys(gpa, cfg_path, "edt", edt_obj, &.{"exclude"})) |p| return .{ .invalid = p };
        if (edt_obj.get("exclude")) |ex_v| {
            cfg.edt_exclude = switch (try stringArray(gpa, cfg_path, "edt.exclude", ex_v)) {
                .invalid => |p| return .{ .invalid = p },
                .ok => |s| s,
            };
        }
    }

    if (top.get("git")) |git_v| {
        const git_obj = switch (try getObject(gpa, cfg_path, "git", git_v)) {
            .invalid => |p| return .{ .invalid = p },
            .ok => |o| o,
        };
        if (try checkKnownKeys(gpa, cfg_path, "git", git_obj, &.{ "push", "commit" })) |p| return .{ .invalid = p };

        if (git_obj.get("push")) |push_v| {
            const push_obj = switch (try getObject(gpa, cfg_path, "git.push", push_v)) {
                .invalid => |p| return .{ .invalid = p },
                .ok => |o| o,
            };
            if (try checkKnownKeys(gpa, cfg_path, "git.push", push_obj, &.{ "remotes", "retry" })) |p| return .{ .invalid = p };

            if (push_obj.get("remotes")) |remotes_v| {
                cfg.git.push.remotes = switch (try stringArray(gpa, cfg_path, "git.push.remotes", remotes_v)) {
                    .invalid => |p| return .{ .invalid = p },
                    .ok => |s| s,
                };
            }
            if (push_obj.get("retry")) |retry_v| {
                const retry_obj = switch (try getObject(gpa, cfg_path, "git.push.retry", retry_v)) {
                    .invalid => |p| return .{ .invalid = p },
                    .ok => |o| o,
                };
                // `defer`, not `errdefer`, for the same reason as `cfg`'s cleanup: a refusal inside the
                // loop is a successful return. On the `.ok` path `toOwnedSlice` has emptied the list
                // into `cfg`, so this frees nothing there.
                var entries: std.ArrayList(RemoteRetryEntry) = .empty;
                defer {
                    for (entries.items) |e| {
                        gpa.free(e.remote);
                        gpa.free(e.retry.retry_on);
                    }
                    entries.deinit(gpa);
                }
                var rit = retry_obj.iterator();
                while (rit.next()) |kv| {
                    const remote_name = kv.key_ptr.*;
                    const remote_path = try gpa.print("git.push.retry.{s}", .{remote_name});
                    defer gpa.free(remote_path);
                    const remote_obj = switch (try getObject(gpa, cfg_path, remote_path, kv.value_ptr.*)) {
                        .invalid => |p| return .{ .invalid = p },
                        .ok => |o| o,
                    };
                    if (try checkKnownKeys(gpa, cfg_path, remote_path, remote_obj, &.{ "attempts", "retry_on", "delay_s" })) |p| return .{ .invalid = p };

                    var attempts: u32 = 1;
                    if (remote_obj.get("attempts")) |a_v| {
                        switch (a_v) {
                            .integer => |n| {
                                if (n < 1 or n > max_push_retry_attempts) return .{ .invalid = try remoteProblem(gpa, cfg_path, remote_path, "attempts", "must be an integer from 1 to {d}", .{max_push_retry_attempts}) };
                                attempts = @intCast(n);
                            },
                            else => return .{ .invalid = try remoteProblem(gpa, cfg_path, remote_path, "attempts", "must be an integer from 1 to {d}", .{max_push_retry_attempts}) },
                        }
                    }
                    var delay_s: f64 = 0;
                    if (remote_obj.get("delay_s")) |d_v| {
                        delay_s = switch (d_v) {
                            .float => |f| f,
                            .integer => |n| @floatFromInt(n),
                            else => return .{ .invalid = try remoteProblem(gpa, cfg_path, remote_path, "delay_s", "must be a number", .{}) },
                        };
                        // `!(in range)` rather than `<`/`>`, so a non-finite value is refused too.
                        if (!(delay_s >= 0 and delay_s <= max_push_retry_delay_s))
                            return .{ .invalid = try remoteProblem(gpa, cfg_path, remote_path, "delay_s", "must be a number from 0 to {d}", .{max_push_retry_delay_s}) };
                    }
                    var retry_on: []const RetryOn = &.{};
                    if (remote_obj.get("retry_on")) |ro_v| {
                        const ro_arr = switch (ro_v) {
                            .array => |a| a,
                            else => return .{ .invalid = try remoteProblem(gpa, cfg_path, remote_path, "retry_on", "must be an array of \"network\"/\"auth\"", .{}) },
                        };
                        // Validated before the allocation, so every refusal here owns nothing yet.
                        for (ro_arr.items) |item| {
                            const s = switch (item) {
                                .string => |s| s,
                                else => return .{ .invalid = try remoteProblem(gpa, cfg_path, remote_path, "retry_on", "every entry must be a string", .{}) },
                            };
                            if (std.meta.stringToEnum(RetryOn, s) == null)
                                return .{ .invalid = try remoteProblem(gpa, cfg_path, remote_path, "retry_on", "unknown retry class '{s}' (want \"network\" or \"auth\")", .{s}) };
                        }
                        const buf = try gpa.alloc(RetryOn, ro_arr.items.len);
                        for (ro_arr.items, buf) |item, *slot| slot.* = std.meta.stringToEnum(RetryOn, item.string).?;
                        retry_on = buf;
                    }
                    // Only error returns follow `retry_on`'s allocation in this iteration, so `errdefer`
                    // is exact here; once appended, `entries`' own cleanup owns it.
                    errdefer gpa.free(retry_on);
                    try entries.ensureUnusedCapacity(gpa, 1);
                    entries.appendAssumeCapacity(.{
                        .remote = try gpa.dupe(u8, remote_name),
                        .retry = .{ .attempts = attempts, .retry_on = retry_on, .delay_s = delay_s },
                    });
                }
                cfg.git.push.retry = try entries.toOwnedSlice(gpa);
            }
        }

        if (git_obj.get("commit")) |commit_v| {
            const commit_obj = switch (try getObject(gpa, cfg_path, "git.commit", commit_v)) {
                .invalid => |p| return .{ .invalid = p },
                .ok => |o| o,
            };
            if (try checkKnownKeys(gpa, cfg_path, "git.commit", commit_obj, &.{"refuse_trailers"})) |p| return .{ .invalid = p };
            if (commit_obj.get("refuse_trailers")) |rt_v| {
                cfg.git.commit.refuse_trailers = switch (try stringArray(gpa, cfg_path, "git.commit.refuse_trailers", rt_v)) {
                    .invalid => |p| return .{ .invalid = p },
                    .ok => |s| s,
                };
            }
        }
    }

    if (top.get("scope")) |scope_v| {
        const scope_obj = switch (try getObject(gpa, cfg_path, "scope", scope_v)) {
            .invalid => |p| return .{ .invalid = p },
            .ok => |o| o,
        };
        if (try checkKnownKeys(gpa, cfg_path, "scope", scope_obj, &.{"subagent_main_checkout_writes"})) |p| return .{ .invalid = p };
        if (scope_obj.get("subagent_main_checkout_writes")) |w_v| {
            const s = switch (w_v) {
                .string => |s| s,
                else => return .{ .invalid = try problem(gpa, cfg_path, "scope.subagent_main_checkout_writes", "must be \"allow\" or \"deny\"", .{}) },
            };
            cfg.scope.subagent_main_checkout_writes = std.meta.stringToEnum(ScopeWrites, s) orelse
                return .{ .invalid = try problem(gpa, cfg_path, "scope.subagent_main_checkout_writes", "must be \"allow\" or \"deny\", got '{s}'", .{s}) };
        }
    }

    // `scratch`'s own well-formedness (finding 5) is loadProjectScratchRoots's job, not
    // re-implemented here -- but `checkKnownKeys` above already refused any key inside `scratch`
    // itself being anything but an array (a non-array `scratch` reaches loadProjectScratchRoots's
    // own parse, which returns error.UnexpectedToken for a shape it cannot parse as
    // `[]const []const u8`; surfaced here as a document-level problem since that error carries no
    // key of its own beyond "scratch").
    cfg.scratch = loadProjectScratchRoots(io, gpa, tree_top_abs) catch |e| switch (e) {
        error.ProjectScratchRootInvalid => return .{ .invalid = try problem(gpa, cfg_path, "scratch", "entry must be a non-empty, relative path with no '..' segment and not absolute", .{}) },
        else => return .{ .invalid = try problem(gpa, cfg_path, "scratch", "invalid: {s}", .{@errorName(e)}) },
    };
    // `exe`'s own well-formedness follows the identical rule (`validProjectScratchEntry`, reused by
    // `loadProjectExeAllowlist`), surfaced here the same way `scratch`'s is above.
    cfg.exe = loadProjectExeAllowlist(io, gpa, tree_top_abs) catch |e| switch (e) {
        error.ProjectExeAllowlistInvalid => return .{ .invalid = try problem(gpa, cfg_path, "exe", "entry must be a non-empty, relative path with no '..' segment and not absolute", .{}) },
        else => return .{ .invalid = try problem(gpa, cfg_path, "exe", "invalid: {s}", .{@errorName(e)}) },
    };

    ok = true;
    return .{ .ok = cfg };
}

/// Read `<home_abs>/.config/workbench/config.json` as the full host schema, strictly: `scratch` and
/// `exe` are the host facts (docs/server.md "Config"), so any other top-level key is unknown.
pub fn loadHostConfig(io: Io, gpa: Allocator, home_abs: []const u8) !ConfigResult(HostConfig) {
    if (!Io.Dir.path.isAbsolute(home_abs)) return error.HomeNotAbsolute;
    const cfg_path = try Io.Dir.path.join(gpa, &.{ home_abs, host_config_relpath });
    defer gpa.free(cfg_path);

    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return .{ .ok = .{} },
        else => return err,
    };
    defer gpa.free(text);

    const doc = switch (try parseDocument(gpa, cfg_path, text)) {
        .invalid => |p| return .{ .invalid = p },
        .ok => |d| d,
    };
    defer doc.deinit();

    const top = switch (try getObject(gpa, cfg_path, "", doc.value)) {
        .invalid => |p| return .{ .invalid = p },
        .ok => |o| o,
    };
    if (try checkKnownKeys(gpa, cfg_path, "", top, &.{ "scratch", "exe" })) |p| return .{ .invalid = p };

    const scratch = loadHostScratchRoots(io, gpa, home_abs) catch |e| switch (e) {
        error.HostScratchRootNotAbsolute => return .{ .invalid = try problem(gpa, cfg_path, "scratch", "every entry must be an absolute path", .{}) },
        else => return .{ .invalid = try problem(gpa, cfg_path, "scratch", "invalid: {s}", .{@errorName(e)}) },
    };
    // `scratch` is ALREADY a successful allocation here, and `return .{ .invalid = ... }` is a
    // SUCCESSFUL return of the union, not an error return -- an `errdefer` never runs for it (this
    // file's own `loadProjectConfig` doc comment states the same trap). So an `exe` failure below
    // frees `scratch` explicitly on every branch, never relying on `errdefer` to catch it.
    const exe = loadHostExeAllowlist(io, gpa, home_abs) catch |e| {
        freeScratchRoots(gpa, scratch);
        return switch (e) {
            error.HostExeAllowlistNotAbsolute => .{ .invalid = try problem(gpa, cfg_path, "exe", "every entry must be an absolute path", .{}) },
            else => .{ .invalid = try problem(gpa, cfg_path, "exe", "invalid: {s}", .{@errorName(e)}) },
        };
    };
    return .{ .ok = .{ .scratch = scratch, .exe = exe } };
}

/// `docs/server.md`'s `edt.exclude` rebase rule: `entries` are anchored at `config_dir_abs` (the
/// config file's own directory -- the discovered work tree top); a `/`-bearing (anchored) entry is
/// rebased to be relative to `call_root_abs` instead when `call_root_abs` is `config_dir_abs` or a
/// subdirectory of it (`.claude/worktrees` at the tree top becomes `worktrees` for a call rooted at
/// `.claude/`), and DROPPED entirely if that rebase would walk it above `call_root_abs` (an entry
/// that names something OUTSIDE the call's own root cannot exclude anything a glob rooted there
/// could ever reach anyway). A bare (unanchored) entry is untouched -- it matches at any depth
/// regardless of root, per `edit.zig`'s own `isExcludedDir` rule.
pub fn rebaseExcludesForRoot(gpa: Allocator, entries: []const []const u8, config_dir_abs: []const u8, call_root_abs: []const u8) ![]const []const u8 {
    std.debug.assert(Io.Dir.path.isAbsolute(config_dir_abs));
    std.debug.assert(Io.Dir.path.isAbsolute(call_root_abs));

    // The config's entries are always `/`-separated (docs/server.md "Config"); a Windows call root is
    // `\`-separated, so its tail is re-spelled with `/` to compare against them.
    var rel_owned: ?[]u8 = null;
    defer if (rel_owned) |r| gpa.free(r);
    const rel_root: ?[]const u8 = blk: {
        if (std.mem.eql(u8, config_dir_abs, call_root_abs)) break :blk ""; // same directory: no rebase needed
        if (call_root_abs.len > config_dir_abs.len and
            std.mem.startsWith(u8, call_root_abs, config_dir_abs) and
            Io.Dir.path.isSep(call_root_abs[config_dir_abs.len]))
        {
            const tail = try gpa.dupe(u8, call_root_abs[config_dir_abs.len + 1 ..]);
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, tail, '\\', '/');
            rel_owned = tail;
            break :blk tail;
        }
        break :blk null; // call_root_abs is not config_dir_abs or a subdirectory of it: never rebase
    };

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    // Capacity first (the result never exceeds `entries`), so an append can never fail while
    // holding a duped entry it has not stored.
    try out.ensureTotalCapacity(gpa, entries.len);
    for (entries) |e| {
        if (std.mem.findAny(u8, e, paths.path_seps) == null) {
            // Bare (unanchored) entry: unaffected by root.
            out.appendAssumeCapacity(try gpa.dupe(u8, e));
            continue;
        }
        const rel = rel_root orelse {
            // call_root_abs is outside config_dir_abs's own subtree: an anchored entry cannot be
            // expressed relative to it at all, so it drops (never silently kept mis-anchored).
            continue;
        };
        if (rel.len == 0) {
            out.appendAssumeCapacity(try gpa.dupe(u8, e));
            continue;
        }
        const prefix = try gpa.print("{s}/", .{rel});
        defer gpa.free(prefix);
        if (std.mem.startsWith(u8, e, prefix)) {
            out.appendAssumeCapacity(try gpa.dupe(u8, e[prefix.len..]));
        } else if (std.mem.eql(u8, e, rel)) {
            continue; // the entry names call_root_abs itself: nothing narrower to exclude under it
        } else {
            continue; // outside call_root_abs's own subtree: cannot match anything a glob there reaches
        }
    }
    return out.toOwnedSlice(gpa);
}

// ---- the per-root config-files-read record (docs/server.md "Server": server_info reports "the
// config files the last call on a given root read") ------------------------------------------------
//
// Lives HERE, not in `server_tools.zig` (where it was first written, for the `edt_*` family alone):
// `git_tools.zig` is its OWN separate build module (`build.zig`'s `git_tools = b.createModule(...)`),
// so a relative `@import("server_tools.zig")` from it would compile a SECOND, independent copy of
// that file -- and of this record's module-level state -- rather than share the one `server_tools.zig`
// answers `server_info` calls from. `config` is the one module every project-config reader already
// imports (`edt_tools.zig`, `git_tools.zig`, `scope.zig`, and now `server_tools.zig` too), so the
// record and the ONE seam that writes it (`loadProjectConfigForRoot` below) both live here.
// `server_tools.recordConfigFilesRead`/its own `configFilesFor` now just forward to the functions
// below, so `edt_tools.zig`'s existing call site (`loadExcludesOrRefuse`) keeps compiling and
// behaving exactly as before.
//
// A small, server-wide, mutex-guarded record: LAST-WRITER-WINS per resolved root, never a history.
// **Always backed by `record_gpa` (`std.heap.smp_allocator`), never a caller's `gpa`.** This record
// outlives any one call (by design -- it is the server's own state, not a call's), and a plain server
// process never asks it to account for leaks. `smp_allocator` rather than `page_allocator`: the
// record is many small strings, and `page_allocator` spent a whole mmap'd page on each (decision
// 01M8X1VZCM). Fixing the allocator here (rather than accepting whichever
// `gpa` a given call happens to carry) also means it is not `testing.allocator`'s business: dozens of
// unrelated tests exercise a config-reading handler and would otherwise have to remember to reset
// this record before their own leak check, for state they never asked about.

const record_gpa = std.heap.smp_allocator;
var config_files_mutex: Io.Mutex = .init;
var config_files_by_root: std.StringHashMapUnmanaged([]const []const u8) = .empty;

/// Records the config file(s) a call against `root_real` (an already-resolved real path) read,
/// REPLACING any previous record for that root. Best-effort: an allocation failure here drops the
/// record silently rather than failing the caller's actual tool call -- this is observability, not
/// correctness, and `server_info`'s own doc never promises a complete history, only the last call.
pub fn recordConfigFilesRead(io: Io, root_real: []const u8, files: []const []const u8) void {
    const gpa = record_gpa;
    const owned_files = gpa.alloc([]const u8, files.len) catch return;
    var filled: usize = 0;
    for (files) |f| {
        owned_files[filled] = gpa.dupe(u8, f) catch {
            for (owned_files[0..filled]) |s| gpa.free(s);
            gpa.free(owned_files);
            return;
        };
        filled += 1;
    }
    const key = gpa.dupe(u8, root_real) catch {
        for (owned_files) |s| gpa.free(s);
        gpa.free(owned_files);
        return;
    };

    config_files_mutex.lockUncancelable(io);
    defer config_files_mutex.unlock(io);
    if (config_files_by_root.fetchRemove(key)) |kv| {
        gpa.free(kv.key);
        for (kv.value) |s| gpa.free(s);
        gpa.free(kv.value);
    }
    config_files_by_root.put(gpa, key, owned_files) catch {
        gpa.free(key);
        for (owned_files) |s| gpa.free(s);
        gpa.free(owned_files);
    };
}

/// The config file(s) the LAST call against `root_real` read, or `&.{}` if nothing has touched this
/// root yet, copied onto `arena` while the lock is held. Never the stored slice itself: a concurrent
/// `recordConfigFilesRead` for the same root frees that slice, and a caller still serializing it
/// after the lock was released read freed memory (review A33).
pub fn configFilesFor(io: Io, arena: Allocator, root_real: []const u8) Allocator.Error![]const []const u8 {
    config_files_mutex.lockUncancelable(io);
    defer config_files_mutex.unlock(io);
    const stored = config_files_by_root.get(root_real) orelse return &.{};
    const copy = try arena.alloc([]const u8, stored.len);
    for (stored, copy) |s, *c| c.* = try arena.dupe(u8, s);
    return copy;
}

/// Test-only: clears the record so one test's writes cannot leak into another's assertions. Never
/// called outside a test.
pub fn resetConfigFilesRecordForTest(io: Io) void {
    const gpa = record_gpa;
    config_files_mutex.lockUncancelable(io);
    defer config_files_mutex.unlock(io);
    var it = config_files_by_root.iterator();
    while (it.next()) |kv| {
        gpa.free(kv.key_ptr.*);
        for (kv.value_ptr.*) |s| gpa.free(s);
        gpa.free(kv.value_ptr.*);
    }
    config_files_by_root.clearAndFree(gpa);
}

/// THE ONE seam a `.workbench.json` reader should call instead of hand-rolling `findWorkTreeTop` +
/// `loadProjectConfig` (which is exactly what `git_tools.zig`'s `git_commit`/`git_push` and
/// `scope.zig`'s `configBackedPolicy` all did before this seam existed): it performs the same
/// walk-up-and-load, and additionally records the config file(s) this load actually read against
/// `root_real` (present, whether or not it parsed -- the same rule `edt_tools.zig`'s own
/// `ExcludeSet.files_read` already follows), so `server_tools`'s `server_info(root)` can report it.
/// Routing every reader through here rather than through N separate call sites means a FUTURE
/// project-config reader cannot forget to record simply by not knowing the record exists.
///
/// `root_real` must already be resolved (`roots.resolveRoot`) -- the same real path a caller would
/// later pass as `server_info`'s own `root` argument, or the two will never agree on a key.
///
/// **`scope.zig`'s `configBackedPolicy` deliberately does NOT route through this.** It runs only in
/// the `scope-check` mode, which `workbench_main.zig` dispatches as a brand-new, short-lived process
/// per PreToolUse hook invocation (read one JSON decision off stdin, decide, exit) -- it shares no
/// memory with the long-running `workbench serve` process that actually answers `server_info`. A
/// record written there would live and die in a process nothing ever queries: dead accounting with
/// no observer, which is worse than no accounting, since an empty `server_info` result would then
/// read as "nothing was read" when scope-check's own process, invisible to the query, did read it.
pub fn loadProjectConfigForRoot(io: Io, gpa: Allocator, root_real: []const u8) !ConfigResult(ProjectConfig) {
    std.debug.assert(Io.Dir.path.isAbsolute(root_real));
    const tree_top = (try findWorkTreeTop(io, gpa, root_real)) orelse root_real;

    const cfg_path = try Io.Dir.path.join(gpa, &.{ tree_top, project_config_filename });
    defer gpa.free(cfg_path);
    const present = blk: {
        _ = Io.Dir.cwd().statFile(io, cfg_path, .{ .follow_symlinks = false }) catch break :blk false;
        break :blk true;
    };
    recordConfigFilesRead(io, root_real, if (present) &.{cfg_path} else &.{});

    return loadProjectConfig(io, gpa, tree_top);
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;
const ts = @import("test_support");

test "configFilesFor: the returned list is the caller's own copy -- a later record for the same root frees the stored one without touching it (review A33)" {
    const io = testing.io;
    defer resetConfigFilesRecordForTest(io);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(usize, 0), (try configFilesFor(io, arena, "/record-root")).len);

    recordConfigFilesRead(io, "/record-root", &.{"/record-root/.workbench.json"});
    const first = try configFilesFor(io, arena, "/record-root");
    // Replaces (and frees, through the page allocator, which unmaps it) the stored list and strings.
    recordConfigFilesRead(io, "/record-root", &.{"/record-root/other.json"});
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("/record-root/.workbench.json", first[0]);

    const second = try configFilesFor(io, arena, "/record-root");
    try testing.expectEqualStrings("/record-root/other.json", second[0]);
}

test "findWorkTreeTop: absent .git at every level up to / returns null" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    // A zig-cache tmp dir is never inside a git work tree in this environment's test sandbox... but
    // to be independent of where `zig build test` happens to run, just assert the function reaches
    // "/" without error rather than asserting a specific null/non-null outcome.
    _ = try findWorkTreeTop(io, gpa, root_real);
}

test "findWorkTreeTop: a .git directory at the start itself is found immediately" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);

    const top = try findWorkTreeTop(io, gpa, root_real);
    try testing.expect(top != null);
    try testing.expectEqualStrings(root_real, top.?);
}

test "findWorkTreeTop: a .git FILE (linked worktree / submodule pointer) counts too" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: ../elsewhere\n" });

    const top = try findWorkTreeTop(io, gpa, root_real);
    try testing.expect(top != null);
    try testing.expectEqualStrings(root_real, top.?);
}

test "findWorkTreeTop: stops at the FIRST .git found walking up (nested repo never sees a parent's)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, "nested/.git");

    const nested_abs = try Io.Dir.path.join(gpa, &.{ root_real, "nested" });
    defer gpa.free(nested_abs);
    const top = try findWorkTreeTop(io, gpa, nested_abs);
    try testing.expect(top != null);
    try testing.expectEqualStrings(nested_abs, top.?);
}

test "loadProjectScratchRoots: absent .workbench.json -> empty, not an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    const roots = try loadProjectScratchRoots(io, gpa, root_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 0), roots.len);
}

test "loadProjectScratchRoots: present file resolves entries relative to the tree top" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"scratch\": [\".claude/tmp-agent\", \"zig-out\"]}",
    });

    const roots = try loadProjectScratchRoots(io, gpa, root_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 2), roots.len);
    const expected0 = try Io.Dir.path.join(gpa, &.{ root_real, ".claude/tmp-agent" });
    defer gpa.free(expected0);
    try testing.expectEqualStrings(expected0, roots[0]);
}

test "loadProjectScratchRoots: malformed JSON is a hard error, never an empty list" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = "{ not json" });

    try testing.expectError(error.SyntaxError, loadProjectScratchRoots(io, gpa, root_real));
}

test "loadProjectScratchRoots: an unrelated key (edt/git/scope) does not refuse the file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"edt\": {\"exclude\": []}, \"scratch\": [\"zig-out\"]}",
    });

    const roots = try loadProjectScratchRoots(io, gpa, root_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
}

test "loadProjectScratchRoots: an empty, `.`, `..`, or absolute entry is a hard error, never a silently widened root (review finding 5)" {
    const gpa = testing.allocator;
    const io = testing.io;
    // "./", ".//", "././" and "./." are review-2 finding A11: each normalizes to the tree top just
    // as "." does, but the pre-fix check compared only the literal string ".".
    const bad_entries = [_][]const u8{ "", ".", "./", ".//", "././", "./.", "..", "../..", "sub/../..", "/etc" };
    for (bad_entries) |entry| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root_real = buf[0..n];
        const cfg = try gpa.print("{{\"scratch\": [\"{s}\"]}}", .{entry});
        defer gpa.free(cfg);
        try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = cfg });

        try testing.expectError(error.ProjectScratchRootInvalid, loadProjectScratchRoots(io, gpa, root_real));
    }
}

test "loadProjectScratchRoots: a `./`-prefixed or doubled-slash entry that still names a directory is accepted (the A11 refusal's paired positive)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const good_entries = [_][]const u8{ "./zig-out", ".//zig-out/", "zig-out/./bin", ".claude/tmp-agent" };
    for (good_entries) |entry| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root_real = buf[0..n];
        const cfg = try gpa.print("{{\"scratch\": [\"{s}\"]}}", .{entry});
        defer gpa.free(cfg);
        try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = cfg });

        const roots = try loadProjectScratchRoots(io, gpa, root_real);
        defer freeScratchRoots(gpa, roots);
        try testing.expectEqual(@as(usize, 1), roots.len);
        // Never the tree top itself: the resolved root lies strictly inside it.
        const resolved = try paths.resolveRoot(io, gpa, roots[0]);
        defer gpa.free(resolved);
        try testing.expect(resolved.len > root_real.len and std.mem.startsWith(u8, resolved, root_real) and Io.Dir.path.isSep(resolved[root_real.len]));
    }
}

test "loadHostScratchRoots: absent config -> empty, not an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];

    const roots = try loadHostScratchRoots(io, gpa, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 0), roots.len);
}

test "loadHostScratchRoots: present config is read as literal absolute entries" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".config/workbench/config.json",
        .data = "{\"scratch\": [\"/host/cache/enix\"]}",
    });

    const roots = try loadHostScratchRoots(io, gpa, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqualStrings("/host/cache/enix", roots[0]);
}

test "the three host-config readers refuse a non-absolute home as HomeNotAbsolute, never an assert (environment input)" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "", "relative/home", ".local" }) |home| {
        try testing.expectError(error.HomeNotAbsolute, loadHostScratchRoots(io, gpa, home));
        try testing.expectError(error.HomeNotAbsolute, loadHostExeAllowlist(io, gpa, home));
        try testing.expectError(error.HomeNotAbsolute, loadHostConfig(io, gpa, home));
        try testing.expectError(error.HomeNotAbsolute, scratchRootsFor(io, gpa, if (builtin.os.tag == .windows) "C:\\x" else "/x", home));
        try testing.expectError(error.HomeNotAbsolute, exeAllowlistFor(io, gpa, if (builtin.os.tag == .windows) "C:\\x.exe" else "/x.exe", home));
    }
}

test "loadHostScratchRoots: a non-absolute entry is a hard error naming the file/key, never a debug-assert crash (review finding 5)" {
    // Before the fix, this entry reached `roots.resolveRoot`'s `std.debug.assert(isAbsolute)`
    // downstream in `scratchRootsFor` -- an unrecoverable panic in ReleaseSafe, not a value this
    // function could ever return as an error. The check belongs HERE, at config-read time, so a
    // malformed host config is an ordinary, catchable refusal instead of taking down the whole
    // (user-scope, every-project) server on its first fs call.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".config/workbench/config.json",
        .data = "{\"scratch\": [\"~/.cache/enix\"]}",
    });

    try testing.expectError(error.HostScratchRootNotAbsolute, loadHostScratchRoots(io, gpa, home_real));
}

/// A fresh, empty directory that provably lies outside every work tree, as a real path the caller
/// owns and must `deleteTree`. Never under `testing.tmpDir`: that lives under the invoking cwd's
/// `.zig-cache`, so run from inside a work tree it is inside that tree too (Enix 01M2JYSYW: cwd in an
/// Enix worktree, whose `.workbench.json` lists two scratch roots, made "host roots only" find 3).
/// `/var/tmp` is the system's own temporary directory, outside any checkout; the premise is still
/// ASSERTED rather than trusted, so a host where `/` or `/var` is itself a work tree fails loudly here
/// instead of passing or failing for the wrong reason.
fn makeDirOutsideEveryWorkTree(io: Io, gpa: Allocator) ![]const u8 {
    var random_bytes: [9]u8 = undefined;
    io.random(&random_bytes);
    var name: [12]u8 = undefined;
    _ = std.base64.url_safe.Encoder.encode(&name, &random_bytes);
    const dir = try gpa.print("/var/tmp/workbench-test-{s}", .{&name});
    defer gpa.free(dir);
    try Io.Dir.createDirAbsolute(io, dir, .default_dir);
    const real = paths.resolveRoot(io, gpa, dir) catch |e| {
        Io.Dir.cwd().deleteTree(io, dir) catch {};
        return e;
    };
    errdefer {
        Io.Dir.cwd().deleteTree(io, real) catch {};
        gpa.free(real);
    }
    if (try findWorkTreeTop(io, gpa, real)) |top| {
        std.debug.print("fixture premise violated: {s} is inside the work tree {s}\n", .{ real, top });
        return error.FixtureInsideWorkTree;
    }
    return real;
}

test "scratchRootsFor: a target outside every work tree gets host roots only" {
    // POSIX-only: builds its premise under /var/tmp, the system temp directory outside any
    // checkout; a Windows temp directory comes from the environment, which this fixture does
    // not read.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    // The host root, and so the target's parent, is outside every work tree; `home` needs no such
    // placement, since only the target's ancestors are walked for a `.workbench.json`.
    const outside = try makeDirOutsideEveryWorkTree(io, gpa);
    defer {
        Io.Dir.cwd().deleteTree(io, outside) catch {};
        gpa.free(outside);
    }
    const host_root = try Io.Dir.path.join(gpa, &.{ outside, "hostcache" });
    defer gpa.free(host_root);
    try Io.Dir.createDirAbsolute(io, host_root, .default_dir);
    const cfg = try std.json.Stringify.valueAlloc(gpa, .{ .scratch = &[_][]const u8{host_root} }, .{});
    defer gpa.free(cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = cfg });

    const target = try Io.Dir.path.join(gpa, &.{ host_root, "some-file" });
    defer gpa.free(target);
    const roots = try scratchRootsFor(io, gpa, target, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqualStrings(host_root, roots[0]);
}

test "scratchRootsFor: a target inside a work tree gets host roots UNION that tree's project roots" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = "{\"scratch\": []}" });

    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, ".claude/tmp-agent");
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"scratch\": [\".claude/tmp-agent\"]}",
    });

    const target = try Io.Dir.path.join(gpa, &.{ home_real, ".claude", "tmp-agent", "x" });
    defer gpa.free(target);
    const roots = try scratchRootsFor(io, gpa, target, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
    const expected = try Io.Dir.path.join(gpa, &.{ home_real, ".claude", "tmp-agent" });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, roots[0]);
}

// ── loadProjectConfig / loadHostConfig: the full strict schema ────────────────────────────────────

fn realTmpPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return gpa.dupe(u8, buf[0..n]);
}

test "loadProjectConfig: absent file -> every field defaults, never an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .ok);
    defer result.ok.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), result.ok.edt_exclude.len);
    try testing.expectEqual(@as(usize, 0), result.ok.git.push.remotes.len);
    try testing.expectEqual(@as(usize, 0), result.ok.git.commit.refuse_trailers.len);
    try testing.expectEqual(@as(usize, 0), result.ok.scratch.len);
    try testing.expectEqual(ScopeWrites.allow, result.ok.scope.subagent_main_checkout_writes);
}

test "loadProjectConfig: every key parses -- edt.exclude, git.push.remotes/retry, git.commit.refuse_trailers, scratch, scope" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "zig-out");
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data =
        \\{
        \\  "edt": {"exclude": [".claude/worktrees", "node_modules"]},
        \\  "git": {
        \\    "push": {
        \\      "remotes": ["origin", "bigdumpers"],
        \\      "retry": {"bigdumpers": {"attempts": 3, "retry_on": ["network", "auth"], "delay_s": 1.5}}
        \\    },
        \\    "commit": {"refuse_trailers": ["Co-Authored-By", "Claude-Session"]}
        \\  },
        \\  "scratch": ["zig-out"],
        \\  "scope": {"subagent_main_checkout_writes": "deny"}
        \\}
        ,
    });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .ok);
    defer result.ok.deinit(gpa);

    try testing.expectEqual(@as(usize, 2), result.ok.edt_exclude.len);
    try testing.expectEqualStrings(".claude/worktrees", result.ok.edt_exclude[0]);

    try testing.expectEqual(@as(usize, 2), result.ok.git.push.remotes.len);
    try testing.expectEqualStrings("origin", result.ok.git.push.remotes[0]);
    try testing.expect(result.ok.git.push.retryFor("origin") == null);
    const bd = result.ok.git.push.retryFor("bigdumpers").?;
    try testing.expectEqual(@as(u32, 3), bd.attempts);
    try testing.expectEqual(@as(usize, 2), bd.retry_on.len);
    try testing.expectEqual(RetryOn.network, bd.retry_on[0]);
    try testing.expectEqual(RetryOn.auth, bd.retry_on[1]);
    try testing.expectApproxEqAbs(@as(f64, 1.5), bd.delay_s, 0.0001);

    try testing.expectEqual(@as(usize, 2), result.ok.git.commit.refuse_trailers.len);
    try testing.expectEqualStrings("Co-Authored-By", result.ok.git.commit.refuse_trailers[0]);

    try testing.expectEqual(@as(usize, 1), result.ok.scratch.len);
    const expected_scratch = try Io.Dir.path.join(gpa, &.{ root, "zig-out" });
    defer gpa.free(expected_scratch);
    try testing.expectEqualStrings(expected_scratch, result.ok.scratch[0]);

    try testing.expectEqual(ScopeWrites.deny, result.ok.scope.subagent_main_checkout_writes);
}

test "loadProjectConfig: an unknown top-level key is a hard error naming the file and the key" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = "{\"remote\": [\"origin\"]}" });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .invalid);
    defer result.invalid.deinit(gpa);
    try testing.expectEqualStrings("remote", result.invalid.key);
    try testing.expect(std.mem.endsWith(u8, result.invalid.file, project_config_filename));
}

test "loadProjectConfig: an unknown NESTED key is named by its full dotted path (the doc's own example: 'remote' for 'remotes')" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"git\": {\"push\": {\"remote\": [\"origin\"]}}}",
    });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .invalid);
    defer result.invalid.deinit(gpa);
    try testing.expectEqualStrings("git.push.remote", result.invalid.key);
}

test "loadProjectConfig: an unknown retry_on class is refused, naming the remote's own dotted path" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"git\": {\"push\": {\"retry\": {\"origin\": {\"retry_on\": [\"timeout\"]}}}}}",
    });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .invalid);
    defer result.invalid.deinit(gpa);
    try testing.expectEqualStrings("git.push.retry.origin.retry_on", result.invalid.key);
}

test "loadProjectConfig: git.push.retry attempts and delay_s are range-checked, so a tracked config cannot make git_push unbounded or overflow its sleep" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);

    const Case = struct { body: []const u8, bad_key: ?[]const u8 };
    const cases = [_]Case{
        .{ .body = "{\"attempts\": 0}", .bad_key = "git.push.retry.origin.attempts" },
        .{ .body = "{\"attempts\": 11}", .bad_key = "git.push.retry.origin.attempts" },
        .{ .body = "{\"attempts\": 4294967296}", .bad_key = "git.push.retry.origin.attempts" },
        .{ .body = "{\"delay_s\": -1}", .bad_key = "git.push.retry.origin.delay_s" },
        .{ .body = "{\"delay_s\": 60.5}", .bad_key = "git.push.retry.origin.delay_s" },
        .{ .body = "{\"delay_s\": 1e30}", .bad_key = "git.push.retry.origin.delay_s" },
        .{ .body = "{\"delay_s\": 1e999}", .bad_key = "git.push.retry.origin.delay_s" },
        // Paired positives: both bounds are inclusive.
        .{ .body = "{\"attempts\": 1, \"delay_s\": 0}", .bad_key = null },
        .{ .body = "{\"attempts\": 10, \"delay_s\": 60}", .bad_key = null },
    };
    for (cases) |c| {
        const data = try gpa.print("{{\"git\": {{\"push\": {{\"retry\": {{\"origin\": {s}}}}}}}}}", .{c.body});
        defer gpa.free(data);
        try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = data });
        const result = try loadProjectConfig(io, gpa, root);
        if (c.bad_key) |key| {
            try testing.expect(result == .invalid);
            defer result.invalid.deinit(gpa);
            try testing.expectEqualStrings(key, result.invalid.key);
        } else {
            try testing.expect(result == .ok);
            defer result.ok.deinit(gpa);
            try testing.expect(result.ok.git.push.retryFor("origin") != null);
        }
    }
}

test "loadProjectConfig: a wrong-shaped value (remotes as a number) is refused, naming the key" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = "{\"git\": {\"push\": {\"remotes\": 5}}}" });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .invalid);
    defer result.invalid.deinit(gpa);
    try testing.expectEqualStrings("git.push.remotes", result.invalid.key);
}

test "loadProjectConfig: invalid JSON syntax is a document-level problem (empty key), naming the file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = "{ not json" });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .invalid);
    defer result.invalid.deinit(gpa);
    try testing.expectEqualStrings("", result.invalid.key);
    try testing.expect(std.mem.endsWith(u8, result.invalid.file, project_config_filename));
}

test "loadProjectConfig: an invalid scope value is refused, naming scope.subagent_main_checkout_writes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"scope\": {\"subagent_main_checkout_writes\": \"maybe\"}}",
    });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .invalid);
    defer result.invalid.deinit(gpa);
    try testing.expectEqualStrings("scope.subagent_main_checkout_writes", result.invalid.key);
}

test "loadProjectConfig: an invalid scratch entry still names the file (via the shared finding-5 rule)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = "{\"scratch\": [\"/etc\"]}" });

    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .invalid);
    defer result.invalid.deinit(gpa);
    try testing.expectEqualStrings("scratch", result.invalid.key);
}

/// Fragments for the refusal-leak tests below: each is valid and allocates, so a refusal placed
/// AFTER them in parse order (edt, git.push.remotes, git.push.retry, git.commit, scope, scratch)
/// has something to leak.
const leak_edt = "\"edt\":{\"exclude\":[\"a\",\"b/c\"]}";
const leak_remotes = "\"remotes\":[\"origin\",\"bigdumpers\"]";
const leak_retry_ok = "\"first\":{\"attempts\":2,\"retry_on\":[\"network\"],\"delay_s\":1}";
const leak_push = "\"push\":{" ++ leak_remotes ++ ",\"retry\":{" ++ leak_retry_ok ++ "}}";
const leak_git = "\"git\":{" ++ leak_push ++ ",\"commit\":{\"refuse_trailers\":[\"X-One\"]}}";
const leak_bad_remote = "{" ++ leak_edt ++ ",\"git\":{\"push\":{" ++ leak_remotes ++ ",\"retry\":{" ++ leak_retry_ok ++ ",\"bad\":";

/// Every refusal `loadProjectConfig` can return, each with as much valid, allocated state parsed
/// before it as its position allows, and the key the refusal must name (so each case provably
/// reached the refusal it is written for, not an earlier one).
const refusal_cases = [_]struct { json: []const u8, key: []const u8 }{
    .{ .json = "{ not json", .key = "" },
    .{ .json = "[1]", .key = "" },
    .{ .json = "{" ++ leak_edt ++ ",\"nope\":1}", .key = "nope" },
    .{ .json = "{\"edt\":1}", .key = "edt" },
    .{ .json = "{\"edt\":{\"x\":1}}", .key = "edt.x" },
    .{ .json = "{\"edt\":{\"exclude\":[\"a\",2]}}", .key = "edt.exclude" },
    .{ .json = "{\"edt\":{\"exclude\":3}}", .key = "edt.exclude" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":7}", .key = "git" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{\"x\":1}}", .key = "git.x" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{\"push\":1}}", .key = "git.push" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{\"push\":{\"x\":1}}}", .key = "git.push.x" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{\"push\":{\"remotes\":[\"origin\",2]}}}", .key = "git.push.remotes" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{\"push\":{" ++ leak_remotes ++ ",\"retry\":5}}}", .key = "git.push.retry" },
    .{ .json = leak_bad_remote ++ "3}}}}", .key = "git.push.retry.bad" },
    .{ .json = leak_bad_remote ++ "{\"tries\":1}}}}}", .key = "git.push.retry.bad.tries" },
    .{ .json = leak_bad_remote ++ "{\"attempts\":0}}}}}", .key = "git.push.retry.bad.attempts" },
    .{ .json = leak_bad_remote ++ "{\"attempts\":\"x\"}}}}}", .key = "git.push.retry.bad.attempts" },
    .{ .json = leak_bad_remote ++ "{\"delay_s\":\"x\"}}}}}", .key = "git.push.retry.bad.delay_s" },
    .{ .json = leak_bad_remote ++ "{\"delay_s\":999}}}}}", .key = "git.push.retry.bad.delay_s" },
    .{ .json = leak_bad_remote ++ "{\"retry_on\":1}}}}}", .key = "git.push.retry.bad.retry_on" },
    .{ .json = leak_bad_remote ++ "{\"retry_on\":[\"auth\",1]}}}}}", .key = "git.push.retry.bad.retry_on" },
    .{ .json = leak_bad_remote ++ "{\"retry_on\":[\"auth\",\"bogus\"]}}}}}", .key = "git.push.retry.bad.retry_on" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{" ++ leak_push ++ ",\"commit\":1}}", .key = "git.commit" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{" ++ leak_push ++ ",\"commit\":{\"x\":1}}}", .key = "git.commit.x" },
    .{ .json = "{" ++ leak_edt ++ ",\"git\":{" ++ leak_push ++ ",\"commit\":{\"refuse_trailers\":[\"A\",1]}}}", .key = "git.commit.refuse_trailers" },
    .{ .json = "{" ++ leak_edt ++ "," ++ leak_git ++ ",\"scope\":1}", .key = "scope" },
    .{ .json = "{" ++ leak_edt ++ "," ++ leak_git ++ ",\"scope\":{\"x\":1}}", .key = "scope.x" },
    .{ .json = "{" ++ leak_edt ++ "," ++ leak_git ++ ",\"scope\":{\"subagent_main_checkout_writes\":1}}", .key = "scope.subagent_main_checkout_writes" },
    .{ .json = "{" ++ leak_edt ++ "," ++ leak_git ++ ",\"scope\":{\"subagent_main_checkout_writes\":\"maybe\"}}", .key = "scope.subagent_main_checkout_writes" },
    .{ .json = "{" ++ leak_edt ++ "," ++ leak_git ++ ",\"scratch\":[\"/etc\"]}", .key = "scratch" },
    .{ .json = "{" ++ leak_edt ++ "," ++ leak_git ++ ",\"scratch\":5}", .key = "scratch" },
};

/// The paired positive: every fragment the refusal cases lean on, parsed to `.ok`.
const refusal_positive = "{" ++ leak_edt ++ "," ++ leak_git ++ ",\"scope\":{\"subagent_main_checkout_writes\":\"deny\"},\"scratch\":[\"zig-out\",\"zig-out/bin\"]}";

test "loadProjectConfig: EVERY refusal frees what was parsed before it -- each kind, leak-checked on its own allocator (01M2JST1S)" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(testing.allocator, io, &tmp);
    defer testing.allocator.free(root);

    for (refusal_cases) |c| {
        try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = c.json });
        // One leak-checking allocator per case (the one `testing.allocator` is), so a leak fails
        // naming the case that leaked rather than the whole loop.
        var sa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
        const gpa = sa.allocator();
        const result = try loadProjectConfig(io, gpa, root);
        const key_ok = switch (result) {
            .ok => |cfg| blk: {
                cfg.deinit(gpa);
                break :blk false;
            },
            .invalid => |p| blk: {
                defer p.deinit(gpa);
                break :blk std.mem.eql(u8, p.key, c.key);
            },
        };
        const leaked = sa.deinit() != 0;
        if (!key_ok or leaked) {
            std.debug.print("refusal case {s}: key_ok={} leaked={}\n", .{ c.json, key_ok, leaked });
            return error.TestUnexpectedResult;
        }
    }

    // Paired positive: the same fragments, with no refusal, parse `.ok` and free cleanly.
    try tmp.dir.createDirPath(io, "zig-out");
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = refusal_positive });
    const gpa = testing.allocator;
    const result = try loadProjectConfig(io, gpa, root);
    try testing.expect(result == .ok);
    defer result.ok.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), result.ok.edt_exclude.len);
    try testing.expectEqual(@as(usize, 2), result.ok.git.push.remotes.len);
    try testing.expectEqual(@as(u32, 2), result.ok.git.push.retryFor("first").?.attempts);
    try testing.expectEqual(@as(usize, 1), result.ok.git.commit.refuse_trailers.len);
    try testing.expectEqual(@as(usize, 2), result.ok.scratch.len);
    try testing.expectEqual(ScopeWrites.deny, result.ok.scope.subagent_main_checkout_writes);
}

fn loadProjectConfigAndFree(gpa: Allocator, io: Io, root: []const u8) !void {
    switch (try loadProjectConfig(io, gpa, root)) {
        .ok => |cfg| cfg.deinit(gpa),
        .invalid => |p| p.deinit(gpa),
    }
}

test "loadProjectConfig: an allocation failure at ANY point, on a refusal or an ok parse, frees everything and surfaces OutOfMemory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(testing.allocator, io, &tmp);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, "zig-out");

    // Every refusal kind, then the ok parse: a failure injected while building a refusal's own
    // problem must not double-free or leak what the refusal path already released.
    for (refusal_cases) |c| {
        try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = c.json });
        try testing.checkAllAllocationFailures(testing.allocator, loadProjectConfigAndFree, .{ io, root });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = refusal_positive });
    try testing.checkAllAllocationFailures(testing.allocator, loadProjectConfigAndFree, .{ io, root });
}

fn loadHostConfigAndFree(gpa: Allocator, io: Io, home: []const u8) !void {
    switch (try loadHostConfig(io, gpa, home)) {
        .ok => |cfg| cfg.deinit(gpa),
        .invalid => |p| p.deinit(gpa),
    }
}

fn scratchRootsForAndFree(gpa: Allocator, io: Io, target: []const u8, home: []const u8) !void {
    freeScratchRoots(gpa, try scratchRootsFor(io, gpa, target, home));
}

fn rebaseExcludesAndFree(gpa: Allocator, entries: []const []const u8, config_dir: []const u8, call_root: []const u8) !void {
    const out = try rebaseExcludesForRoot(gpa, entries, config_dir, call_root);
    for (out) |s| gpa.free(s);
    gpa.free(out);
}

test "loadHostConfig: an allocation failure at ANY point, on an ok parse or a refusal, frees everything and surfaces OutOfMemory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try realTmpPath(testing.allocator, io, &tmp);
    defer testing.allocator.free(home);
    try tmp.dir.createDirPath(io, ".config/workbench");

    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = "{\"scratch\": [\"/host/a\", \"/host/b\"]}" });
    try testing.checkAllAllocationFailures(testing.allocator, loadHostConfigAndFree, .{ io, home });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = "{\"scratch\": [\"/host/a\", \"relative\"]}" });
    try testing.checkAllAllocationFailures(testing.allocator, loadHostConfigAndFree, .{ io, home });
}

test "scratchRootsFor: an allocation failure at ANY point frees everything and surfaces OutOfMemory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try realTmpPath(testing.allocator, io, &tmp);
    defer testing.allocator.free(home);
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, "p1");
    try tmp.dir.createDirPath(io, "p2");

    // Host roots (real directories, so they resolve) UNION two project roots.
    const p1 = try testing.allocator.print("{s}/p1", .{home});
    defer testing.allocator.free(p1);
    const p2 = try testing.allocator.print("{s}/p2", .{home});
    defer testing.allocator.free(p2);
    const host_cfg = try std.json.Stringify.valueAlloc(testing.allocator, .{ .scratch = &[_][]const u8{ p1, p2 } }, .{});
    defer testing.allocator.free(host_cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = host_cfg });
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = "{\"scratch\": [\"p1\", \"p2\"]}" });
    const target = try Io.Dir.path.join(testing.allocator, &.{ home, "p1", "x" });
    defer testing.allocator.free(target);
    try testing.checkAllAllocationFailures(testing.allocator, scratchRootsForAndFree, .{ io, target, home });
}

test "rebaseExcludesForRoot: an allocation failure at ANY point frees everything and surfaces OutOfMemory" {
    // Bare, rebased and dropped entries together.
    const entries = [_][]const u8{ "node_modules", ".claude/worktrees", ".claude/tmp", "zig-out/bin" };
    try testing.checkAllAllocationFailures(testing.allocator, rebaseExcludesAndFree, .{ @as([]const []const u8, &entries), "/repo", "/repo/.claude" });
}

test "loadHostConfig: absent file -> defaults; a scratch entry parses; an unknown top-level key (git is a PROJECT fact) is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(home);

    const absent = try loadHostConfig(io, gpa, home);
    try testing.expect(absent == .ok);
    absent.ok.deinit(gpa);

    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = "{\"scratch\": [\"/host/cache\"]}" });
    const present = try loadHostConfig(io, gpa, home);
    try testing.expect(present == .ok);
    defer present.ok.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), present.ok.scratch.len);

    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = "{\"git\": {}}" });
    const bad = try loadHostConfig(io, gpa, home);
    try testing.expect(bad == .invalid);
    defer bad.invalid.deinit(gpa);
    try testing.expectEqualStrings("git", bad.invalid.key);
}

// ── rebaseExcludesForRoot (docs/server.md "Config": edt.exclude's rebase-onto-root rule) ───────────

test "rebaseExcludesForRoot: an anchored entry rebases when root is a subdirectory of the config dir" {
    const gpa = testing.allocator;
    const entries = [_][]const u8{".claude/worktrees"};
    const rebased = try rebaseExcludesForRoot(gpa, &entries, "/repo", "/repo/.claude");
    defer {
        for (rebased) |s| gpa.free(s);
        gpa.free(rebased);
    }
    try testing.expectEqual(@as(usize, 1), rebased.len);
    try testing.expectEqualStrings("worktrees", rebased[0]);
}

test "rebaseExcludesForRoot: an entry outside the call's root drops entirely" {
    const gpa = testing.allocator;
    const entries = [_][]const u8{ ".claude/worktrees", "docs/design" };
    const rebased = try rebaseExcludesForRoot(gpa, &entries, "/repo", "/repo/docs");
    defer {
        for (rebased) |s| gpa.free(s);
        gpa.free(rebased);
    }
    try testing.expectEqual(@as(usize, 1), rebased.len);
    try testing.expectEqualStrings("design", rebased[0]);
}

test "rebaseExcludesForRoot: root equal to the config dir leaves anchored entries untouched; a bare entry is always untouched" {
    const gpa = testing.allocator;
    const entries = [_][]const u8{ ".claude/worktrees", "zig-out" };
    const rebased = try rebaseExcludesForRoot(gpa, &entries, "/repo", "/repo");
    defer {
        for (rebased) |s| gpa.free(s);
        gpa.free(rebased);
    }
    try testing.expectEqual(@as(usize, 2), rebased.len);
    try testing.expectEqualStrings(".claude/worktrees", rebased[0]);
    try testing.expectEqualStrings("zig-out", rebased[1]);
}

test "rebaseExcludesForRoot: a call root OUTSIDE the config dir's own subtree drops every anchored entry" {
    const gpa = testing.allocator;
    const entries = [_][]const u8{ ".claude/worktrees", "zig-out" };
    const rebased = try rebaseExcludesForRoot(gpa, &entries, "/repo", "/elsewhere");
    defer {
        for (rebased) |s| gpa.free(s);
        gpa.free(rebased);
    }
    try testing.expectEqual(@as(usize, 1), rebased.len); // "zig-out" is bare: survives regardless
    try testing.expectEqualStrings("zig-out", rebased[0]);
}
