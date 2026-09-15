// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The one tool registry `serve` reads (`docs/server.md` "One binary, four modes": "ONE tool
//! registry that concatenates each family's `tool_table`"). Registering a new family is ONE line in
//! `tool_table` below and ONE line in `scope_table` -- nothing else changes in `workbench_main.zig`
//! or `scope.zig`.
//!
//! Registered at this branch's HEAD: `edt_tools` (edt_*), `host_tools` (process_list/process_kill/
//! system_status/disk_usage), `wait_tools` (wait), `scratch_tools` (fs_*), `server_tools`
//! (server_info/server_install). Sibling lanes not yet merged at HEAD add their own line here:
//! "launcher" (`exe_tools`, `exe_run`), "config-git" (`git_tools`, `git_*`) -- Enix task 01M2G69M9's
//! own instruction to the orchestrator at merge.

const std = @import("std");
const mcp = @import("mcp");
const edt_tools = @import("edt_tools.zig");
const host_tools = @import("host_tools");
const wait_tools = @import("wait_tools");
const scratch_tools = @import("scratch_tools.zig");
const server_tools = @import("server_tools.zig");

pub const tool_table: []const mcp.Tool(void) =
    &(edt_tools.tool_table ++ host_tools.tool_table ++ wait_tools.tool_table ++ scratch_tools.tool_table ++ server_tools.tool_table);

// ---- the scope table (docs/server.md "Scope and destructive refusals") -------------------------

pub const Scope = enum { subagent, orchestrator_only };
pub const ScopeEntry = struct { name: []const u8, scope: Scope };

/// One row per tool THIS build registers -- see `scope.zig`'s own doc comment for why a
/// not-yet-merged sibling family's tools (`git_*`, `exe_run`) are deliberately absent rather than
/// forward-declared, and what that means for `scope-check` today.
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
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "registry: tool_table is the concatenation of every registered family, with no duplicate names" {
    try testing.expectEqual(edt_tools.tool_table.len + host_tools.tool_table.len + wait_tools.tool_table.len + scratch_tools.tool_table.len + server_tools.tool_table.len, tool_table.len);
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
