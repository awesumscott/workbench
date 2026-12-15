// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `scope-check` decision table (`docs/server.md` "Scope and destructive refusals"): which
//! tools are orchestrator-only, the argument-aware main-checkout-write policy, and "an unknown tool
//! name is denied for subagents, passed for the orchestrator". `mcp.parseHookInput`/`mcp.Decision`/
//! `mcp.emitDecision` own the generic hook-input parsing and process-level output contract; this
//! file is workbench's own policy on top of them.
//!
//! **The argument-aware main-checkout policy** reads `.workbench.json`'s
//! `scope.subagent_main_checkout_writes` (`config.loadProjectConfig`) through `Options.policy`. The
//! decision is about where a write can LAND, not the literal root: a call is checked against the
//! main checkout enclosing its root, and an `edt_*` call additionally against the main checkout
//! enclosing each `file` and anything each `glob` could match (`edtTargetsDenial`), since edt's root
//! may be any directory. `configBackedPolicy` returns `.deny` for anything the doc's own "every
//! failure path it can see denies" rule covers -- a `.workbench.json` that fails to parse, not just
//! one that explicitly sets `deny` -- so a malformed config in a fan-out project fails CLOSED rather
//! than silently falling back to the doc's stated default. An absent file (or an absent `scope` key)
//! is the one case that is genuinely `.allow`, matching server.md's stated default. A test passes its
//! own `Options` to exercise both directions without a real `.workbench.json`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const roots = @import("roots");
const config = @import("config");
const edt = @import("edt");
const registry = @import("registry.zig");

pub const Scope = registry.Scope;

pub fn scopeOf(name: []const u8) ?Scope {
    for (registry.scope_table) |e| if (std.mem.eql(u8, e.name, name)) return e.scope;
    return null;
}

/// `edt_*` broadly (docs/server.md: "a subagent's `edt_*`, `git_add`, `git_unstage`, `git_rm`, `git_mv` or
/// `git_commit`") -- every edt tool, not only the write-annotated ones, matching the doc's literal
/// wording rather than narrowing it to the root-locking tools on this file's own judgment.
fn isArgumentAware(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "edt_")) return true;
    const exact = [_][]const u8{ "git_add", "git_unstage", "git_rm", "git_mv", "git_commit", "git_merge", "git_merge_abort", "zig_build" };
    for (exact) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

pub const MainCheckoutPolicy = enum { allow, deny };
pub const PolicyFn = *const fn (arena: Allocator, io: Io, main_top: []const u8) MainCheckoutPolicy;

/// What one `decide` call consults beyond its arguments. Production passes `.{}`; a test passes its
/// own to reach a policy or a limit without a real `.workbench.json` or a huge tree.
pub const Options = struct {
    /// Decides a main checkout's write policy (`main_top` is a work tree top whose `.git` is a
    /// directory). The default reads that tree's `.workbench.json`.
    policy: PolicyFn = configBackedPolicy,
    /// The most directories one glob check walks before denying the call as too broad to verify. The
    /// walk prunes by the pattern itself, so this is reached only by a `**` pattern over a very large
    /// tree; denying there keeps the hook bounded (a hook that overran its own timeout would not
    /// block).
    max_glob_check_dirs: usize = 100_000,
};

/// `.workbench.json`'s `scope.subagent_main_checkout_writes` for the main checkout `main_top`.
/// Absent file (or absent `scope` key) -> `.allow`, server.md's own stated default. A file that
/// exists but fails to parse -> `.deny`: this policy runs on the fail-closed `scope-check` path,
/// where "every failure path it can see denies" (docs/server.md) applies to a config read exactly as
/// it does to an unresolvable root -- an agent cannot make a malformed `.workbench.json` (its own or
/// a sibling lane's) buy back a main-checkout write by breaking the file that would have denied it.
fn configBackedPolicy(arena: Allocator, io: Io, main_top: []const u8) MainCheckoutPolicy {
    const result = config.loadProjectConfig(io, arena, main_top) catch return .deny;
    return switch (result) {
        .invalid => .deny,
        .ok => |c| switch (c.scope.subagent_main_checkout_writes) {
            .allow => .allow,
            .deny => .deny,
        },
    };
}

