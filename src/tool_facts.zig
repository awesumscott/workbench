// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Parity between docs/server.md's "Per-tool facts" table and the code (test-only; `registry.zig`
//! pulls it into the test build). For every entry of `registry.tool_table` the table must carry one
//! row whose read-only / cancel / lock cells equal the tool's `mcp.Annotations` and whose limits are
//! exactly the constants listed in `limits` below. A limit is never typed twice: the number the test
//! expects is the constant the handler enforces, so changing a constant without the doc (or the doc
//! without the constant) fails here and nowhere else.

const std = @import("std");
const mcp = @import("mcp");
const proc = @import("proc");
const platform = @import("platform");
const install = @import("install");
const host_tools = @import("host_tools");
const wait_tools = @import("wait_tools");
const git_tools = @import("git_tools");
const exe_tools = @import("exe_tools");
const bin_inspect_tools = @import("bin_inspect_tools.zig");
const zig_tools = @import("zig_tools.zig");
const edt = @import("edt");
const registry = @import("registry.zig");

const server_md = @embedFile("server_md");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const heading = "#### Per-tool facts";
const server_heading = "#### Server facts";

const Limit = struct { tool: []const u8, key: []const u8, value: u64 };

fn secs(s: f64) u64 {
    return @intFromFloat(s);
}

/// Every limit the doc table must state, one entry per (tool, key). A tool with no entry states `-`.
const limits = blk: {
    var list: []const Limit = &.{
        .{ .tool = "process_list", .key = "argv_bytes", .value = proc.max_cmdline_bytes },
        .{ .tool = "process_kill", .key = "grace_s", .value = secs(host_tools.max_grace_s) },
        .{ .tool = "disk_usage", .key = "depth", .value = host_tools.max_disk_usage_list_depth },
        .{ .tool = "disk_usage", .key = "walk_depth", .value = host_tools.max_disk_usage_walk_depth },
        .{ .tool = "disk_usage", .key = "walk_s", .value = @intCast(host_tools.max_disk_usage_s) },
        .{ .tool = "process_kill", .key = "matches", .value = platform.max_wait_handles },
        .{ .tool = "server_install", .key = "build_s", .value = @intCast(install.default_build_timeout_s) },
        .{ .tool = "server_install", .key = "stderr_tail", .value = install.build_stderr_tail_bytes },
        .{ .tool = "exe_run", .key = "settle_s", .value = @intCast(@divExact(exe_tools.settle_budget_ms, std.time.ms_per_s)) },
        .{ .tool = "wait", .key = "timeout_s", .value = secs(proc.max_timeout_s) },
        .{ .tool = "wait", .key = "any_of_members", .value = wait_tools.max_any_of_members },
        .{ .tool = "wait", .key = "line_bytes", .value = wait_tools.max_line_bytes },
        .{ .tool = "exe_run", .key = "timeout_s", .value = secs(proc.max_timeout_s) },
        .{ .tool = "exe_run", .key = "stdout_max_bytes_default", .value = exe_tools.default_stdout_max_bytes },
        .{ .tool = "bin_inspect", .key = "timeout_s", .value = secs(proc.max_timeout_s) },
        .{ .tool = "bin_inspect", .key = "max_bytes_default", .value = bin_inspect_tools.default_max_bytes },
        .{ .tool = "bin_inspect", .key = "max_bytes", .value = bin_inspect_tools.max_max_bytes },
        .{ .tool = "bin_inspect", .key = "addresses", .value = bin_inspect_tools.max_addresses },
        .{ .tool = "git_blame", .key = "blame_lines", .value = git_tools.max_blame_lines },
        .{ .tool = "zig_build", .key = "timeout_s", .value = secs(proc.max_timeout_s) },
        .{ .tool = "zig_build", .key = "log_tail", .value = zig_tools.log_tail_bytes },
        .{ .tool = "zig_build", .key = "errors", .value = zig_tools.max_errors },
        .{ .tool = "zig_build", .key = "capture", .value = zig_tools.capture_bytes },
    };
    // Every edt write tool lists at most `edt.edit.max_sites` sites per outcome.
    for ([_][]const u8{ "edt_apply", "edt_replace", "edt_regex", "edt_replace_between" }) |name| {
        list = list ++ [_]Limit{.{ .tool = name, .key = "sites", .value = edt.edit.max_sites }};
    }
    // Every git tool is bounded per invocation; `git_commit` runs hooks, so it has its own bound.
    for (registry.tool_table) |t| {
        if (!std.mem.startsWith(u8, t.name, "git_")) continue;
        const bound = if (std.mem.eql(u8, t.name, "git_commit") or std.mem.eql(u8, t.name, "git_merge") or std.mem.eql(u8, t.name, "git_worktree_add") or std.mem.eql(u8, t.name, "git_worktree_remove")) git_tools.commit_timeout_s else git_tools.default_timeout_s;
        list = list ++ [_]Limit{.{ .tool = t.name, .key = "bound_s", .value = secs(bound) }};
    }
    break :blk list;
};

