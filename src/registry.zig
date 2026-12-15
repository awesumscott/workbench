// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The one tool registry `serve` reads (`docs/server.md` "One binary, four modes": "ONE tool
//! registry that concatenates each family's `tool_table`"). Registering a new family is ONE line in
//! `tool_table` below and ONE line in `scope_table` -- nothing else changes in `workbench_main.zig`
//! or `scope.zig`.
//!
//! Registered at this branch's HEAD: `edt_tools` (edt_*), `host_tools` (process_list/process_kill/
//! system_status/disk_usage), `wait_tools` (wait), `scratch_tools` (fs_*), `server_tools`
//! (server_info/server_install), `git_tools` (git_*, Enix 01M2G69M9's "config-git" lane),
//! `exe_tools` (exe_run, Enix 01M2G69M9's "launcher" lane) and `bin_inspect_tools` (bin_inspect,
//! `01M31E24F`) -- typed ELF inspection through objdump/nm/readelf/addr2line, never a generic runner --
//! and `zig_tools` (zig_build, `01M9BAFFT`): `zig build` by step names and -D options only.

const std = @import("std");
const mcp = @import("mcp");
const Ctx = @import("ctx").Ctx;
const edt_tools = @import("edt_tools.zig");
const host_tools = @import("host_tools");
const wait_tools = @import("wait_tools");
const scratch_tools = @import("scratch_tools.zig");
const server_tools = @import("server_tools.zig");
const git_tools = @import("git_tools");
const exe_tools = @import("exe_tools");
const bin_inspect_tools = @import("bin_inspect_tools.zig");
const zig_tools = @import("zig_tools.zig");

pub const tool_table: []const mcp.Tool(Ctx) =
    &(edt_tools.tool_table ++ host_tools.tool_table ++ wait_tools.tool_table ++ scratch_tools.tool_table ++ server_tools.tool_table ++ git_tools.tool_table ++ exe_tools.tool_table ++ bin_inspect_tools.tool_table ++ zig_tools.tool_table);

// ---- the scope table (docs/server.md "Scope and destructive refusals") -------------------------

pub const Scope = enum { subagent, orchestrator_only };
pub const ScopeEntry = struct { name: []const u8, scope: Scope };