/// The main checkout `path_abs` lies in, or null: the work tree top enclosing the real path of
/// `path_abs`'s deepest existing ancestor, when that top's `.git` is a directory (a symlink to one
/// included -- an Android repo checkout). Deciding on the ENCLOSING tree, never on
/// `path_abs/.git` alone, is the point (review A4): a root of `<main>/docs` has no `.git` of its own
/// and used to pass as "not a main checkout" while every write under it landed in main. Any error
/// reading a `.git` propagates, so the caller denies rather than treating it as "not main".
fn enclosingMainCheckout(arena: Allocator, io: Io, path_abs: []const u8) !?[]const u8 {
    const real = try roots.resolveRoot(io, arena, path_abs);
    const top = (try config.findWorkTreeTop(io, real)) orelse return null;
    return if ((try roots.dotGitKind(io, top)) == .dir) top else null;
}

fn policyDenial(arena: Allocator, io: Io, opts: Options, tool_name: []const u8, main_top: []const u8) ?[]const u8 {
    if (opts.policy(arena, io, main_top) == .allow) return null;
    return arena.print("{s}: '{s}' is a main checkout, and its .workbench.json denies a subagent writing the main checkout -- use your own worktree as root", .{ tool_name, main_top }) catch
        "denied: main-checkout write policy";
}

/// A deny reason if `path_abs` lies in a main checkout whose policy denies, else null.
fn pathDenial(arena: Allocator, io: Io, opts: Options, tool_name: []const u8, path_abs: []const u8) !?[]const u8 {
    const main_top = (try enclosingMainCheckout(arena, io, path_abs)) orelse return null;
    return policyDenial(arena, io, opts, tool_name, main_top);
}

/// Could a file under the directory at `dir_rel` (relative to the glob's walk base, in the
/// platform's own separators) match the pattern segments `pat`? Conservative: a `**` answers yes for
/// everything beneath it.
fn canMatchUnder(pat: []const []const u8, dir_rel: []const u8) bool {
    var it: edt.edit.SegIter = .{ .rest = dir_rel };
    var i: usize = 0;
    while (it.next()) |seg| : (i += 1) {
        if (i >= pat.len) return false;
        if (std.mem.eql(u8, pat[i], "**")) return true;
        if (!edt.edit.globSegMatch(pat[i], seg)) return false;
    }
    return i < pat.len; // a file needs at least one more segment
}