/// The loop-wide limits the doc's "Server facts" table must state, exactly.
const server_limits = [_]struct { key: []const u8, value: u64 }{
    .{ .key = "request_bytes", .value = mcp.max_request_bytes },
    .{ .key = "echo_bytes", .value = mcp.describe_max_bytes },
    .{ .key = "cancel_check_ms", .value = @intCast(proc.cancel_check_ms) },
};

const Mismatch = error{ FactsMismatch, FactsSectionMissing };

var quiet = false;

fn mismatch(comptime fmt: []const u8, args: anytype) Mismatch {
    if (!quiet) std.debug.print("docs/server.md per-tool facts: " ++ fmt ++ "\n", args);
    return error.FactsMismatch;
}

/// `900`, `1MiB`, `64MiB`, `4KiB`, `100ms` (milliseconds are the unit, so the suffix only documents it).
fn parseValue(s: []const u8) ?u64 {
    const units = [_]struct { suffix: []const u8, mul: u64 }{ .{ .suffix = "MiB", .mul = 1 << 20 }, .{ .suffix = "KiB", .mul = 1 << 10 }, .{ .suffix = "ms", .mul = 1 } };
    for (units) |u| {
        if (std.mem.endsWith(u8, s, u.suffix)) {
            const n = std.fmt.parseInt(u64, s[0 .. s.len - u.suffix.len], 10) catch return null;
            return n * u.mul;
        }
    }
    return std.fmt.parseInt(u64, s, 10) catch null;
}

fn unquote(cell: []const u8) []const u8 {
    const t = std.mem.trim(u8, cell, " \t\r");
    if (t.len >= 2 and t[0] == '`' and t[t.len - 1] == '`') return t[1 .. t.len - 1];
    return t;
}

fn sectionOf(doc: []const u8, head: []const u8) Mismatch![]const u8 {
    const start = std.mem.find(u8, doc, head) orelse return error.FactsSectionMissing;
    const rest = doc[start + head.len ..];
    const end = std.mem.find(u8, rest, "\n#") orelse rest.len;
    return rest[0..end];
}

fn checkServerFacts(doc: []const u8) Mismatch!void {
    const section = try sectionOf(doc, server_heading);
    var seen: [server_limits.len]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, section, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "| `")) continue;
        var it = std.mem.splitScalar(u8, line[1..], '|');
        const key = unquote(it.next() orelse return mismatch("a server row has no key", .{}));
        const raw_value = std.mem.trim(u8, it.next() orelse return mismatch("server row `{s}` has no value", .{key}), " ");
        const value = parseValue(raw_value) orelse return mismatch("server row `{s}` has no numeric value", .{key});
        const idx = for (server_limits, 0..) |l, i| {
            if (std.mem.eql(u8, l.key, key)) break i;
        } else return mismatch("server row `{s}` is not a limit the code has", .{key});
        if (seen[idx]) return mismatch("server row `{s}` appears twice", .{key});
        seen[idx] = true;
        if (server_limits[idx].value != value) return mismatch("server limit {s}: doc says {d}, the code says {d}", .{ key, value, server_limits[idx].value });
    }
    for (server_limits, seen) |l, s| {
        if (!s) return mismatch("server limit `{s}` has no row", .{l.key});
    }
}

