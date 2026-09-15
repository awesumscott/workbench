// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
const std = @import("std");

// `edt` -- the strict bulk-edit tool (extracted from Enix's `tools/enixedit/`, 01M2GMJN0: the edits
// the harness's own single-site `Edit` tool structurally cannot express -- multi-file, regex-driven,
// programmatic, and per-hunk merge-conflict repair). Std-only, no project-specific imports, so it
// cross-compiles cleanly and is meant to be consumed from any project, not just Enix.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The platform-free library module (importable by a host project's adoption -- the future
    // workbench MCP server, 01M29TNCR -- and by the CLI below).
    const edt = b.addModule("edt", .{
        .root_source_file = b.path("src/edt.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The `edt` executable. main.zig is a thin shell over edit.zig's verb logic, reached through the
    // `edt` module (`@import("edt")`).
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "edt", .module = edt }},
    });
    const exe = b.addExecutable(.{ .name = "edt", .root_module = exe_mod });
    // Install edt. Default lands in `zig-out/bin/edt`. To deploy onto your PATH, use Zig's built-in
    // install prefix (cross-platform, picks `edt.exe` on Windows automatically):
    //   zig build --prefix ~/.local -Doptimize=ReleaseSafe   -> ~/.local/bin/edt
    //   zig build --prefix C:\Tools -Doptimize=ReleaseSafe   -> C:\Tools\bin\edt.exe
    // If your PATH dir is flat (no trailing `bin`), drop the exe straight in with
    //   zig build --prefix <dir> --prefix-exe-dir . -Doptimize=ReleaseSafe -> <dir>/edt
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the edt CLI (pass args after --)").dependOn(&run.step);

    // `zig build test` runs ALL unit tests: the library's own root (edit.zig + rx.zig, via edt.zig's
    // `refAllDecls` forcer -- see edt.zig's own comment for why a plain @import is not enough to pull
    // in an imported file's `test` blocks) plus main.zig's own small CLI-parsing test.
    const test_step = b.step("test", "Run edt's unit tests");
    const unit = b.addTest(.{ .root_module = edt });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    const main_test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "edt", .module = edt }},
    });
    const main_test = b.addTest(.{ .root_module = main_test_mod });
    test_step.dependOn(&b.addRunArtifact(main_test).step);

    // `runs` -- the generic run substrate (docs/server.md, "Long runs"): a process shim that is its
    // own run's parent, an on-disk run record with flock-based liveness, and a cursor-replayable
    // event log served over a loopback WebSocket. Std-only; the record root and repo key are always
    // caller parameters, so this module carries no project-specific path.
    const runs = b.addModule("runs", .{
        .root_source_file = b.path("src/runs.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Test-only fixture: `runs-test-shim run <dir>` -> `runs.runMain`. Not installed, not part of
    // the exported package -- the shim is a library function; giving it a process is a HOST
    // binary's job. This exists only so the crash-detection and exit-code tests can exercise
    // `runMain` as a real, separate, killable OS process (see runs_test_shim_main.zig).
    const runs_test_shim_mod = b.createModule(.{
        .root_source_file = b.path("src/runs_test_shim_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "runs", .module = runs }},
    });
    const runs_test_shim_exe = b.addExecutable(.{ .name = "runs-test-shim", .root_module = runs_test_shim_mod });

    // Threads the fixture's built path into the test build as `build_options.test_shim_path`. The
    // test root (runs_test.zig) is a SEPARATE module from the exported `runs` module precisely so
    // that attaching build_options here never makes constructing "runs" for a real consumer depend
    // on first building this test-only executable.
    const runs_test_opts = b.addOptions();
    runs_test_opts.addOptionPath("test_shim_path", runs_test_shim_exe.getEmittedBin());

    const runs_test_mod = b.createModule(.{
        .root_source_file = b.path("src/runs_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = runs_test_opts.createModule() }},
    });
    const runs_test = b.addTest(.{ .root_module = runs_test_mod });
    test_step.dependOn(&b.addRunArtifact(runs_test).step);

    // `mcp`, `roots`, `proc` -- the package Enix's `enixdev` server depends on by URL+hash
    // (01M2HJBXC, docs/server.md "The protocol loop, and the package it ships in"): the stdio
    // JSON-RPC loop with concurrent tools/call dispatch, the two-way git-worktree membership check
    // a `tree`-taking server validates its parameter against, and the process/Windows-exe
    // primitives. Each is a self-contained module with its own inline tests (mirroring `edt`'s and
    // `runs`'s shape: no forcer needed since nothing here re-exports tests from a second file).
    const mcp = b.addModule("mcp", .{
        .root_source_file = b.path("src/mcp.zig"),
        .target = target,
        .optimize = optimize,
    });
    const mcp_test = b.addTest(.{ .root_module = mcp });
    test_step.dependOn(&b.addRunArtifact(mcp_test).step);

    const roots = b.addModule("roots", .{
        .root_source_file = b.path("src/roots.zig"),
        .target = target,
        .optimize = optimize,
    });
    const roots_test = b.addTest(.{ .root_module = roots });
    test_step.dependOn(&b.addRunArtifact(roots_test).step);

    const proc = b.addModule("proc", .{
        .root_source_file = b.path("src/proc.zig"),
        .target = target,
        .optimize = optimize,
    });
    const proc_test = b.addTest(.{ .root_module = proc });
    test_step.dependOn(&b.addRunArtifact(proc_test).step);

    // `scratch` -- the scratch fs tool family (docs/server.md, "Scratch fs"; Enix 01M2GTVYS):
    // fs_mkdir/fs_rm/fs_cp/fs_mv, confined to an allowlist of scratch roots that config (never a
    // parameter) supplies. Std-only aside from `edt`, imported ONLY for its `globSegMatch` --
    // reused for the host-config scratch roots' glob-segment entries (docs/server.md, "Config")
    // rather than duplicating that matcher. The minimal config-discovery slice scratch needs
    // (scratch_config.zig) lives here too, pending the shared config module docs/server.md
    // describes.
    const scratch = b.addModule("scratch", .{
        .root_source_file = b.path("src/scratch.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "edt", .module = edt }},
    });
    const scratch_test = b.addTest(.{ .root_module = scratch });
    test_step.dependOn(&b.addRunArtifact(scratch_test).step);

    // `host_tools` -- the "Process and host reads" tool family (docs/server.md; Enix 01M2G69M9):
    // process_list/process_kill/system_status/disk_usage, built on `proc` for process discovery,
    // kill, and the pidfd exit wait, with the refusal POLICY (pid 1, self+ancestors, another uid,
    // a start_time mismatch) living here rather than in `proc` (that module's own doc comment).
    // `wait_tools` -- the `wait` tool family: process_exits/file_exists/file_line/any_of, a single
    // typed condition blocking until satisfied or a required, capped timeout passes. `file_line`
    // uses `edt`'s own regex subset (`edt.rx`) rather than a second matcher. Neither module is
    // wired into an MCP server yet (that binary does not exist -- 01M2G69M9 tracks registering
    // both); `tool_table` in each is the schema-derivation input a future server reads.
    const host_tools = b.addModule("host_tools", .{
        .root_source_file = b.path("src/host_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mcp", .module = mcp },
            .{ .name = "proc", .module = proc },
        },
    });
    const host_tools_test = b.addTest(.{ .root_module = host_tools });
    test_step.dependOn(&b.addRunArtifact(host_tools_test).step);

    const wait_tools = b.addModule("wait_tools", .{
        .root_source_file = b.path("src/wait_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mcp", .module = mcp },
            .{ .name = "proc", .module = proc },
            .{ .name = "edt", .module = edt },
        },
    });
    const wait_tools_test = b.addTest(.{ .root_module = wait_tools });
    test_step.dependOn(&b.addRunArtifact(wait_tools_test).step);
}