/// A deny reason if any file `glob` (relative to `root_real`, edt's `*`/`**` syntax) could match lies
/// in a main checkout whose policy denies. The literal leading segments name a base directory, which
/// is checked like a file target; the wildcard remainder is then walked (directories only, pruned by
/// the pattern and by edt's built-in excluded directories, symlinks never followed -- edt's own walk
/// follows none) for a nested main checkout the pattern could reach, so `root="/home/me/src"` with
/// `glob="*/docs/*.md"` is caught as surely as `root="/home/me/src/app"`. The glob and the walker's
/// paths are split by edt's own segment splitter, so a `\`-separated glob on Windows reads exactly
/// as edt reads it. The project's own `edt.exclude` is not applied, so the walk sees a superset of
/// what edt would write.
fn globDenial(arena: Allocator, io: Io, opts: Options, tool_name: []const u8, root_real: []const u8, glob: []const u8) !?[]const u8 {
    var segs: std.ArrayList([]const u8) = .empty;
    var it: edt.edit.SegIter = .{ .rest = glob };
    while (it.next()) |s| try segs.append(arena, s);
    var literal: usize = 0;
    while (literal < segs.items.len and std.mem.findScalar(u8, segs.items[literal], '*') == null) literal += 1;

    var base_parts: std.ArrayList([]const u8) = .empty;
    try base_parts.append(arena, root_real);
    try base_parts.appendSlice(arena, segs.items[0..literal]);
    const base = try Io.Dir.path.resolveAlloc(arena, base_parts.items);
    if (try pathDenial(arena, io, opts, tool_name, base)) |r| return r;
    if (literal == segs.items.len) return null; // no wildcard: the base IS the one target
    // edt prunes a built-in excluded directory at any depth of the walk from root, so a glob whose
    // literal prefix passes through one matches nothing.
    for (segs.items[0..literal]) |s| if (edt.edit.isExcludedDir(s, &.{})) return null;

    const pat = segs.items[literal..];
    const base_real = try roots.resolveRoot(io, arena, base);
    var dir = Io.Dir.openDirAbsolute(io, base_real, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return null, // nothing there for the glob to match
        else => return e,
    };
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    var visited: usize = 0;
    while (try walker.next(io)) |ent| {
        if (ent.kind != .directory) continue;
        if (edt.edit.isExcludedDir(ent.basename, &.{})) continue;
        if (!canMatchUnder(pat, ent.path)) continue;
        visited += 1;
        if (visited > opts.max_glob_check_dirs)
            return try arena.print("{s}: glob '{s}' spans more than {d} directories under '{s}', too many to check against the main-checkout write policy -- narrow root or glob", .{ tool_name, glob, opts.max_glob_check_dirs, base_real });
        const nested_abs = try Io.Dir.path.join(arena, &.{ base_real, ent.path });
        if ((try roots.dotGitKind(io, nested_abs)) == .dir) {
            if (policyDenial(arena, io, opts, tool_name, nested_abs)) |r| return r;
        }
        try walker.enter(io, ent);
    }
    return null;
}

/// A deny reason if any `file` or `glob` an `edt_*` call names -- top level, or inside `edits` --
/// could write a main checkout whose policy denies. Per target, because edt's `root` is "any
/// directory": `root="/"` with `file="home/me/main/CLAUDE.md"` sits in no work tree at the root
/// yet writes main (review A4).
fn edtTargetsDenial(arena: Allocator, io: Io, opts: Options, tool_name: []const u8, root_real: []const u8, tool_input: std.json.Value) !?[]const u8 {
    if (tool_input != .object) return null;
    if (try targetFieldsDenial(arena, io, opts, tool_name, root_real, tool_input.object)) |r| return r;
    if (tool_input.object.get("edits")) |edits| if (edits == .array) for (edits.array.items) |e| {
        if (e != .object) continue;
        if (try targetFieldsDenial(arena, io, opts, tool_name, root_real, e.object)) |r| return r;
    };
    return null;
}

fn targetFieldsDenial(arena: Allocator, io: Io, opts: Options, tool_name: []const u8, root_real: []const u8, obj: std.json.ObjectMap) !?[]const u8 {
    if (obj.get("file")) |f| if (f == .string and f.string.len != 0) {
        const target = try Io.Dir.path.resolveAlloc(arena, &.{ root_real, f.string });
        if (try pathDenial(arena, io, opts, tool_name, target)) |r| return r;
    };
    if (obj.get("glob")) |g| if (g == .string and g.string.len != 0) {
        if (try globDenial(arena, io, opts, tool_name, root_real, g.string)) |r| return r;
    };
    return null;
}

fn rootArgOf(v: std.json.Value) ?[]const u8 {
    if (v != .object) return null;
    const r = v.object.get("root") orelse return null;
    return switch (r) {
        .string => |s| s,
        else => null,
    };
}

/// The prefix Claude Code puts on this server's tools in a PreToolUse hook's `tool_name`
/// (`mcp__<server>__<tool>`); the hook matcher in docs/server.md is `mcp__workbench__.*`.
pub const tool_name_prefix = "mcp__workbench__";

