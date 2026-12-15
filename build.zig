// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
const std = @import("std");

// The workbench build: the `workbench` MCP server, the `edt` bulk-edit CLI, `doclint`, the shared
// library modules between them, and the unit tests of all of it (`zig build test`; `check` also
// compiles every test artifact for Windows).
//
// `edt` -- the strict bulk-edit tool (extracted from Enix's `tools/enixedit/`, 01M2GMJN0: the edits
// the harness's own single-site `Edit` tool structurally cannot express -- multi-file, regex-driven,
// programmatic, and per-hunk merge-conflict repair). Std-only, no project-specific imports, so it
// cross-compiles cleanly and is meant to be consumed from any project, not just Enix.

/// Which of the two graphs `addGraph` is building: the host (the target the person asked for, with
/// every step, test and install) or the Windows cross-compile (`windows-check`: compile only).
const Kind = enum { host, cross };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // `check` is the one row that says whether both supported platforms still build (docs/server.md
    // "Platforms"): the host graph's install step (the Linux build when run on Linux) and the same
    // source graph cross-compiled for x86_64-windows-gnu. `windows-check` alone is the Windows half;
    // it fails the build the moment any module reachable from an executable or a test artifact stops
    // compiling for Windows, which a raw `std.posix` call in a module outside `platform` does. A raw `std.os.linux`
    // syscall wrapper still compiles for Windows (inline asm), so this step does not see it: `doclint
    // linux-reach` scans for it, and `check` depends on that too (below, beside the doclint executable).
    const windows_check = b.step("windows-check", "Cross-compile every executable and test artifact for x86_64-windows-gnu (fails when the Windows build breaks)");
    const check = b.step("check", "The host build and the x86_64-windows-gnu cross-build both pass");
    check.dependOn(b.getInstallStep());
    check.dependOn(windows_check);

    // `source_commit` -- `git rev-parse HEAD` of the checkout being built FROM, compiled into the
    // `workbench` binary for `server_info`. Produced in the MAKE phase by a host helper, never by a
    // configure-time `git` call: Zig 0.17 caches the configure phase, and `b.runFallible` does not
    // poison that cache, so a configure-time commit goes stale at the first new commit. Poisoning it
    // instead (`b.graph.poisonCache()`) reconfigures on every invocation and poisons the configuration
    // of every project depending on this package. `has_side_effects` reruns only this step each
    // build; an unchanged commit regenerates identical bytes, so nothing importing it recompiles.
    // The cwd is the build root, where the helper requires a `.git` of its own (`src/
    // source_commit_main.zig`), so a package unpacked inside another repository reports "unknown".
    // `git_env`: the variables a git child must not inherit, one list shared with `git_tools`.
    const git_env_host = b.createModule(.{ .root_source_file = b.path("src/git_env.zig"), .target = b.graph.host });
    // `source-commit` spawns `git` through `platform.run` like everything else (docs/server.md "Platforms").
    const platform_host = b.createModule(.{ .root_source_file = b.path("src/platform.zig"), .target = b.graph.host });
    const source_commit_exe = b.addExecutable(.{
        .name = "source-commit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/source_commit_main.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .imports = &.{ .{ .name = "git_env", .module = git_env_host }, .{ .name = "platform", .module = platform_host } },
        }),
    });
    const source_commit_run = b.addRunArtifact(source_commit_exe);
    source_commit_run.setCwd(b.path("."));
    source_commit_run.has_side_effects = true;
    const source_commit = source_commit_run.captureStdOut(.{ .basename = "source_commit.zig" });

    const windows_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    addGraph(b, target, optimize, .host, windows_check, check, source_commit);
    addGraph(b, windows_target, optimize, .cross, windows_check, check, source_commit);
}