/// Checks `doc` against the registry; `error.FactsMismatch` on any disagreement.
pub fn checkFactsParity(doc: []const u8) Mismatch!void {
    try checkServerFacts(doc);
    const section = try sectionOf(doc, heading);
    var seen: [registry.tool_table.len]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, section, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "| `")) continue;
        var cells: [5][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line[1..], '|');
        for (&cells) |*c| c.* = it.next() orelse return mismatch("a row has fewer than 5 cells: {s}", .{line});
        const name = unquote(cells[0]);
        const idx = for (registry.tool_table, 0..) |t, i| {
            if (std.mem.eql(u8, t.name, name)) break i;
        } else return mismatch("row `{s}` names no registered tool", .{name});
        if (seen[idx]) return mismatch("`{s}` has two rows", .{name});
        seen[idx] = true;
        const ann = registry.tool_table[idx].annotations;

        const ro = std.mem.trim(u8, cells[1], " ");
        if (!std.mem.eql(u8, ro, if (ann.read_only) "yes" else "no")) return mismatch("`{s}` read-only cell `{s}` disagrees with the tool", .{ name, ro });
        const cancel = std.mem.trim(u8, cells[2], " ");
        if (!std.mem.eql(u8, cancel, @tagName(ann.cancel))) return mismatch("`{s}` cancel cell `{s}` disagrees with the tool ({s})", .{ name, cancel, @tagName(ann.cancel) });
        const lock = std.mem.trim(u8, cells[3], " ");
        if (!std.mem.eql(u8, lock, @tagName(ann.lock))) return mismatch("`{s}` lock cell `{s}` disagrees with the tool ({s})", .{ name, lock, @tagName(ann.lock) });

        // Limits: exactly the expected set, each value equal.
        var expected: usize = 0;
        for (limits) |l| {
            if (std.mem.eql(u8, l.tool, name)) expected += 1;
        }
        var stated: usize = 0;
        const lim_cell = std.mem.trim(u8, cells[4], " ");
        if (!std.mem.eql(u8, lim_cell, "-")) {
            var parts = std.mem.splitSequence(u8, lim_cell, ", ");
            while (parts.next()) |part| {
                const kv = unquote(part);
                const eq = std.mem.findScalar(u8, kv, '=') orelse return mismatch("`{s}` limit `{s}` is not key=value", .{ name, kv });
                const key = kv[0..eq];
                const value = parseValue(kv[eq + 1 ..]) orelse return mismatch("`{s}` limit `{s}` has no numeric value", .{ name, kv });
                const want = for (limits) |l| {
                    if (std.mem.eql(u8, l.tool, name) and std.mem.eql(u8, l.key, key)) break l.value;
                } else return mismatch("`{s}` states limit `{s}`, which the code does not have", .{ name, key });
                if (want != value) return mismatch("`{s}` limit {s}: doc says {d}, the code says {d}", .{ name, key, value, want });
                stated += 1;
            }
        }
        if (stated != expected) return mismatch("`{s}` states {d} limits, the code has {d}", .{ name, stated, expected });
    }
    for (registry.tool_table, seen) |t, s| {
        if (!s) return mismatch("tool `{s}` has no row", .{t.name});
    }
    // A limits entry for a tool that is not registered would be silently unchecked.
    for (limits) |l| {
        for (registry.tool_table) |t| {
            if (std.mem.eql(u8, t.name, l.tool)) break;
        } else return mismatch("the test's limits name unregistered tool `{s}`", .{l.tool});
    }
}

test "docs/server.md's per-tool facts match every registered tool's annotations and limits" {
    try checkFactsParity(server_md);
}

test "per-tool facts parity reads a CRLF checkout the same as an LF one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const crlf = try std.mem.replaceOwned(u8, arena_state.allocator(), server_md, "\n", "\r\n");
    try checkFactsParity(crlf);
}

/// `doc` with the first `needle` replaced by `with`; the needle must exist, so a doc reformat that
/// stops a drift fixture from applying fails the fixture rather than passing it vacuously.
fn mutated(arena: Allocator, needle: []const u8, with: []const u8) ![]const u8 {
    try testing.expect(std.mem.find(u8, server_md, needle) != null);
    return std.mem.replaceOwned(u8, arena, server_md, needle, with);
}

test "per-tool facts parity fails a doc that drifts from the code (its own paired negative)" {
    quiet = true;
    defer quiet = false;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // A limit value off by one.
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "`any_of_members=16`", "`any_of_members=17`")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "`addresses=256`", "`addresses=255`")));
    // A unit that changes the value.
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "`max_bytes=64MiB`", "`max_bytes=64KiB`")));
    // A limit dropped, and one invented.
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, ", `addresses=256`", "")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `fs_rm` | no | runs_to_completion | none | - |", "| `fs_rm` | no | runs_to_completion | none | `depth=1` |")));
    // An annotation flipped, in each of the three cells.
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `wait` | yes |", "| `wait` | no |")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `edt_append` | no | runs_to_completion |", "| `edt_append` | no | cancelable |")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `git_commit` | no | runs_to_completion | root |", "| `git_commit` | no | runs_to_completion | none |")));
    // A tool's row removed, a row for a tool that does not exist, and a duplicated row.
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `fs_mv` | no | runs_to_completion | none | - |\n", "")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `fs_mv` | no |", "| `fs_mv_typo` | no |")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `fs_mv` | no | runs_to_completion | none | - |\n", "| `fs_mv` | no | runs_to_completion | none | - |\n| `fs_mv` | no | runs_to_completion | none | - |\n")));
    // The server-wide table: a wrong value, a removed row, a section gone.
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `request_bytes` | 16MiB |", "| `request_bytes` | 15MiB |")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `request_bytes` | 16MiB |\n", "")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `request_bytes` | 16MiB |", "| `request_bytes` | 16MiB |\n| `bogus` | 1 |")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "| `cancel_check_ms` | 100ms |", "| `cancel_check_ms` | 101ms |")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "`matches=256`", "`matches=255`")));
    try testing.expectError(error.FactsMismatch, checkFactsParity(try mutated(a, "`build_s=600`", "`build_s=601`")));
    // No section at all.
    try testing.expectError(error.FactsSectionMissing, checkFactsParity("# nothing here\n"));
}