/// The whole scope decision for one call. `agent_id` is the hook input's own: null (the
/// orchestrator) passes untouched, matching `docs/server.md`'s hook contract exactly; any id is a
/// subagent.
pub fn decide(arena: Allocator, io: Io, raw_tool_name: []const u8, tool_input: std.json.Value, agent_id: ?[]const u8, opts: Options) mcp.Decision {
    if (agent_id == null) return .allow;
    // The scope table keys on the bare tool name; a hook delivers the prefixed form.
    const tool_name = if (std.mem.startsWith(u8, raw_tool_name, tool_name_prefix)) raw_tool_name[tool_name_prefix.len..] else raw_tool_name;

    const scope = scopeOf(tool_name) orelse {
        return .{ .deny = arena.print("{s}: unknown tool -- restart the session or /mcp reconnect", .{tool_name}) catch "unknown tool -- restart the session or /mcp reconnect" };
    };
    if (scope == .orchestrator_only) {
        return .{ .deny = arena.print("{s} is orchestrator-only", .{tool_name}) catch "orchestrator-only" };
    }

    if (isArgumentAware(tool_name)) {
        if (rootArgOf(tool_input)) |root| {
            // Every failure path here denies (docs/server.md: "Every failure path it can see
            // denies") -- a root this policy check cannot even resolve is treated the same as one
            // it CAN resolve and finds main, never allowed by default on uncertainty.
            const resolved = roots.resolveRoot(io, arena, root) catch |e| switch (e) {
                error.RelativePath => return .{ .deny = arena.print("{s}: root '{s}' is not an absolute path", .{ tool_name, root }) catch "root is not an absolute path" },
                else => return .{ .deny = arena.print("{s}: root '{s}' could not be resolved", .{ tool_name, root }) catch "root could not be resolved" },
            };
            // The root's own enclosing tree: covers every argument-aware tool, and is the whole
            // check for `git_*`, whose root must be a work tree top and whose paths cannot leave it.
            const root_denial = pathDenial(arena, io, opts, tool_name, resolved) catch |e|
                return .{ .deny = arena.print("{s}: could not check root '{s}' against the main-checkout write policy: {s}", .{ tool_name, root, @errorName(e) }) catch "main-checkout check failed" };
            if (root_denial) |r| return .{ .deny = r };
            if (std.mem.startsWith(u8, tool_name, "edt_")) {
                const target_denial = edtTargetsDenial(arena, io, opts, tool_name, resolved, tool_input) catch |e|
                    return .{ .deny = arena.print("{s}: could not check its file/glob targets against the main-checkout write policy: {s}", .{ tool_name, @errorName(e) }) catch "main-checkout check failed" };
                if (target_denial) |r| return .{ .deny = r };
            }
        }
    }
    return .allow;
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const test_agent: ?[]const u8 = "agent-1";
const ts = @import("test_support");

fn rootInputValue(arena: Allocator, root: []const u8) !std.json.Value {
    const text = try arena.print("{{\"root\":{f}}}", .{std.json.fmt(root, .{})});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "scope: a call without agent_id passes untouched, regardless of tool" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(decide(arena, io, "server_install", .null, null, .{}) == .allow);
    try testing.expect(decide(arena, io, "totally_unknown_tool", .null, null, .{}) == .allow);
}

test "scope: a subagent calling an orchestrator-only tool is denied with a reason; a subagent-callable tool is allowed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const denied = decide(arena, io, "server_install", .null, test_agent, .{});
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.find(u8, denied.deny, "orchestrator-only") != null);

    const allowed = decide(arena, io, "server_info", .null, test_agent, .{});
    try testing.expect(allowed == .allow);
}

test "scope: the prefixed name a PreToolUse hook delivers (mcp__workbench__<tool>) is decided like the bare name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(decide(arena, io, "mcp__workbench__server_info", .null, test_agent, .{}) == .allow);
    const denied = decide(arena, io, "mcp__workbench__server_install", .null, test_agent, .{});
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.find(u8, denied.deny, "orchestrator-only") != null);
    // Another server's prefix is not stripped, so it stays unknown to this table.
    try testing.expect(decide(arena, io, "mcp__other__server_info", .null, test_agent, .{}) == .deny);
}

test "scope: an unknown tool name is denied for a subagent" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const denied = decide(arena, io, "totally_bogus_tool_xyz", .null, test_agent, .{});
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.find(u8, denied.deny, "unknown") != null);
}

