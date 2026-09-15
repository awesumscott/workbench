// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Root of the `runs` package's test compilation. A SEPARATE module from the one `b.addModule("runs",
//! ...)` exports: the integration tests need `build_options` (the test-shim fixture's built path),
//! and threading that into the EXPORTED module would make constructing "runs" for any consumer
//! depend on building a test-only executable first -- see `runs_test_shim_main.zig`'s doc comment.
//! Reaching `runs.zig` here via a plain relative `@import` (not as a named package import) keeps its
//! own file graph -- and every `test {}` block in it, per `runs.zig`'s own note on how Zig discovers
//! them -- part of THIS module, exactly as `edt.zig`/`main.zig` already do it in this repository.

const std = @import("std");

const runs_lib = @import("runs.zig");
const shim_it = @import("runs_shim_test.zig");

test {
    std.testing.refAllDecls(runs_lib);
    std.testing.refAllDecls(shim_it);
}