/// One row per tool THIS build registers, exactly matching `docs/server.md`'s "Scope and
/// destructive refusals" table.
pub const scope_table = [_]ScopeEntry{
    .{ .name = "edt_apply", .scope = .subagent },
    .{ .name = "edt_replace", .scope = .subagent },
    .{ .name = "edt_regex", .scope = .subagent },
    .{ .name = "edt_replace_between", .scope = .subagent },
    .{ .name = "edt_append", .scope = .subagent },
    .{ .name = "edt_conflict_list", .scope = .subagent },
    .{ .name = "edt_conflict_resolve", .scope = .subagent },
    .{ .name = "process_list", .scope = .subagent },
    .{ .name = "process_kill", .scope = .orchestrator_only },
    .{ .name = "system_status", .scope = .subagent },
    .{ .name = "disk_usage", .scope = .subagent },
    .{ .name = "wait", .scope = .subagent },
    .{ .name = "fs_mkdir", .scope = .subagent },
    .{ .name = "fs_rm", .scope = .subagent },
    .{ .name = "fs_cp", .scope = .subagent },
    .{ .name = "fs_mv", .scope = .subagent },
    .{ .name = "server_info", .scope = .subagent },
    .{ .name = "server_install", .scope = .orchestrator_only },
    .{ .name = "git_status", .scope = .subagent },
    .{ .name = "git_log", .scope = .subagent },
    .{ .name = "git_blame", .scope = .subagent },
    .{ .name = "git_diff", .scope = .subagent },
    .{ .name = "git_show", .scope = .subagent },
    .{ .name = "git_rev_parse", .scope = .subagent },
    .{ .name = "git_branch_list", .scope = .subagent },
    .{ .name = "git_worktree_list", .scope = .subagent },
    .{ .name = "git_merge_base", .scope = .subagent },
    .{ .name = "git_add", .scope = .subagent },
    .{ .name = "git_unstage", .scope = .subagent },
    .{ .name = "git_rm", .scope = .subagent },
    .{ .name = "git_mv", .scope = .subagent },
    .{ .name = "git_commit", .scope = .subagent },
    .{ .name = "git_merge", .scope = .subagent },
    .{ .name = "git_merge_abort", .scope = .subagent },
    .{ .name = "git_worktree_add", .scope = .orchestrator_only },
    .{ .name = "git_worktree_remove", .scope = .orchestrator_only },
    .{ .name = "git_branch_create", .scope = .orchestrator_only },
    .{ .name = "git_branch_delete", .scope = .orchestrator_only },
    .{ .name = "git_fetch", .scope = .subagent },
    .{ .name = "git_push", .scope = .orchestrator_only },
    .{ .name = "exe_run", .scope = .subagent },
    .{ .name = "bin_inspect", .scope = .subagent },
    .{ .name = "zig_build", .scope = .subagent },
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "registry: tool_table is the concatenation of every registered family, with no duplicate names" {
    try testing.expectEqual(edt_tools.tool_table.len + host_tools.tool_table.len + wait_tools.tool_table.len + scratch_tools.tool_table.len + server_tools.tool_table.len + git_tools.tool_table.len + exe_tools.tool_table.len + bin_inspect_tools.tool_table.len + zig_tools.tool_table.len, tool_table.len);
    for (tool_table, 0..) |t, i| {
        for (tool_table[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, t.name, other.name));
    }
}

test "registry: scope_table names exactly the tools in tool_table -- no orphan, no gap" {
    try testing.expectEqual(tool_table.len, scope_table.len);
    for (tool_table) |t| {
        var found = false;
        for (scope_table) |e| if (std.mem.eql(u8, e.name, t.name)) {
            found = true;
        };
        if (!found) {
            std.debug.print("tool '{s}' has no scope_table entry\n", .{t.name});
            return error.MissingScopeEntry;
        }
    }
    for (scope_table) |e| {
        var found = false;
        for (tool_table) |t| if (std.mem.eql(u8, e.name, t.name)) {
            found = true;
        };
        if (!found) {
            std.debug.print("scope_table entry '{s}' names no registered tool\n", .{e.name});
            return error.OrphanScopeEntry;
        }
    }
}

fn hasToolNamed(name: []const u8) bool {
    for (tool_table) |t| if (std.mem.eql(u8, t.name, name)) return true;
    return false;
}

test "registry: every git_* tool from docs/server.md's git tables is registered" {
    for ([_][]const u8{
        "git_status",      "git_log",          "git_blame",           "git_diff",          "git_show",
        "git_rev_parse",   "git_branch_list",  "git_worktree_list",   "git_merge_base",    "git_add",
        "git_unstage",     "git_rm",           "git_mv",              "git_commit",        "git_merge",
        "git_merge_abort", "git_worktree_add", "git_worktree_remove", "git_branch_create", "git_branch_delete",
        "git_fetch",       "git_push",
    }) |name| try testing.expect(hasToolNamed(name));
}

test "registry: a lock = .root tool's schema requires a string `root`, so the loop's per-root lock can never silently not apply" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var locked: usize = 0;
    for (tool_table) |t| {
        if (t.annotations.lock != .root) continue;
        locked += 1;
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, t.schema, .{});
        const root = schema.object.get("properties").?.object.get("root") orelse {
            std.debug.print("tool '{s}' locks on root but its schema has no `root` property\n", .{t.name});
            return error.LockWithoutRoot;
        };
        try testing.expectEqualStrings("string", root.object.get("type").?.string);
        var required = false;
        for (schema.object.get("required").?.array.items) |r| {
            if (std.mem.eql(u8, r.string, "root")) required = true;
        }
        if (!required) {
            std.debug.print("tool '{s}' locks on root but `root` is not required\n", .{t.name});
            return error.LockWithoutRequiredRoot;
        }
    }
    try testing.expect(locked != 0);
}