/// One module graph for `target`. `.host` registers the exported modules, the install, run and test
/// steps; `.cross` builds the same graph with internal modules only and hangs each executable on
/// `cross_step`, so nothing is installed or run for the cross target and no step name is registered
/// twice.
fn addGraph(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, kind: Kind, cross_step: *std.Build.Step, check_step: *std.Build.Step, source_commit: std.Build.LazyPath) void {
    // The platform-free library module (importable by a host project's adoption -- the future
    // workbench MCP server, 01M29TNCR -- and by the CLI below).
    const edt = addMod(b, kind, "edt", .{
        .root_source_file = b.path("src/edt.zig"),
        .target = target,
        .optimize = optimize,
    });

    // `zig build test` runs ALL unit tests: the library's own root (edit.zig + rx.zig, via edt.zig's
    // `refAllDecls` forcer -- see edt.zig's own comment for why a plain @import is not enough to pull
    // in an imported file's `test` blocks) plus main.zig's own small CLI-parsing test, and every
    // other module's own inline tests below.
    const test_step: ?*std.Build.Step = switch (kind) {
        .host => b.step("test", "Run every module's unit tests"),
        // No `test` step: `addTestRun` hangs each test artifact on `cross_step` instead, so
        // `windows-check` and `check` compile every Windows test branch without running it.
        .cross => null,
    };
    const unit = b.addTest(.{ .root_module = edt });
    _ = addTestRun(b, test_step, cross_step, unit);

    // `platform` -- the one platform layer (docs/server.md "Platforms"): every OS primitive beyond
    // `std.Io`, with a Linux and a Windows implementation behind one interface. `b.createModule`: an
    // internal dependency of `proc`, `install`, `runs` and the tool families, imported by each rather
    // than reached by a relative path (a file may belong to only one module).
    const platform = b.createModule(.{
        .root_source_file = b.path("src/platform.zig"),
        .target = target,
        .optimize = optimize,
    });
    // `ctx` -- `workbench.Ctx`, the per-process settings (home, install prefix) the server hands every
    // tool handler. Its own module so the tool families that are modules of their own and the
    // workbench executable name one type; imported by each (a file may belong to only one module).
    const ctx = b.createModule(.{
        .root_source_file = b.path("src/ctx.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Test-only helpers the modules' inline tests share so one test body runs on both platforms
    // (`src/test_support.zig`); imported by name into each module that has such a test, named at the
    // end of this graph once every module exists.
    const test_support = b.createModule(.{
        .root_source_file = b.path("src/test_support.zig"),
        .target = target,
        .optimize = optimize,
    });
    const platform_test = b.addTest(.{ .root_module = platform });
    _ = addTestRun(b, test_step, cross_step, platform_test);

    // `roots` also carries the explicit-root confinement primitives (docs/server.md "Paths"; moved
    // here from the scratch-fs lane's own scratch_paths.zig, 01M2JCA4H), whose glob-segment root
    // matching reuses `edt`'s `globSegMatch` rather than duplicating it. Declared early (ahead of
    // `mcp`/`proc`/`runs` below, which do not need it) because `config` -- and, through it, the
    // `edt` CLI's own `.workbench.json` discovery -- needs it before either can be built.
    const roots = addMod(b, kind, "roots", .{
        .root_source_file = b.path("src/roots.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "edt", .module = edt }, .{ .name = "platform", .module = platform } },
    });
    const roots_test = b.addTest(.{ .root_module = roots });
    _ = addTestRun(b, test_step, cross_step, roots_test);

    // `config` -- docs/server.md's "Config: one file per project, found from the call's root": THE
    // ONE parser for `.workbench.json` and `~/.config/workbench/config.json` (Enix 01M2G69M9).
    // Migrated from the scratch-fs lane's own pre-unification `scratch_config.zig` (01M2GTVYS) plus
    // the full schema (`edt.exclude`, `git.push.*`, `git.commit.refuse_trailers`,
    // `scope.subagent_main_checkout_writes`) that doc always called for. A proper module (not a
    // relative sibling file) because it now has several consumers -- `scratch`, `git_tools`, the
    // `edt` CLI itself (below) and `workbench_exe_mod` (the edt_* exclude seam and the scope
    // main-checkout policy) -- and a relative import would recompile and re-run its tests once per
    // importer (the same per-importer-duplication `roots`'s own module doc comment already avoids
    // for `paths`). `b.createModule`, NOT `b.addModule`: docs/server.md's package table says the
    // config SCHEMA is workbench's own and not exported to a second server (only
    // `mcp`/`roots`/`proc`/`install`/`runs`/`edt` are) -- the `edt` CLI's own use of it below stays internal to
    // this build for the same reason. Imports `roots` for `resolveRoot` (the legacy scratch-roots
    // path).
    const config = b.createModule(.{
        .root_source_file = b.path("src/config.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "roots", .module = roots },
            .{ .name = "platform", .module = platform },
        },
    });
    const config_test = b.addTest(.{ .root_module = config });
    _ = addTestRun(b, test_step, cross_step, config_test);

    // The `edt` executable. main.zig is a thin shell over edit.zig's verb logic, reached through the
    // `edt` module (`@import("edt")`), plus `config` for the CLI's own `.workbench.json` `edt.exclude`
    // discovery (docs/server.md "Config"; the hard cutover off `.edt-exclude.json`, Enix 01M2JMMNH) --
    // `config` stays a `b.createModule` internal dependency, not re-exported by the `edt` module.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "edt", .module = edt },
            .{ .name = "config", .module = config },
            .{ .name = "platform", .module = platform },
        },
    });
    const exe = b.addExecutable(.{ .name = "edt", .root_module = exe_mod });
    // Install edt. Default lands in `zig-out/bin/edt`. To deploy onto your PATH, use Zig's built-in
    // install prefix (cross-platform, picks `edt.exe` on Windows automatically):
    //   zig build --prefix ~/.local -Doptimize=safe   -> ~/.local/bin/edt
    //   zig build --prefix C:\Tools -Doptimize=safe   -> C:\Tools\bin\edt.exe
    // If your PATH dir is flat (no trailing `bin`), drop the exe straight in with
    //   zig build --prefix <dir> --prefix-exe-dir . -Doptimize=safe -> <dir>/edt
    finish(b, kind, cross_step, exe);

    if (kind == .host) {
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step("run", "Run the edt CLI (pass args after --)").dependOn(&run.step);
    }

    const main_test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "edt", .module = edt },
            .{ .name = "config", .module = config },
            .{ .name = "platform", .module = platform },
        },
    });
    const main_test = b.addTest(.{ .root_module = main_test_mod });
    _ = addTestRun(b, test_step, cross_step, main_test);

    // `runs` -- the generic run substrate (docs/server.md, "Long runs"): a process shim that is its
    // own run's parent, an on-disk run record with flock-based liveness, and a cursor-replayable
    // event log served over a loopback WebSocket. Built on `proc` (its import is added below, once
    // `proc` is declared); the record root and repo key are always
    // caller parameters, so this module carries no project-specific path.
    const runs = addMod(b, kind, "runs", .{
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
    // Not installed, but it is the one executable that reaches the `runs` module, so the Windows
    // check compiles it.
    if (kind == .cross) cross_step.dependOn(&runs_test_shim_exe.step);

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
    _ = addTestRun(b, test_step, cross_step, runs_test);

    // `mcp`, `roots`, `proc` -- the package Enix's `enixdev` server depends on by URL+hash
    // (01M2HJBXC, docs/server.md "The protocol loop, and the package it ships in"): the stdio
    // JSON-RPC loop with concurrent tools/call dispatch, cancellation and the per-root mutation
    // lock, plus the PreToolUse hook's input parsing and fail-closed decision output; the two-way
    // git-worktree membership check a `tree`-taking server validates its parameter against, plus
    // the explicit-root confinement primitives (docs/server.md "Paths"); and the process/Windows-exe
    // primitives. Each is a self-contained module with its own inline tests (mirroring `edt`'s and
    // `runs`'s shape: no forcer needed since nothing here re-exports tests from a second file).
    // (`roots` itself is declared earlier, ahead of `config`/the `edt` CLI -- see there.)
    const mcp = addMod(b, kind, "mcp", .{
        .root_source_file = b.path("src/mcp.zig"),
        .target = target,
        .optimize = optimize,
    });
    const mcp_test = b.addTest(.{ .root_module = mcp });
    _ = addTestRun(b, test_step, cross_step, mcp_test);
    // The `edt` CLI parses a plan file with the same strict parser `edt_apply` uses
    // (`mcp.parseArgsStrict`, pure), so `"op":2` is refused instead of read as an enum ordinal.
    exe_mod.addImport("mcp", mcp);
    main_test_mod.addImport("mcp", mcp);

    const proc = addMod(b, kind, "proc", .{
        .root_source_file = b.path("src/proc.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "platform", .module = platform }},
    });
    const proc_test = b.addTest(.{ .root_module = proc });
    _ = addTestRun(b, test_step, cross_step, proc_test);

    // `runs` is built on `proc` (docs/server.md "Long runs"): the shim's pidfd wait, the recorded
    // start-time identity and `runs_cancel`'s checked process-group signal use `proc`'s primitives
    // rather than a second copy. Added here, once `proc` exists; the exported module and the test
    // root (which reaches the same files by relative import) both need it.
    runs.addImport("proc", proc);
    runs.addImport("platform", platform);
    runs_test_mod.addImport("proc", proc);
    runs_test_mod.addImport("platform", platform);
    // `install` -- the build, self-test and crash-atomic promote behind `server_install` and the
    // binaries `server_info` reports (docs/server.md "Registration, install and updates"; Enix
    // 01M2JYY2X). Exported: the binary name, the build and the self-test are parameters, so workbench
    // and Enix's `enixdev` drive the same mechanism. Imports `proc` for the build's deadline wait.
    const install = addMod(b, kind, "install", .{
        .root_source_file = b.path("src/install.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "proc", .module = proc }, .{ .name = "platform", .module = platform } },
    });
    const install_test = b.addTest(.{ .root_module = install });
    _ = addTestRun(b, test_step, cross_step, install_test);

    // `scratch` -- the scratch fs tool family (docs/server.md, "Scratch fs"; Enix 01M2GTVYS):
    // fs_mkdir/fs_rm/fs_cp/fs_mv, confined to an allowlist of scratch roots that config (never a
    // parameter) supplies. Imports `roots` for the explicit-root containment primitives (moved
    // there from this family's own scratch_paths.zig, 01M2JCA4H; no local copy) -- `edt` is no
    // longer a direct dependency, since `roots` is the one that now needs it for `globSegMatch`.
    // Also imports `config` (01M2G69M9: scratch.zig's own `scratch_config.zig` migrated into the
    // unified `config` module; scratch.zig changed only its `@import` line to point here).
    // NOT `b.addModule`: docs/server.md's package table exports `mcp`, `roots`, `proc`, `runs` and
    // `edt` to a second server, but names the git/fs/wait/host-read tool IMPLEMENTATIONS -- this
    // family among them -- as workbench's own and explicitly not exported, so `scratch` is a
    // `b.createModule` internal to this build, tested exactly like `main.zig`'s CLI module above.
    const scratch = b.createModule(.{
        .root_source_file = b.path("src/scratch.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "roots", .module = roots },
            .{ .name = "config", .module = config },
            .{ .name = "platform", .module = platform },
        },
    });
    const scratch_test = b.addTest(.{ .root_module = scratch });
    _ = addTestRun(b, test_step, cross_step, scratch_test);

    // `host_tools` -- the "Process and host reads" tool family (docs/server.md; Enix 01M2G69M9):
    // process_list/process_kill/system_status/disk_usage, built on `proc` for process discovery,
    // kill, and the pidfd exit wait, with the refusal POLICY (pid 1, self+ancestors, another uid,
    // a start_time mismatch) living here rather than in `proc` (that module's own doc comment).
    // `wait_tools` -- the `wait` tool family: process_exits/file_exists/file_line/any_of, a single
    // typed condition blocking until satisfied or a required, capped timeout passes. `file_line`
    // uses `edt`'s own regex subset (`edt.rx`) rather than a second matcher. Both are registered in
    // `registry.zig`; `tool_table` in each is the schema-derivation input it reads. `b.createModule`
    // for both, not `b.addModule`: docs/server.md's package table names only `mcp`/`roots`/`proc`/
    // `install`/`runs`/`edt` as exported -- the tool IMPLEMENTATIONS are workbench's own.
    const host_tools = b.createModule(.{
        .root_source_file = b.path("src/host_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mcp", .module = mcp },
            .{ .name = "proc", .module = proc },
            .{ .name = "platform", .module = platform },
        },
    });
    const host_tools_test = b.addTest(.{ .root_module = host_tools });
    _ = addTestRun(b, test_step, cross_step, host_tools_test);

    const wait_tools = b.createModule(.{
        .root_source_file = b.path("src/wait_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mcp", .module = mcp },
            .{ .name = "proc", .module = proc },
            .{ .name = "edt", .module = edt },
            .{ .name = "platform", .module = platform },
        },
    });
    const wait_tools_test = b.addTest(.{ .root_module = wait_tools });
    _ = addTestRun(b, test_step, cross_step, wait_tools_test);

    // `git_tools` -- the `git` tool family (docs/server.md, "Tool families -> git"; Enix
    // 01M2G69M9): every read and write in that section's tables, run as `git` by argv with cwd at a
    // validated root and the section's fixed environment. Imports `roots` for the linked-worktree
    // two-way check (reused for root validation) and `config` for `git.push.remotes`/`retry` and
    // `git.commit.refuse_trailers`. NOT `b.addModule`, for the same reason `scratch` is not: git
    // tool implementations are workbench's own per docs/server.md's package table, not exported to a
    // second server. Wired into the `workbench` server through `src/registry.zig`.
    const git_tools = b.createModule(.{
        .root_source_file = b.path("src/git_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mcp", .module = mcp },
            .{ .name = "roots", .module = roots },
            .{ .name = "config", .module = config },
            .{ .name = "proc", .module = proc },
            .{ .name = "platform", .module = platform },
            .{ .name = "git_env", .module = b.createModule(.{ .root_source_file = b.path("src/git_env.zig"), .target = target, .optimize = optimize }) },
        },
    });
    const git_tools_test = b.addTest(.{ .root_module = git_tools });
    const git_tools_run = addTestRun(b, test_step, cross_step, git_tools_test);
    // Inputs of the test that runs a real git child and dumps its environment (git_tools.zig, A12b):
    // a variable the child must INHERIT and one `scrubbed_git_env` must REMOVE, both set on this
    // process so neither assertion can pass vacuously. `GIT_CEILING_DIRECTORIES` at a nonexistent
    // path bounds nothing any test's own git discovery walks through.
    git_tools_run.setEnvironmentVariable("WORKBENCH_GIT_ENV_PROBE", "inherited-by-git");
    git_tools_run.setEnvironmentVariable("GIT_CEILING_DIRECTORIES", "/nonexistent/workbench-scrub-probe");

    // `exe_tools` -- the `exe_run` tool (docs/server.md, "Tool families -> exe_run"): runs a Windows
    // PE directly through WSL interop, built on `proc.runWindowsExe`. Built BY HAND rather than
    // through `mcp.def` (exe_tools.zig's own module doc comment): the ruled wire shape tags a
    // path-valued `args`/`env` entry with `{path: ...}`, a union `mcp.schemaFor` cannot derive a
    // schema for. Registered in `registry.zig`; `tool_table` is the schema-derivation input it
    // reads. `b.createModule`, not `b.addModule`: not part of the exported package table.
    const exe_tools = b.createModule(.{
        .root_source_file = b.path("src/exe_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mcp", .module = mcp },
            .{ .name = "proc", .module = proc },
            .{ .name = "config", .module = config },
            .{ .name = "platform", .module = platform },
        },
    });
    const exe_tools_test = b.addTest(.{ .root_module = exe_tools });
    _ = addTestRun(b, test_step, cross_step, exe_tools_test);

    // The procfs-read guard (Enix 01M2K666T): a test that walks `src/` and fails on a stat-sized
    // whole-file read of a `/proc` path, which procfs's st_size 0 turns into an empty slice. Enix
    // guards its own tree with `scripts/procfs-read-guard.py`; workbench has no scripts tree, so the
    // same scan runs here. `addOptionPathDirectory` renders `src_dir` relative to the maker's cwd
    // ("src" when `zig build` runs in the build root, absolute from anywhere else -- measured on
    // 0.17.1), and the test inherits that cwd, so the population is the same from any directory. It
    // also makes the test depend on `src/`'s contents, so an edit anywhere under `src/` reruns the
    // scan rather than replaying a cached pass.
    const procfs_guard_opts = b.addOptions();
    procfs_guard_opts.addOptionPathDirectory("src_dir", b.path("src"));
    const procfs_guard = b.createModule(.{
        .root_source_file = b.path("src/procfs_read_guard.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = procfs_guard_opts.createModule() }},
    });
    const procfs_guard_test = b.addTest(.{ .root_module = procfs_guard });
    _ = addTestRun(b, test_step, cross_step, procfs_guard_test);

    // `doclint` -- the merge-time doc-landing lint (Enix decision `01M31EFPH`, ruled 2026-09-21;
    // built under Enix tracker task `01M31GS8R`; `docs/server.md` "Merge-time doc lint"). Refuses
    // a merge whose incoming commits touch `src/**` with no same-commit `docs/` hunk. A SEPARATE
    // executable from both `edt` and `workbench` on purpose: `workbench_main.zig`'s own doc comment
    // states "this executable has no CLI verbs of its own for git or processes," so a new lint verb
    // does not belong on that binary's mode dispatch, and it is not an edit-shaped operation `edt`
    // owns either. `doclint` (the module) is `b.createModule`, matching `git_tools`/`exe_tools`:
    // an internal mechanism of this repository's own merge process, not part of the exported
    // package table.
    const doclint = b.createModule(.{
        .root_source_file = b.path("src/doclint.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The procfs read guard masks Zig source through the same masker (`doclint.maskZigSource`).
    procfs_guard.addImport("doclint", doclint);
    const doclint_test = b.addTest(.{ .root_module = doclint });
    _ = addTestRun(b, test_step, cross_step, doclint_test);

    const doclint_main_mod = b.createModule(.{
        .root_source_file = b.path("src/doclint_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "doclint", .module = doclint }, .{ .name = "platform", .module = platform } },
    });
    const doclint_exe = b.addExecutable(.{ .name = "doclint", .root_module = doclint_main_mod });
    // Installed alongside `edt`/`workbench` (`zig-out/bin/doclint`): `githooks/pre-merge-commit`
    // execs exactly that path, so a plain `zig build` is the one precondition for the hook to work,
    // the same precondition using `edt`/`workbench` from this repo already carries.
    finish(b, kind, cross_step, doclint_exe);
    const doclint_main_test = b.addTest(.{ .root_module = doclint_main_mod });
    _ = addTestRun(b, test_step, cross_step, doclint_main_test);

    // `doclint linux-reach` is the half of the Windows guard `windows-check` cannot be: a raw
    // `std.os.linux` call in a module outside `platform_linux.zig` still compiles for Windows, so the
    // sources are scanned for it instead. It runs on the build host whatever the target (its own
    // host-target copy of the lint), reads the tree every time (`has_side_effects`: no declared input
    // would otherwise re-run it after the first pass), and `check` depends on it.
    if (kind == .host) {
        const lint_exe = if (target.query.isNative() and optimize == .debug)
            doclint_exe
        else exe: {
            const lint_core = b.createModule(.{ .root_source_file = b.path("src/doclint.zig"), .target = b.graph.host, .optimize = .debug });
            const lint_mod = b.createModule(.{
                .root_source_file = b.path("src/doclint_main.zig"),
                .target = b.graph.host,
                .optimize = .debug,
                .imports = &.{ .{ .name = "doclint", .module = lint_core }, .{ .name = "platform", .module = b.createModule(.{ .root_source_file = b.path("src/platform.zig"), .target = b.graph.host, .optimize = .debug }) } },
            });
            break :exe b.addExecutable(.{ .name = "doclint-linux-reach", .root_module = lint_mod });
        };
        const lint_run = b.addRunArtifact(lint_exe);
        lint_run.addArgs(&.{"linux-reach"});
        lint_run.setCwd(b.path("."));
        lint_run.has_side_effects = true;
        check_step.dependOn(&lint_run.step);
        // `doclint spawn-reach`: no `std.process.spawn`/`run` outside `platform.zig` (a raw one can open
        // std's non-CLOEXEC /dev/null in this process, which every later child then inherits).
        const spawn_run = b.addRunArtifact(lint_exe);
        spawn_run.addArgs(&.{"spawn-reach"});
        spawn_run.setCwd(b.path("."));
        spawn_run.has_side_effects = true;
        check_step.dependOn(&spawn_run.step);
    }

    // `workbench` -- the cross-project MCP server executable (docs/server.md; Enix 01M2G69M9 +
    // 01M29TNCR): one binary, four modes (serve/scope-check/selftest/install). `edt` stays its own
    // CLI binary above -- this is a SEPARATE executable, not a mode of `edt`. Registered families:
    // `edt_tools` (edt_*), `host_tools`, `wait_tools`, `scratch_tools` (fs_*), `server_tools`
    // (server_info/server_install), `git_tools` (git_*) and `exe_tools` (exe_run) --
    // `src/registry.zig` is the one place a new family's line goes.
    //
    // version and source_commit are embedded at COMPILE time, and both are functions of the source
    // alone, so a build with no source change leaves every compile importing them cached. `version`
    // is the package's `build.zig.zon` `.version`, sent as the MCP `serverInfo.version`
    // (docs/server.md "Versioning and pinning"); the binary's build id is `server_info`'s SHA-256 and
    // nothing else (the `install` module's doc comment). `source_commit` is the make-phase module
    // `build` generates (see there) -- "unknown" outside a git checkout (a tarball, a CI export)
    // rather than failing the build over it.
    const workbench_version: []const u8 = @import("build.zig.zon").version;
    const source_commit_mod = b.createModule(.{ .root_source_file = source_commit, .target = target, .optimize = optimize });

    const workbench_opts = b.addOptions();
    workbench_opts.addOption([]const u8, "version", workbench_version);
    // Empty in the real executable (never read outside a `test` block, see `selftest.zig`); the
    // TEST module below overrides it with the actually-built exe's own path, mirroring `runs`'s
    // own `test_shim_path` pattern (`runs_test_shim_exe.getEmittedBin()`) so a test build can
    // locate a real freshly-built `workbench` binary for `selftest`'s subprocess leg.
    workbench_opts.addOption([]const u8, "workbench_test_bin_path", "");

    const workbench_imports = [_]std.Build.Module.Import{
        .{ .name = "edt", .module = edt },
        .{ .name = "mcp", .module = mcp },
        .{ .name = "roots", .module = roots },
        .{ .name = "proc", .module = proc },
        .{ .name = "install", .module = install },
        .{ .name = "config", .module = config },
        .{ .name = "host_tools", .module = host_tools },
        .{ .name = "wait_tools", .module = wait_tools },
        .{ .name = "scratch", .module = scratch },
        .{ .name = "git_tools", .module = git_tools },
        .{ .name = "exe_tools", .module = exe_tools },
        .{ .name = "platform", .module = platform },
        .{ .name = "ctx", .module = ctx },
        .{ .name = "source_commit", .module = source_commit_mod },
    };
    const workbench_exe_mod = workbenchRoot(b, target, optimize, &workbench_imports, workbench_opts.createModule());
    const workbench_exe = b.addExecutable(.{ .name = "workbench", .root_module = workbench_exe_mod });
    finish(b, kind, cross_step, workbench_exe);

    const workbench_test_opts = b.addOptions();
    workbench_test_opts.addOption([]const u8, "version", workbench_version);
    workbench_test_opts.addOptionPath("workbench_test_bin_path", workbench_exe.getEmittedBin());

    const workbench_test_mod = workbenchRoot(b, target, optimize, &workbench_imports, workbench_test_opts.createModule());
    // `edt_tools.zig`'s doc-parity test reads the shipped docs/server.md (01M2JS5XC).
    workbench_test_mod.addAnonymousImport("server_md", .{ .root_source_file = b.path("docs/server.md") });
    // `workbench_main.zig`'s serverInfo.version test parses the manifest itself (01M2K2W12).
    workbench_test_mod.addAnonymousImport("build_zon", .{ .root_source_file = b.path("build.zig.zon") });
    for ([_]*std.Build.Module{ proc, install, scratch, host_tools, wait_tools, git_tools, roots, config, exe_tools, main_test_mod, runs_test_mod, workbench_test_mod, doclint_main_mod, procfs_guard }) |m| m.addImport("test_support", test_support);
    test_support.addImport("platform", platform);
    for ([_]*std.Build.Module{ host_tools, wait_tools, git_tools, exe_tools }) |m| m.addImport("ctx", ctx);
    const workbench_test = b.addTest(.{ .root_module = workbench_test_mod });
    _ = addTestRun(b, test_step, cross_step, workbench_test);
}

/// `.host` modules are exported (`b.addModule`); `.cross` modules are internal, so building the same
/// graph a second time registers no name twice.
fn addMod(b: *std.Build, kind: Kind, name: []const u8, options: std.Build.Module.CreateOptions) *std.Build.Module {
    return switch (kind) {
        .host => b.addModule(name, options),
        .cross => b.createModule(options),
    };
}

/// The `workbench` root module: one import list for the executable and its test build, which differ
/// only in `build_options` (the test one carries the built exe's own path).
fn workbenchRoot(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, shared: []const std.Build.Module.Import, build_options: *std.Build.Module) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path("src/workbench_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = shared,
    });
    m.addImport("build_options", build_options);
    return m;
}

/// Registers one test artifact: `.host` runs it under `zig build test`; `.cross` (`test_step` null)
/// only compiles it, as a dependency of `cross_step`, so the Windows-only test code type-checks on
/// every host. Returns the run step so a caller can set its environment.
fn addTestRun(b: *std.Build, test_step: ?*std.Build.Step, cross_step: *std.Build.Step, t: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(t);
    if (test_step) |ts| ts.dependOn(&run.step) else cross_step.dependOn(&t.step);
    return run;
}

/// Installs an executable for the host graph; for the cross graph, requires it to compile.
fn finish(b: *std.Build, kind: Kind, cross_step: *std.Build.Step, exe: *std.Build.Step.Compile) void {
    switch (kind) {
        .host => b.installArtifact(exe),
        .cross => cross_step.dependOn(&exe.step),
    }
}
