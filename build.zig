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
}
