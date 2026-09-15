// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `scope-check` decision table (`docs/server.md` "Scope and destructive refusals"): which
//! tools are orchestrator-only, the argument-aware main-checkout-write policy, and "an unknown tool
//! name is denied for subagents, passed for the orchestrator". `mcp.parseHookInput`/`mcp.Decision`/
//! `mcp.emitDecision` own the generic hook-input parsing and process-level output contract; this
//! file is workbench's own policy on top of them.
//!
//! **The argument-aware main-checkout policy** reads `.workbench.json`'s
//! `scope.subagent_main_checkout_writes` (Enix 01M2G69M9's "config-git" lane, `config.zig`) via the
//! `main_checkout_write_policy` seam below: `configBackedPolicy` walks up from the resolved root to
//! its enclosing work tree top (`config.findWorkTreeTop`), reads that tree's `.workbench.json`
//! (`config.loadProjectConfig`), and returns `.deny` for anything the doc's own "every failure path
//! it can see denies" rule covers -- a `.workbench.json` that fails to parse, not just one that
//! explicitly sets `deny` -- so a malformed config in a fan-out project fails CLOSED rather than
//! silently falling back to the doc's stated default. An absent file (or an absent `scope` key) is
//! the one case that is genuinely `.allow`, matching server.md's stated default. The seam stays
//! overridable for tests (this file's own tests use that to exercise both directions without a real
//! filesystem walk for the default-policy tests).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const roots = @import("roots");
const config = @import("config");
const registry = @import("registry.zig");

pub const Scope = registry.Scope;

pub fn scopeOf(name: []const u8) ?Scope {
    for (registry.scope_table) |e| if (std.mem.eql(u8, e.name, name)) return e.scope;
    return null;
}

/// `edt_*` broadly (docs/server.md: "a subagent's `edt_*`, `git_add`, `git_unstage` or
/// `git_commit`") -- every edt tool, not only the write-annotated ones, matching the doc's literal
/// wording rather than narrowing it to `is_write` tools on this file's own judgment.
fn isArgumentAware(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "edt_")) return true;
    const exact = [_][]const u8{ "git_add", "git_unstage", "git_commit" };
    for (exact) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

pub const MainCheckoutPolicy = enum { allow, deny };
pub const PolicyFn = *const fn (arena: Allocator, io: Io, root_real: []const u8) MainCheckoutPolicy;

/// `.workbench.json`'s `scope.subagent_main_checkout_writes`, discovered from `root_real`'s
/// enclosing work tree top (`config.findWorkTreeTop`) exactly as `config.loadProjectConfig`'s own
/// doc comment specifies. Absent file (or absent `scope` key) -> `.allow`, server.md's own stated
/// default. A file that exists but fails to parse -> `.deny`: this policy runs on the fail-closed
/// `scope-check` path, where "every failure path it can see denies" (docs/server.md) applies to a
/// config read exactly as it does to an unresolvable root -- an agent cannot make a malformed
/// `.workbench.json` (its own or a sibling lane's) buy back a main-checkout write by breaking the
/// file that would have denied it.
fn configBackedPolicy(arena: Allocator, io: Io, root_real: []const u8) MainCheckoutPolicy {
    const tree_top = (config.findWorkTreeTop(io, arena, root_real) catch return .deny) orelse root_real;
    const result = config.loadProjectConfig(io, arena, tree_top) catch return .deny;
    return switch (result) {
        .invalid => .deny,
        .ok => |c| switch (c.scope.subagent_main_checkout_writes) {
            .allow => .allow,
            .deny => .deny,
        },
    };
}

/// The seam: overridable in tests so they can exercise both directions without a real `.git` +
/// `.workbench.json` fixture on disk for every case (the real-fixture path is covered by this
/// file's own "reads a real .workbench.json" test below).
pub var main_checkout_write_policy: PolicyFn = configBackedPolicy;