test "scope: a subagent git_push is denied (orchestrator-only) while git_commit is allowed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const push_denied = decide(arena, io, "git_push", .null, test_agent, .{});
    try testing.expect(push_denied == .deny);
    try testing.expect(std.mem.find(u8, push_denied.deny, "orchestrator-only") != null);

    try testing.expect(decide(arena, io, "git_commit", .null, test_agent, .{}) == .allow);
}

test "scope: both directions for every row in the scope table" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (registry.scope_table) |entry| {
        // Orchestrator direction: always allowed, regardless of scope class.
        try testing.expect(decide(arena, io, entry.name, .null, null, .{}) == .allow);
        // Subagent direction: allowed iff subagent-callable (no `root` argument here, so the
        // argument-aware add-on never fires -- that direction is its own dedicated test below).
        const d = decide(arena, io, entry.name, .null, test_agent, .{});
        switch (entry.scope) {
            .subagent => try testing.expect(d == .allow),
            .orchestrator_only => try testing.expect(d == .deny),
        }
    }
}

test "scope: the argument-aware main-checkout rule denies a subagent's edt_* write when the seam says deny, and allows by default" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir); // a main checkout: `.git` is a DIRECTORY
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input = try rootInputValue(arena, root);

    // Default policy (allow): the same call is permitted.
    try testing.expect(decide(arena, io, "edt_apply", input, test_agent, .{}) == .allow);

    // A policy that denies, as a `.workbench.json` `deny` setting does.
    const deny_opts: Options = .{ .policy = denyAllPolicy };
    const denied = decide(arena, io, "edt_apply", input, test_agent, deny_opts);
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.find(u8, denied.deny, "main checkout") != null);

    // A linked worktree (its `.git` a FILE), even one nested inside main, is unaffected by the
    // policy even when it denies.
    try tmp.dir.createDir(io, "wt", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: /nonexistent/.git/worktrees/wt\n" });
    const wt = try Io.Dir.path.join(gpa, &.{ root, "wt" });
    defer gpa.free(wt);
    const input2 = try rootInputValue(arena, wt);
    try testing.expect(decide(arena, io, "edt_apply", input2, test_agent, deny_opts) == .allow);
}

test "scope: zig_build is argument-aware: a subagent's root in a main checkout (or a subdirectory of it) is denied by policy, a linked worktree is not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.createDir(io, "wt", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: /nonexistent/.git/worktrees/wt\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny_opts: Options = .{ .policy = denyAllPolicy };

    try expectDeniedMain(decide(arena, io, "zig_build", try rootInputValue(arena, root), test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "zig_build", try rootInputValue(arena, try Io.Dir.path.join(arena, &.{ root, "sub" })), test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "mcp__workbench__zig_build", try rootInputValue(arena, root), test_agent, deny_opts));
    // Paired: the default policy allows, and a linked worktree is never main.
    try testing.expect(decide(arena, io, "zig_build", try rootInputValue(arena, root), test_agent, .{}) == .allow);
    try testing.expect(decide(arena, io, "zig_build", try rootInputValue(arena, try Io.Dir.path.join(arena, &.{ root, "wt" })), test_agent, deny_opts) == .allow);
}

fn denyAllPolicy(a: Allocator, i: Io, r: []const u8) MainCheckoutPolicy {
    _ = a;
    _ = i;
    _ = r;
    return .deny;
}

fn expectDeniedMain(d: mcp.Decision) !void {
    try testing.expect(d == .deny);
    try testing.expect(std.mem.find(u8, d.deny, "main checkout") != null);
}

