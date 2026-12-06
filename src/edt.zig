// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `edt` — the strict bulk-edit library (Wave 1 of the extraction: the verb logic + the small regex
//! subset it uses, as an importable module). `main.zig` is the thin CLI shell over this; the future
//! workbench MCP server (01M29TNCR) imports this same module for its typed tool calls, so neither
//! caller shells out or duplicates the strictness contract. See docs/design.md.
//!
//! This root re-exports the two source modules and pulls their unit tests into one `zig build test`
//! aggregate (Zig only discovers `test` blocks by walking relative `@import` edges from a root's own
//! root_source_file, so a module that never references a file's tests never runs them).

const std = @import("std");

pub const edit = @import("edit.zig");
pub const rx = @import("rx.zig");

// Flat re-exports of the primary types, for an ergonomic consumer that wants
// `edt.Plan` rather than `edt.edit.Plan`.
pub const Edit = edit.Edit;
pub const Plan = edit.Plan;
pub const ApplyOptions = edit.ApplyOptions;
pub const ApplyResult = edit.ApplyResult;
pub const Outcome = edit.Outcome;
pub const SimpleOp = edit.SimpleOp;
pub const SimpleEditArgs = edit.SimpleEditArgs;
pub const Keep = edit.Keep;
pub const KeepSide = edit.KeepSide;
pub const PlanEdit = edit.PlanEdit;
pub const PlanJson = edit.PlanJson;
pub const VerbSpec = edit.VerbSpec;
pub const verb_table = edit.verb_table;
pub const helpFor = edit.helpFor;
pub const apply = edit.apply;
pub const simpleEdit = edit.simpleEdit;
pub const conflictList = edit.conflictList;
pub const conflictResolve = edit.conflictResolve;

// `edit`'s and `rx`'s own `test` blocks
// are only collected into a test binary when something in a TEST-reachable path references the
// file -- the flat re-exports above are values, not enough on their own (moved here, unchanged in
// mechanism, from `tools/enixedit/main.zig`'s own forcer pre-extraction: 01M2GMJN0). This is now the
// library's own root rather than the CLI's, so `zig build test` over THIS module pulls in every
// verb-logic and regex test with no dependency on how main.zig is shaped.
test {
    std.testing.refAllDecls(edit);
    std.testing.refAllDecls(rx);
}
