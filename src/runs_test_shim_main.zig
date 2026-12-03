// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Test-only fixture: `runs-test-shim run <dir>` -> `runs.runMain`. This is NOT part of the `runs`
//! package -- the shim is a library function (`runs.runMain`), and giving it a process is a HOST
//! binary's job (`enixdev run <dir>`, in Enix's case). This executable exists only so `runs`' own
//! tests can exercise `runMain` as a REAL, separate, killable OS process, which the crash-detection
//! and exit-code tests need and an in-process function call cannot provide.

const std = @import("std");
const runs = @import("runs");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    // `iterateAllocator`, not `iterate`: the Windows command line must be decoded into a buffer.
    var args_it = try init.minimal.args.iterateAllocator(gpa);
    defer args_it.deinit();
    _ = args_it.next(); // argv[0]
    const mode = args_it.next() orelse return error.MissingMode;
    if (!std.mem.eql(u8, mode, "run")) return error.UnknownMode;
    const dir = args_it.next() orelse return error.MissingRunDir;

    try runs.runMain(gpa, io, dir);
}