test "scope: a SUBDIRECTORY of a main checkout is denied as root, for edt_* and git_* alike; a subdirectory of a linked worktree is not (review A4)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, "docs/deep");
    try tmp.dir.createDirPath(io, "wt/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: /nonexistent/.git/worktrees/wt\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny_opts: Options = .{ .policy = denyAllPolicy };

    const docs = try rootInputValue(arena, try arena.print("{s}/docs/deep", .{root}));
    try expectDeniedMain(decide(arena, io, "edt_apply", docs, test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "git_add", docs, test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "git_rm", docs, test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "git_mv", docs, test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "git_merge", docs, test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "git_merge_abort", docs, test_agent, deny_opts));
    // A root that does not exist yet under main still lands in main.
    const missing = try rootInputValue(arena, try arena.print("{s}/not/yet", .{root}));
    try expectDeniedMain(decide(arena, io, "edt_replace", missing, test_agent, deny_opts));

    const wt_src = try rootInputValue(arena, try arena.print("{s}/wt/src", .{root}));
    try testing.expect(decide(arena, io, "edt_apply", wt_src, test_agent, deny_opts) == .allow);
    try testing.expect(decide(arena, io, "git_add", wt_src, test_agent, deny_opts) == .allow);
    try testing.expect(decide(arena, io, "git_rm", wt_src, test_agent, deny_opts) == .allow);
    try testing.expect(decide(arena, io, "git_mv", wt_src, test_agent, deny_opts) == .allow);
    try testing.expect(decide(arena, io, "git_merge", wt_src, test_agent, deny_opts) == .allow);
    for ([_][]const u8{ "git_worktree_add", "git_worktree_remove", "git_branch_create", "git_branch_delete" }) |t|
        try testing.expect(decide(arena, io, t, wt_src, test_agent, deny_opts) == .deny);
}

test "scope: an edt_* file or glob target that lands in a main checkout is denied even when root lies above it (root \"/\" included); targets that stay out are allowed (review A4)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // outer/ is a linked worktree (not main); outer/proj/ is a main checkout nested inside it.
    try tmp.dir.createDirPath(io, "outer/proj/.git");
    try tmp.dir.createDirPath(io, "outer/proj/docs");
    try tmp.dir.createDirPath(io, "outer/notes/sub");
    try tmp.dir.createDirPath(io, "outer/zig-out/buried/.git"); // edt never walks zig-out
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/.git", .data = "gitdir: /nonexistent/.git/worktrees/outer\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/proj/CLAUDE.md", .data = "x" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const outer = try gpa.print("{s}/outer", .{buf[0..n]});
    defer gpa.free(outer);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny_opts: Options = .{ .policy = denyAllPolicy };

    const Case = struct { json: []const u8, denied: bool };
    const cases = comptime [_]Case{
        .{ .json = "{{\"root\":{f},\"file\":\"proj/CLAUDE.md\"}}", .denied = true },
        .{ .json = "{{\"root\":{f},\"file\":\"proj/new-file.md\"}}", .denied = true },
        .{ .json = "{{\"root\":{f},\"glob\":\"proj/docs/*.md\"}}", .denied = true },
        .{ .json = "{{\"root\":{f},\"glob\":\"*/CLAUDE.md\"}}", .denied = true },
        .{ .json = "{{\"root\":{f},\"glob\":\"**/*.md\"}}", .denied = true },
        .{ .json = "{{\"root\":{f},\"edits\":[{{\"file\":\"notes/a.md\",\"count\":1}},{{\"glob\":\"p*/**\",\"count\":1}}]}}", .denied = true },
        .{ .json = "{{\"root\":{f},\"file\":\"notes/a.md\"}}", .denied = false },
        .{ .json = "{{\"root\":{f},\"glob\":\"notes/**/*.md\"}}", .denied = false },
        .{ .json = "{{\"root\":{f},\"glob\":\"*.md\"}}", .denied = false },
        .{ .json = "{{\"root\":{f},\"glob\":\"zig-out/**\"}}", .denied = false },
        .{ .json = "{{\"root\":{f},\"edits\":[{{\"file\":\"notes/a.md\",\"count\":1}},{{\"glob\":\"n*/**\",\"count\":1}}]}}", .denied = false },
    };
    inline for (cases) |c| {
        const text = try arena.print(c.json, .{std.json.fmt(outer, .{})});
        const input = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        const d = decide(arena, io, "edt_apply", input, test_agent, deny_opts);
        if (c.denied) {
            expectDeniedMain(d) catch |e| {
                std.debug.print("expected deny: {s}\n", .{text});
                return e;
            };
        } else if (d != .allow) {
            std.debug.print("expected allow: {s} -> {s}\n", .{ text, d.deny });
            return error.TestUnexpectedResult;
        }
    }

    // The review's own shape: root "/" with a relative file path into the main checkout. "/" names
    // no volume on Windows, so this shape is POSIX-only there.
    if (!ts.is_windows) {
        const from_slash = try arena.print("{{\"root\":\"/\",\"file\":{f}}}", .{std.json.fmt(try std.fmt.allocPrint(arena, "{s}/proj/CLAUDE.md", .{outer[1..]}), .{})});
        try expectDeniedMain(decide(arena, io, "edt_replace", try std.json.parseFromSliceLeaky(std.json.Value, arena, from_slash, .{}), test_agent, deny_opts));
    }
}

