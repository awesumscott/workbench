// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `runs` -- the generic, project-agnostic long-run substrate: a process shim that is its own run's
//! parent, an on-disk run record with flock-based liveness, and a cursor-replayable event log served
//! live over a loopback WebSocket. Every project-specific piece (deriving frames from a particular
//! tool's own log format, admitting runs one at a time, a long-lived supervisor daemon with its own
//! control protocol) is deliberately absent -- see docs/server.md's "Long runs" for the split this
//! module is the generic half of.
//!
//! `root` (an absolute cache directory) and `repo_key` (one path segment identifying which
//! project/host a run belongs to) are parameters on every call; this module contains no
//! project-specific path or assumption.
//!
//! Five pieces, each in its own file (see that file's own doc comment for the design):
//!   `runs_record` -- the run record's shape, id generation, and `start` (create a run + spawn its shim).
//!   `runs_shim`   -- `runMain`, what a host binary's `run` mode calls: this process's whole job.
//!   `runs_read`   -- `list` / `status` / `log` / `wait`, the read shapes over a run record.
//!   `runs_feed`   -- the loopback WebSocket feed server.
//!   `runs_cancel` -- `cancel`: verify a live run's recorded identity, request, signal its group.
//!
//! This root re-exports the five source modules and pulls their unit tests into one `zig build test`
//! aggregate, the same mechanism `edt.zig` documents: Zig only discovers `test` blocks by walking
//! relative `@import` edges from a root's own `root_source_file`, so a module that never references a
//! file's tests never runs them.

const std = @import("std");

pub const record = @import("runs_record.zig");
pub const shim = @import("runs_shim.zig");
pub const read = @import("runs_read.zig");
pub const feed = @import("runs_feed.zig");
pub const cancellation = @import("runs_cancel.zig");

// Flat re-exports of the primary types and functions, for an ergonomic consumer that wants
// `runs.start` rather than `runs.record.start`.
pub const RunRecord = record.RunRecord;
pub const Kind = record.Kind;
pub const Event = record.Event;
pub const ExitInfo = record.ExitInfo;
pub const StartOptions = record.StartOptions;
pub const StartResult = record.StartResult;
pub const start = record.start;

pub const runMain = shim.runMain;

pub const RunState = read.RunState;
pub const RunStatus = read.RunStatus;
pub const RunSummary = read.RunSummary;
pub const LogChunk = read.LogChunk;
pub const LogStream = read.LogStream;
pub const WaitResult = read.WaitResult;
pub const list = read.list;
pub const status = read.status;
pub const log = read.log;
pub const wait = read.wait;

pub const FeedServer = feed.FeedServer;

pub const ProcessIdentity = record.ProcessIdentity;
pub const CancelRequest = record.CancelRequest;
pub const CancelOptions = cancellation.CancelOptions;
pub const CancelOutcome = cancellation.CancelOutcome;
pub const CancelRefusal = cancellation.Refusal;
pub const cancel = cancellation.cancel;

test {
    std.testing.refAllDecls(cancellation);
    std.testing.refAllDecls(record);
    std.testing.refAllDecls(shim);
    std.testing.refAllDecls(read);
    std.testing.refAllDecls(feed);
}