test "registry: server_install and git_push run to completion with no lock, and so does every root-locked tool" {
    var seen: usize = 0;
    for (tool_table) |t| {
        const is_named = std.mem.eql(u8, t.name, "server_install") or std.mem.eql(u8, t.name, "git_push");
        if (is_named) {
            seen += 1;
            try testing.expectEqual(mcp.Annotations.Locking.none, t.annotations.lock);
        }
        if (is_named or t.annotations.lock == .root) {
            if (t.annotations.cancel != .runs_to_completion) {
                std.debug.print("tool '{s}' must run to completion: a cancel would drop the only report of its effect\n", .{t.name});
                return error.CancelableMutation;
            }
        }
    }
    try testing.expectEqual(@as(usize, 2), seen);
}

test "registry: exe_run is registered" {
    try testing.expect(hasToolNamed("exe_run"));
}

test "registry: bin_inspect is registered" {
    try testing.expect(hasToolNamed("bin_inspect"));
}

test "registry: zig_build is registered, subagent-callable, and serialized by its own file lock, not the loop's" {
    try testing.expect(hasToolNamed("zig_build"));
    for (tool_table) |t| if (std.mem.eql(u8, t.name, "zig_build")) {
        try testing.expectEqual(mcp.Annotations.Locking.none, t.annotations.lock);
        try testing.expect(!t.annotations.read_only);
    };
}

test "registry: git_push and the repository-shaping git verbs are orchestrator-only while every other git_* tool (including git_commit and git_merge) is subagent-callable" {
    const orchestrator = [_][]const u8{ "git_push", "git_worktree_add", "git_worktree_remove", "git_branch_create", "git_branch_delete" };
    for (scope_table) |e| {
        var is_orch = false;
        for (orchestrator) |n| if (std.mem.eql(u8, e.name, n)) {
            is_orch = true;
        };
        if (is_orch) {
            try testing.expectEqual(Scope.orchestrator_only, e.scope);
        } else if (std.mem.startsWith(u8, e.name, "git_")) {
            try testing.expectEqual(Scope.subagent, e.scope);
        }
    }
}

fn callRegistered(gpa: std.mem.Allocator, arena: std.mem.Allocator, name: []const u8, json: []const u8) !struct { text: []const u8, is_error: bool } {
    for (tool_table) |t| {
        if (!std.mem.eql(u8, t.name, name)) continue;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var cancel: mcp.Cancel = .{};
        const is_err = try t.call(.{}, gpa, testing.io, arena, v, &out, &cancel);
        return .{ .text = try arena.dupe(u8, out.items), .is_error = is_err };
    }
    return error.NoSuchTool;
}

test "registry: a conflicting git_merge is resolved with edt_conflict_resolve and landed by git_commit as a two-parent merge (through the real tool table)" {
    const ts = @import("test_support");
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try ts.GitTestRepo.init(io);
    defer repo.deinit();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try repo.tmp.dir.realPath(io, &buf)]);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "base\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "c.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "c base" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "-c", "feat" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "feat\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "feat c" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "main" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "main\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "main c" });

    const merge_args = try arena.print("{{\"root\":{f},\"branch\":\"feat\",\"message\":\"merge feat\"}}", .{std.json.fmt(root, .{})});
    const merged = try callRegistered(gpa, arena, "git_merge", merge_args);
    try testing.expect(!merged.is_error);
    try testing.expect(std.mem.find(u8, merged.text, "\"conflicts\":[\"c.txt\"]") != null);

    const resolve_args = try arena.print("{{\"root\":{f},\"file\":\"c.txt\",\"hunk\":0,\"keep\":\"incoming\"}}", .{std.json.fmt(root, .{})});
    const resolved = try callRegistered(gpa, arena, "edt_conflict_resolve", resolve_args);
    try testing.expect(!resolved.is_error);
    const commit_args = try arena.print("{{\"root\":{f},\"message\":\"merge feat\",\"paths\":[\"c.txt\"]}}", .{std.json.fmt(root, .{})});
    const committed = try callRegistered(gpa, arena, "git_commit", commit_args);
    try testing.expect(!committed.is_error);

    const content = try repo.tmp.dir.readFileAlloc(io, "c.txt", arena, .limited(100));
    try testing.expectEqualStrings("feat\n", content);
    // Two parents: HEAD^2 resolves.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "rev-parse", "--verify", "-q", "HEAD^2" });
}

test {
    _ = @import("tool_facts.zig");
}