fn isMainCheckout(io: Io, resolved_root: []const u8) bool {
    const dotgit = std.fs.path.join(std.heap.page_allocator, &.{ resolved_root, ".git" }) catch return false;
    defer std.heap.page_allocator.free(dotgit);
    const st = Io.Dir.cwd().statFile(io, dotgit, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .directory;
}

fn rootArgOf(v: std.json.Value) ?[]const u8 {
    if (v != .object) return null;
    const r = v.object.get("root") orelse return null;
    return switch (r) {
        .string => |s| s,
        else => null,
    };
}

/// The whole scope decision for one call. `is_subagent` is `agent_id != null` -- a call WITHOUT an
/// agent_id (the orchestrator) passes untouched, matching `docs/server.md`'s hook contract exactly.
/// The prefix Claude Code puts on this server's tools in a PreToolUse hook's `tool_name`
/// (`mcp__<server>__<tool>`); the hook matcher in docs/server.md is `mcp__workbench__.*`.
pub const tool_name_prefix = "mcp__workbench__";

pub fn decide(arena: Allocator, io: Io, raw_tool_name: []const u8, tool_input: std.json.Value, is_subagent: bool) mcp.Decision {
    if (!is_subagent) return .allow;
    // The scope table keys on the bare tool name; a hook delivers the prefixed form.
    const tool_name = if (std.mem.startsWith(u8, raw_tool_name, tool_name_prefix)) raw_tool_name[tool_name_prefix.len..] else raw_tool_name;

    const scope = scopeOf(tool_name) orelse {
        return .{ .deny = std.fmt.allocPrint(arena, "{s}: unknown tool -- restart the session or /mcp reconnect", .{tool_name}) catch "unknown tool -- restart the session or /mcp reconnect" };
    };
    if (scope == .orchestrator_only) {
        return .{ .deny = std.fmt.allocPrint(arena, "{s} is orchestrator-only", .{tool_name}) catch "orchestrator-only" };
    }

    if (isArgumentAware(tool_name)) {
        if (rootArgOf(tool_input)) |root| {
            // Every failure path here denies (docs/server.md: "Every failure path it can see
            // denies") -- a root this policy check cannot even resolve is treated the same as one
            // it CAN resolve and finds main, never allowed by default on uncertainty.
            const resolved = roots.resolveRoot(io, arena, root) catch
                return .{ .deny = std.fmt.allocPrint(arena, "{s}: root '{s}' could not be resolved", .{ tool_name, root }) catch "root could not be resolved" };
            if (isMainCheckout(io, resolved)) {
                if (main_checkout_write_policy(arena, io, resolved) == .deny) {
                    return .{ .deny = std.fmt.allocPrint(arena, "{s}: this project's .workbench.json denies a subagent writing the main checkout", .{tool_name}) catch "denied: main-checkout write policy" };
                }
            }
        }
    }
    return .allow;
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn rootInputValue(arena: Allocator, root: []const u8) !std.json.Value {
    const text = try std.fmt.allocPrint(arena, "{{\"root\":\"{s}\"}}", .{root});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "scope: a call without agent_id passes untouched, regardless of tool" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(decide(arena, io, "server_install", .null, false) == .allow);
    try testing.expect(decide(arena, io, "totally_unknown_tool", .null, false) == .allow);
}

test "scope: a subagent calling an orchestrator-only tool is denied with a reason; a subagent-callable tool is allowed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const denied = decide(arena, io, "server_install", .null, true);
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.indexOf(u8, denied.deny, "orchestrator-only") != null);

    const allowed = decide(arena, io, "server_info", .null, true);
    try testing.expect(allowed == .allow);
}

test "scope: the prefixed name a PreToolUse hook delivers (mcp__workbench__<tool>) is decided like the bare name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(decide(arena, io, "mcp__workbench__server_info", .null, true) == .allow);
    const denied = decide(arena, io, "mcp__workbench__server_install", .null, true);
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.indexOf(u8, denied.deny, "orchestrator-only") != null);
    // Another server's prefix is not stripped, so it stays unknown to this table.
    try testing.expect(decide(arena, io, "mcp__other__server_info", .null, true) == .deny);
}