test "scope: a glob whose walk exceeds max_glob_check_dirs is denied as too broad rather than left unchecked" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Creating the `.git` file fails with DELETE_PENDING on a `\\wsl.localhost` share (passes on a drive letter).
    try ts.skipIfUnc(io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: /nonexistent/.git/worktrees/x\n" });
    try tmp.dir.createDirPath(io, "a/b/c/d");
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try arena.print("{{\"root\":{f},\"glob\":\"**/*.md\"}}", .{std.json.fmt(buf[0..n], .{})});
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    // Exactly the four directories: still checked, allowed.
    try testing.expect(decide(arena, io, "edt_apply", input, test_agent, .{ .max_glob_check_dirs = 4 }) == .allow);
    const d = decide(arena, io, "edt_apply", input, test_agent, .{ .max_glob_check_dirs = 3 });
    try testing.expect(d == .deny);
    try testing.expect(std.mem.find(u8, d.deny, "narrow root or glob") != null);
}

test "scope: a relative or empty root on an argument-aware call is denied with a reason, never a crash (review NIT)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "main", "", "src/x" }) |r| {
        const d = decide(arena, io, "git_commit", try rootInputValue(arena, r), test_agent, .{});
        try testing.expect(d == .deny);
        try testing.expect(std.mem.find(u8, d.deny, "not an absolute path") != null);
    }
    // Paired: the orchestrator's identical call is untouched.
    try testing.expect(decide(arena, io, "git_commit", try rootInputValue(arena, "main"), null, .{}) == .allow);
}

test "scope: the default (config-backed) policy reads a real .workbench.json -- deny denies git_commit and edt_apply in a main checkout, allow and no-file both permit it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir); // a main checkout
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try rootInputValue(arena, root);

    // No .workbench.json at all: allowed (server.md's stated default).
    try testing.expect(decide(arena, io, "git_commit", input, test_agent, .{}) == .allow);
    try testing.expect(decide(arena, io, "edt_apply", input, test_agent, .{}) == .allow);

    // scope.subagent_main_checkout_writes: "allow" -- explicit, still allowed.
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"scope\":{\"subagent_main_checkout_writes\":\"allow\"}}" });
    try testing.expect(decide(arena, io, "git_commit", input, test_agent, .{}) == .allow);
    try testing.expect(decide(arena, io, "edt_apply", input, test_agent, .{}) == .allow);

    // scope.subagent_main_checkout_writes: "deny" -- denies both edt_* and the argument-aware git_*.
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"scope\":{\"subagent_main_checkout_writes\":\"deny\"}}" });
    const commit_denied = decide(arena, io, "git_commit", input, test_agent, .{});
    try testing.expect(commit_denied == .deny);
    try testing.expect(std.mem.find(u8, commit_denied.deny, "main checkout") != null);
    const apply_denied = decide(arena, io, "edt_apply", input, test_agent, .{});
    try testing.expect(apply_denied == .deny);
    try testing.expect(std.mem.find(u8, apply_denied.deny, "main checkout") != null);

    // A read (not argument-aware) is unaffected either way.
    try testing.expect(decide(arena, io, "git_status", input, test_agent, .{}) == .allow);
}