test "scope: an unknown tool name is denied for a subagent" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const denied = decide(arena, io, "totally_bogus_tool_xyz", .null, true);
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.indexOf(u8, denied.deny, "unknown") != null);
}

test "scope: a subagent git_push is denied (orchestrator-only) while git_commit is allowed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const push_denied = decide(arena, io, "git_push", .null, true);
    try testing.expect(push_denied == .deny);
    try testing.expect(std.mem.indexOf(u8, push_denied.deny, "orchestrator-only") != null);

    try testing.expect(decide(arena, io, "git_commit", .null, true) == .allow);
}

test "scope: both directions for every row in the scope table" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (registry.scope_table) |entry| {
        // Orchestrator direction: always allowed, regardless of scope class.
        try testing.expect(decide(arena, io, entry.name, .null, false) == .allow);
        // Subagent direction: allowed iff subagent-callable (no `root` argument here, so the
        // argument-aware add-on never fires -- that direction is its own dedicated test below).
        const d = decide(arena, io, entry.name, .null, true);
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
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input = try rootInputValue(arena, root);

    // Default policy (allow): the same call is permitted.
    try testing.expect(decide(arena, io, "edt_apply", input, true) == .allow);

    // Override the seam to deny, exactly as a future `.workbench.json`'s `deny` setting would.
    const saved = main_checkout_write_policy;
    defer main_checkout_write_policy = saved;
    main_checkout_write_policy = struct {
        fn f(a: Allocator, i: Io, r: []const u8) MainCheckoutPolicy {
            _ = a;
            _ = i;
            _ = r;
            return .deny;
        }
    }.f;
    const denied = decide(arena, io, "edt_apply", input, true);
    try testing.expect(denied == .deny);
    try testing.expect(std.mem.indexOf(u8, denied.deny, "main checkout") != null);

    // A worktree (not the main checkout) is unaffected by the policy even when it denies.
    try tmp.dir.createDir(io, "wt", .default_dir);
    const wt = try std.fs.path.join(gpa, &.{ root, "wt" });
    defer gpa.free(wt);
    const input2 = try rootInputValue(arena, wt);
    try testing.expect(decide(arena, io, "edt_apply", input2, true) == .allow);
}

test "scope: the default (config-backed) policy reads a real .workbench.json -- deny denies git_commit and edt_apply in a main checkout, allow and no-file both permit it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir); // a main checkout
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try rootInputValue(arena, root);

    // No .workbench.json at all: allowed (server.md's stated default).
    try testing.expect(decide(arena, io, "git_commit", input, true) == .allow);
    try testing.expect(decide(arena, io, "edt_apply", input, true) == .allow);

    // scope.subagent_main_checkout_writes: "allow" -- explicit, still allowed.
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"scope\":{\"subagent_main_checkout_writes\":\"allow\"}}" });
    try testing.expect(decide(arena, io, "git_commit", input, true) == .allow);
    try testing.expect(decide(arena, io, "edt_apply", input, true) == .allow);

    // scope.subagent_main_checkout_writes: "deny" -- denies both edt_* and the argument-aware git_*.
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"scope\":{\"subagent_main_checkout_writes\":\"deny\"}}" });
    const commit_denied = decide(arena, io, "git_commit", input, true);
    try testing.expect(commit_denied == .deny);
    try testing.expect(std.mem.indexOf(u8, commit_denied.deny, "main checkout") != null);
    const apply_denied = decide(arena, io, "edt_apply", input, true);
    try testing.expect(apply_denied == .deny);
    try testing.expect(std.mem.indexOf(u8, apply_denied.deny, "main checkout") != null);

    // A read (not argument-aware) is unaffected either way.
    try testing.expect(decide(arena, io, "git_status", input, true) == .allow);
}

test "scope: the default policy fails CLOSED (deny) when .workbench.json exists but is malformed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{ not json" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = try rootInputValue(arena, root);

    const denied = decide(arena, io, "edt_apply", input, true);
    try testing.expect(denied == .deny);
}