test "scope: the default policy fails CLOSED (deny) when .workbench.json exists but is malformed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{ not json" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try rootInputValue(arena, root);

    const denied = decide(arena, io, "edt_apply", input, test_agent, .{});
    try testing.expect(denied == .deny);
}

test "scope: a main checkout whose .git is a SYMLINK to a directory is still a main checkout -- denied as root, as an edt file target and as a glob-reached nested main" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // outer/ is a linked worktree; outer/android/ is a main checkout whose `.git` links to a directory.
    try tmp.dir.createDirPath(io, "outer/android/docs");
    try tmp.dir.createDirPath(io, "outer/store/gitdir");
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/.git", .data = "gitdir: /nonexistent/.git/worktrees/outer\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const outer = try Io.Dir.path.join(gpa, &.{ buf[0..n], "outer" });
    defer gpa.free(outer);
    const link = try Io.Dir.path.join(gpa, &.{ outer, "android", ".git" });
    defer gpa.free(link);
    try ts.dirLink(io, "../store/gitdir", link);
    const android = try Io.Dir.path.join(gpa, &.{ outer, "android" });
    defer gpa.free(android);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny_opts: Options = .{ .policy = denyAllPolicy };

    try expectDeniedMain(decide(arena, io, "edt_apply", try rootInputValue(arena, android), test_agent, deny_opts));
    try expectDeniedMain(decide(arena, io, "git_add", try rootInputValue(arena, android), test_agent, deny_opts));
    const file_in = try arena.print("{{\"root\":{f},\"file\":\"android/docs/x.md\"}}", .{std.json.fmt(outer, .{})});
    try expectDeniedMain(decide(arena, io, "edt_apply", try std.json.parseFromSliceLeaky(std.json.Value, arena, file_in, .{}), test_agent, deny_opts));
    const glob_in = try arena.print("{{\"root\":{f},\"glob\":\"*/docs/*.md\"}}", .{std.json.fmt(outer, .{})});
    try expectDeniedMain(decide(arena, io, "edt_apply", try std.json.parseFromSliceLeaky(std.json.Value, arena, glob_in, .{}), test_agent, deny_opts));
}

test "scope: a `\\`-separated glob and a `*x/**` glob over a nested main are denied like their `/` spelling (the Windows walker joins with `\\`)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Creating a `.git` file fails with DELETE_PENDING on a `\\wsl.localhost` share (passes on a drive letter).
    try ts.skipIfUnc(io, tmp.dir);
    try tmp.dir.createDirPath(io, "outer/proj/.git");
    try tmp.dir.createDirPath(io, "outer/proj/docs");
    try tmp.dir.createDirPath(io, "outer/ax/y/.git");
    try tmp.dir.createDirPath(io, "outer/notes/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/.git", .data = "gitdir: /nonexistent/.git/worktrees/outer\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const outer = try Io.Dir.path.join(gpa, &.{ buf[0..n], "outer" });
    defer gpa.free(outer);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny_opts: Options = .{ .policy = denyAllPolicy };

    for ([_]struct { glob: []const u8, denied: bool }{
        .{ .glob = "proj\\docs\\*.md", .denied = true },
        .{ .glob = "proj/docs\\*.md", .denied = true },
        .{ .glob = "*x/**", .denied = true },
        .{ .glob = "*x\\**", .denied = true },
        .{ .glob = "a*\\y\\*.md", .denied = true },
        .{ .glob = "notes\\**\\*.md", .denied = false },
        .{ .glob = "n*\\sub\\*.md", .denied = false },
    }) |c| {
        const text = try arena.print("{{\"root\":{f},\"glob\":{f}}}", .{ std.json.fmt(outer, .{}), std.json.fmt(c.glob, .{}) });
        const d = decide(arena, io, "edt_apply", try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}), test_agent, deny_opts);
        if (c.denied) {
            expectDeniedMain(d) catch |e| {
                std.debug.print("expected deny: {s}\n", .{text});
                return e;
            };
        } else if (d != .allow) {
            std.debug.print("expected allow: {s}\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}
