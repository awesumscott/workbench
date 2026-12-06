// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The stdio MCP protocol loop docs/server.md ("The protocol loop, and the package it ships in")
//! describes: `initialize`, `ping`, `tools/list`, `tools/call`; newline-delimited JSON-RPC 2.0 (NOT
//! Content-Length framed); id-less requests are notifications and are never answered; a refused
//! argument or a failed tool is a result with `isError: true`, and only an unknown method/tool or a
//! malformed request is a JSON-RPC protocol error.
//!
//! **Concurrency.** Every parsed message -- not only `tools/call` -- is dispatched as its own
//! `std.Io` task, tracked in one `Io.Group`, so a slow tool never blocks the read loop from parsing
//! and dispatching the next request. Only the actual bytes written to the output stream are
//! serialized, behind one `Io.Mutex`: a response is built into a private buffer, then written as one
//! locked, flushed unit, so two concurrent calls' responses can never interleave on the wire. `serve`
//! returns only once every dispatched task has finished (`Io.Group.await`), so nothing outlives the
//! call that owns the underlying reader/writer.
//!
//! **The tool table is the schema.** A caller supplies a comptime-typed argument struct per tool
//! (`def`); `schemaFor` derives its JSON Schema by reflection -- a field with no default value is
//! required, a defaulted field is optional, a `?T` also accepts `null`, and a `union(enum)` is a
//! `oneOf` over its externally tagged forms (`unionSchema`) -- so a tool's accepted shape and its
//! advertised schema cannot drift apart. A call parses its `arguments` object with `parseArgsStrict`, a
//! comptime-generated walk of `Args` against the raw `std.json.Value` that mirrors `schemaFor`'s
//! own reflection (finding 22, 01M2JFWYJ) rather than `std.json.parseFromValue`: an enum accepts
//! only its tag strings (never an integer), a non-optional field never accepts `null`, and an
//! unknown field is refused, never silently dropped -- and every refusal names the JSON path that
//! caused it (`"condition.kind: expected one of ..., got 3"`), not just an `@errorName`.
//!
//! **Cancellation, EOF, and the per-root mutation lock** (docs/server.md "The protocol loop, and the
//! package it ships in", 01M2JCA4H). Every `Annotations` carries two independent choices, `cancel`
//! and `lock`:
//!
//!   * `notifications/cancelled` ends waiting, never a write. A `cancelable` call's handler receives
//!     a `*const Cancel` it is expected to poll; once the matching `requestId` arrives on that
//!     notification, `Cancel.isRequested` turns true (so a handler polling it returns promptly) AND
//!     the call's response is dropped (never written) regardless of what the handler returns --
//!     JSON-RPC's own rule that a cancelled request gets no answer. A `runs_to_completion` call
//!     ignores the notification entirely -- it receives a `Cancel` that is never armed -- and always
//!     gets its response written, because an interrupted write is the half-applied state these tools
//!     exist to prevent.
//!   * End of input arms `Cancel.isRequested` (never the response-drop) on every in-flight
//!     `cancelable` call, so a real wait-class handler's polling loop ends promptly instead of
//!     holding `serve` open until its own deadline -- but unlike an explicit `notifications/cancelled`,
//!     EOF does NOT by itself suppress a response: a call that finishes on its own right around EOF
//!     (an ordinary fast read, or two concurrent calls dispatched as the last input) still gets
//!     answered. `serve` still blocks on `Io.Group.await` exactly as it always did, which is what
//!     lets an in-flight `runs_to_completion` call finish before `serve` returns, since nothing above
//!     ever interrupts it.
//!   * A `lock = .root` call's `root` argument (read directly off the untyped JSON `arguments`, so
//!     this loop-level mechanism has no dependency on any particular tool's typed `Args`; `def`
//!     refuses at compile time a `.root` tool whose `Args` has no required string `root`) is turned
//!     into a lock key by the server's `root_key` (the real path, when the caller supplies one) and
//!     used as the key of an in-process `Io.Mutex`, serializing locked calls that share a key while
//!     calls on different keys run fully in parallel. A lock is reference-counted and removed from
//!     the table once no call holds or waits on it, so the table never grows with the number of
//!     distinct root strings a session has named.
//!
//! **The loop's own refusals, applied before any handler runs** (docs/server.md "Paths" and "The
//! protocol loop"):
//!
//!   * A `root` argument that is a string but not an absolute path (`"main"`, `"src"`, `""`) is a
//!     tool refusal (`isError`) for EVERY tool, naming the absolute path the caller probably meant
//!     when the server was given a `root_hint`. A root is only ever an absolute path to a directory,
//!     and refusing here means no tool's own resolver (several assert absoluteness) can be reached
//!     with one.
//!   * A request id must be a string, a number, or `null`; a cancelable call whose id is
//!     already in flight is refused -32600, so two live calls can never share one cancellation key.
//!     A `null` id is answered but cannot be cancelled: it cannot name one call.
//!   * At `max_inflight` concurrent calls a further request is answered -32000 at once rather than
//!     stalling the reader, which would leave `notifications/cancelled` and end of input unread until
//!     a slot freed.
//!
//! **The PreToolUse hook's input parsing and fail-closed decision output** (docs/server.md "Scope and
//! destructive refusals"). `parseHookInput` turns the hook's JSON stdin into a `HookInput` or -- for
//! anything malformed: non-JSON, a non-object, a missing/mistyped `tool_name`, a mistyped `agent_id`
//! -- directly into a `Decision.deny`, so there is no code path where a caller can mistake "failed to
//! parse" for "allowed"; `emitDecision` renders any `Decision` (a parse failure or a scope table's own
//! verdict) as the hook's stdout/exit-code contract. The scope table itself (which tool names are
//! orchestrator-only), the argument-aware `.workbench.json` policy check, and "no `agent_id` passes
//! untouched" belong to workbench's own `scope-check` mode (`scope.zig`), not this module: they need
//! config discovery and a registered tool table.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Newest first; the first is what a client that names nothing recognized gets back.
pub const protocol_versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };

/// The whole-line, `comptime`-known JSON-RPC response `DispatchTask.run` writes when `handleOne`
/// itself fails with `OutOfMemory` (review finding 15, 01M2JCA4H) -- never built through an
/// allocator, since the allocator that just failed may be the very one a normal response would
/// need. (No trailing newline: `writeLine` adds it.)
const oom_response_line = oom_response_prefix ++ "null" ++ oom_response_suffix;
/// The same line split around its id, so `DispatchTask.run` can splice in the id bytes it copied
/// into the task before the allocation failed (a client's pending id then resolves) -- still with no
/// allocation.
const oom_response_prefix = "{\"jsonrpc\":\"2.0\",\"id\":";
const oom_response_suffix = ",\"error\":{\"code\":-32603,\"message\":\"Internal error: out of memory\"}}";

/// The largest request line the loop accepts, and the largest PreToolUse hook input `scope-check`
/// reads: one bound, so a call the server would accept is never denied by the hook for its size.
pub const max_request_bytes: usize = 16 * 1024 * 1024;

pub const Annotations = struct {
    read_only: bool = false,
    destructive: bool = false,
    /// Whether `notifications/cancelled` (and EOF) can interrupt the call. `runs_to_completion`: the
    /// call ignores the notification and always gets its response written (a cancelled WAIT returns
    /// nothing and drops its response; a call that mutates state, or whose effect has happened by
    /// the time a cancel could land, runs to completion or refusal). Unrelated to `lock`.
    cancel: Cancelability = .cancelable,
    /// Whether the loop serializes the call against every other `.root` call sharing its `root`
    /// argument's lock key (docs/server.md "The protocol loop"). `.root` requires `Args` to carry a
    /// non-optional `root: []const u8` with no default -- `def` refuses to compile otherwise.
    lock: Locking = .none,

    pub const Cancelability = enum { cancelable, runs_to_completion };
    pub const Locking = enum { none, root };
};

/// Cooperative cancellation for one in-flight `tools/call`. A `cancelable` handler is expected to poll
/// `isRequested` at points where waiting further is pointless and return promptly when it turns
/// true; a `runs_to_completion` handler is free to ignore it; it is never armed for one at all
/// (docs/server.md: "ends waiting, never a write").
pub const Cancel = struct {
    /// One atomic word, not two: `stop` and `drop` are set together, so a reader that observes
    /// "please stop" can never see a torn state where "should the response be dropped" has not
    /// caught up yet (two separate atomics -- `stop.store` then `drop.store` -- left exactly that
    /// window open: a handler could poll `isRequested`, see `stop` already true, return, and race
    /// `handleOne`'s `shouldDropResponse` check against a `drop` store that had not landed yet.
    /// Measured as a rare, real flake in "notifications/cancelled ... its response is dropped").
    const State = enum(u8) {
        none = 0,
        /// "Please stop": armed by EITHER an explicit `notifications/cancelled` naming this call,
        /// or stdin EOF (docs/server.md: EOF "cancels in-flight waits" -- ends the WAITING, so
        /// `serve` does not sit through a call's own deadline before it can return). A handler
        /// polls `isRequested` for this.
        stop = 1,
        /// Armed only by an explicit `notifications/cancelled` -- the client said, per JSON-RPC,
        /// that it no longer wants an answer, so the loop drops the response outright regardless
        /// of what the handler returns. EOF alone never reaches this state: the whole point of
        /// letting a non-write call run to its own conclusion after EOF (rather than the harder
        /// "kill everything now") is that a call which finishes anyway still gets answered -- only
        /// a call that is STILL an actual wait when `serve` returns has nothing to answer with.
        stop_and_drop = 2,
    };
    state: std.atomic.Value(State) = .init(.none),

    pub fn isRequested(self: *const Cancel) bool {
        return self.state.load(.acquire) != .none;
    }

    /// EOF's version: never downgrades an already-armed `stop_and_drop` (an explicit cancellation
    /// that raced ahead of EOF) back to a plain `stop` -- the compare-exchange only transitions
    /// from `.none`, so any later call once either state is set is a harmless no-op.
    fn requestStop(self: *Cancel) void {
        _ = self.state.cmpxchgStrong(.none, .stop, .release, .monotonic);
    }

    fn requestStopAndDrop(self: *Cancel) void {
        self.state.store(.stop_and_drop, .release);
    }

    fn shouldDropResponse(self: *const Cancel) bool {
        return self.state.load(.acquire) == .stop_and_drop;
    }
};

/// What a tool handler returns: text for the single content block every result carries (server.md
/// "Results are JSON in one text content block"), and whether the call counts as `isError`.
pub const Outcome = struct {
    text: []const u8,
    is_error: bool = false,

    pub fn ok(text: []const u8) Outcome {
        return .{ .text = text, .is_error = false };
    }
    pub fn err(text: []const u8) Outcome {
        return .{ .text = text, .is_error = true };
    }
};

// ── result text: every string a result carries is valid UTF-8 ─────────────────────────────────────
//
// docs/server.md "Results are JSON in one text content block". JSON text is UTF-8 (RFC 8259 s8.1), and
// std.json's Stringify writes a `[]const u8` that fails `utf8ValidateSlice` as an ARRAY OF INTEGERS
// (lib/std/json/Stringify.zig, the `.slice` branch) -- a different JSON type in the same field, with
// nothing saying so. Bytes from outside the process (a file, a filename, a process's output, git's
// output) can be anything, so a result never reaches Stringify with one: content retrieval carries its
// exact bytes as `encoding: utf8 | base64` (`encodeContent`), and everything read by a person or a
// model has each invalid sequence replaced by U+FFFD and says so with `lossy: true` (`jsonText`).

/// How a content-retrieval field carries its bytes: as themselves when they are valid UTF-8, else as
/// standard base64 (RFC 4648 s4 alphabet with padding -- not the URL-safe variant).
pub const Encoding = enum { utf8, base64 };

pub const EncodedContent = struct { text: []const u8, encoding: Encoding };

/// `bytes` carried exactly: themselves when valid UTF-8, else their standard base64.
pub fn encodeContent(arena: Allocator, bytes: []const u8) Allocator.Error!EncodedContent {
    if (std.unicode.utf8ValidateSlice(bytes)) return .{ .text = bytes, .encoding = .utf8 };
    return .{ .text = try base64Encode(arena, bytes), .encoding = .base64 };
}

/// Standard (RFC 4648 s4) padded base64 of `bytes`.
pub fn base64Encode(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const enc = std.base64.standard.Encoder;
    const out = try arena.alloc(u8, enc.calcSize(bytes.len));
    return enc.encode(out, bytes);
}

/// `bytes` with every ill-formed UTF-8 sequence replaced by U+FFFD, by the Unicode "maximal subpart"
/// rule (std.unicode.fmtUtf8, the WHATWG decoder's behaviour); null when `bytes` is already valid.
pub fn utf8Lossy(arena: Allocator, bytes: []const u8) Allocator.Error!?[]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return null;
    return try arena.print("{f}", .{std.unicode.fmtUtf8(bytes)});
}

/// Truncates `bytes` to at most `max` bytes without splitting a UTF-8 sequence: a cut that lands
/// inside a multi-byte character backs off to that character's lead byte.
pub fn utf8Prefix(bytes: []const u8, max: usize) []const u8 {
    if (bytes.len <= max) return bytes;
    var cut = max;
    var back: usize = 0;
    while (cut > 0 and back < 3 and (bytes[cut] & 0xC0) == 0x80) : (back += 1) cut -= 1;
    // `bytes[cut]` is now a lead byte (or ASCII, or we gave up after 3 continuation bytes). If the
    // sequence it starts would run past `max`, cut before it; otherwise the original cut was whole.
    if ((bytes[cut] & 0xC0) == 0x80) return bytes[0..max];
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[cut]) catch return bytes[0..max];
    return if (cut + seq_len > max) bytes[0..cut] else bytes[0..max];
}

/// `bytes` -- a capture that a byte limit cut at its END -- without a trailing multi-byte sequence the
/// cut left incomplete, so the cut itself is never reported as `lossy`.
pub fn utf8CutTail(bytes: []const u8) []const u8 {
    var i = bytes.len;
    var seen: usize = 0;
    while (i > 0 and seen < 4) : (seen += 1) {
        i -= 1;
        if ((bytes[i] & 0xC0) == 0x80) continue;
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return bytes;
        return if (i + n > bytes.len) bytes[0..i] else bytes;
    }
    return bytes;
}

/// `bytes` -- a tail whose START a byte limit cut -- without the (at most 3) continuation bytes of a
/// character whose lead byte was cut away.
pub fn utf8CutHead(bytes: []const u8) []const u8 {
    var i: usize = 0;
    while (i < bytes.len and i < 3 and (bytes[i] & 0xC0) == 0x80) i += 1;
    return bytes[i..];
}

/// What `sanitizeUtf8` did.
pub const Sanitized = struct {
    /// At least one string was replaced.
    replaced: bool = false,
    /// At least one replaced string had no enclosing struct declaring `lossy: bool` to report it.
    unflagged: bool = false,
};

/// Replaces, in place, every `[]const u8` reachable from `ptr` that is not valid UTF-8 with its
/// `utf8Lossy` form (a slice holding a replaced element is re-allocated from `arena`; nothing is
/// written through the original memory). Every struct on the path to a replaced string that declares
/// a `lossy: bool` field has it set, so `lossy: true` on a record means some string within it, at any
/// depth, is not the bytes that were read. Walks structs, tagged unions, optionals, slices and arrays;
/// any other pointer is a compile error, since the walk could not see what it points at.
///
/// The walk's accepted set is exactly `std.json.Stringify`'s, since the only reason to walk a value is
/// to serialize it afterwards. Scalars it cannot carry text through -- ints, floats, bools, enums, enum
/// literals, ERROR VALUES, vectors of scalars -- are left alone: Stringify writes an enum, an enum
/// literal and an error value as `@tagName`/`@errorName`, a Zig identifier, and Zig source is UTF-8, so
/// the name is always valid. What is refused is refused because Stringify refuses it too (an error
/// UNION, a `type`, a function, an opaque, a frame), so a refused value could never have been
/// serialized and the fix is the type, not the walk -- each message says which.
pub fn sanitizeUtf8(arena: Allocator, ptr: anytype) Allocator.Error!Sanitized {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    return sanitizeWalk(T, arena, ptr);
}

fn sanitizeWalk(comptime T: type, arena: Allocator, p: *T) Allocator.Error!Sanitized {
    switch (@typeInfo(T)) {
        // Scalars Stringify cannot carry text through. An `.@"enum"`, an `.enum_literal` and an
        // `.error_set` become `@tagName`/`@errorName` -- a Zig identifier out of UTF-8 source, so
        // always valid UTF-8 and never a replacement candidate.
        .bool, .int, .float, .@"enum", .void, .null, .comptime_int, .comptime_float, .enum_literal, .error_set => return .{},
        .optional => |o| {
            if (p.*) |v| {
                var inner = v;
                const r = try sanitizeWalk(o.child, arena, &inner);
                if (r.replaced) p.* = inner;
                return r;
            }
            return .{};
        },
        .array => |a| {
            if (a.child == u8) @compileError("sanitizeUtf8: a fixed-size byte array cannot hold a replacement: " ++ @typeName(T));
            var acc: Sanitized = .{};
            for (&p.*) |*e| {
                const r = try sanitizeWalk(a.child, arena, e);
                acc.replaced = acc.replaced or r.replaced;
                acc.unflagged = acc.unflagged or r.unflagged;
            }
            return acc;
        },
        .pointer => |info| {
            if (info.size != .slice or info.sentinel_ptr != null)
                @compileError("sanitizeUtf8: only plain slices are walked, not " ++ @typeName(T));
            if (info.child == u8) {
                const fixed = try utf8Lossy(arena, p.*) orelse return .{};
                p.* = fixed;
                return .{ .replaced = true, .unflagged = true };
            }
            var acc: Sanitized = .{};
            var copy: ?[]info.child = null;
            for (p.*, 0..) |elem, i| {
                var e = elem;
                const r = try sanitizeWalk(info.child, arena, &e);
                if (!r.replaced) continue;
                if (copy == null) copy = try arena.dupe(info.child, p.*);
                copy.?[i] = e;
                acc.replaced = true;
                acc.unflagged = acc.unflagged or r.unflagged;
            }
            if (copy) |c| p.* = c;
            return acc;
        },
        .@"struct" => |s| {
            var acc: Sanitized = .{};
            inline for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
                if (!attrs.@"comptime") {
                    const r = try sanitizeWalk(F, arena, &@field(p.*, name));
                    acc.replaced = acc.replaced or r.replaced;
                    acc.unflagged = acc.unflagged or r.unflagged;
                }
            }
            if (comptime (@hasField(T, "lossy") and @FieldType(T, "lossy") == bool)) {
                if (acc.replaced) {
                    p.lossy = true;
                    acc.unflagged = false;
                }
            }
            return acc;
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("sanitizeUtf8: an untagged union cannot be walked: " ++ @typeName(T));
            switch (p.*) {
                inline else => |*payload| return sanitizeWalk(@TypeOf(payload.*), arena, payload),
            }
        },
        .vector => |v| {
            // Stringify writes a vector as an array. A vector element can only be a bool, an int, a
            // float or a pointer, so a vector of scalars holds no text at all -- nothing to walk.
            if (@typeInfo(v.child) == .pointer)
                @compileError("sanitizeUtf8: a vector of pointers cannot be walked, since a vector element is not addressable and the walk could not replace what it points at: " ++ @typeName(T));
            return .{};
        },
        // Refused because Stringify refuses it too: there is no value here that could have reached the
        // wire, so the fix is the type, not the walk.
        .error_union => @compileError("sanitizeUtf8: an error union has no JSON form -- std.json.Stringify refuses it too; unwrap it first (`v catch |e| e` gives a payload-or-error value the walk does accept): " ++ @typeName(T)),
        else => @compileError("sanitizeUtf8: cannot walk " ++ @typeName(T) ++ " -- std.json.Stringify has no wire form for it either, so the value could not be serialized once walked"),
    }
}

/// A tool result's JSON text: `value` (copied, never modified) with every string made valid UTF-8 by
/// `sanitizeUtf8`, then serialized -- so no field is ever Stringify's integer-array fallback.
pub fn jsonText(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var copy = value;
    _ = try sanitizeUtf8(arena, &copy);
    return std.json.Stringify.valueAlloc(arena, copy, .{}) catch return error.OutOfMemory;
}

/// `jsonText` as a successful result.
pub fn jsonOk(arena: Allocator, value: anytype) Outcome {
    return Outcome.ok(jsonText(arena, value) catch return Outcome.err("oom"));
}

/// `jsonText` as an `isError` result.
pub fn jsonErr(arena: Allocator, value: anytype) Outcome {
    return Outcome.err(jsonText(arena, value) catch return Outcome.err("oom"));
}

/// One entry of a caller-supplied verb table, parameterized on the context type every handler
/// receives (a server's own state -- `*MyServer`, or `void` for a stateless tool). Build one with
/// `def`, never by hand: `def` is what keeps `schema` and the handler's argument type from
/// disagreeing.
pub fn Tool(comptime Ctx: type) type {
    return struct {
        name: []const u8,
        description: []const u8,
        annotations: Annotations = .{},
        /// A complete JSON Schema object (`{"type":"object","properties":{...},"required":[...],
        /// "additionalProperties":false}`), computed at comptime by `def` from the handler's
        /// argument type.
        schema: []const u8,
        call: *const fn (ctx: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: Value, out: *std.ArrayList(u8), cancel: *const Cancel) Allocator.Error!bool,
    };
}

/// Builds one `Tool(Ctx)` from a typed handler. `Args` must be a plain struct (nesting allowed);
/// supported field types are `bool`, any integer, a float, `[]const u8`, an enum (rendered as a JSON
/// string enum), an optional of any supported type (which also accepts JSON `null`), a slice of any
/// supported type, another such struct, or a `union(enum)` of supported payloads (wire forms:
/// `unionSchema`). Anything else is a compile error naming the offending type, since a schema this
/// module cannot express for a type it also cannot parse would silently disagree with itself.
///
/// The handler's first parameter is the server's `Ctx`, whether or not the tool reads it.
/// `annotations.lock == .root` is a compile error
/// unless `Args` has a non-optional `root: []const u8` with no default: the loop locks on that
/// argument before the handler runs, so a tool without one would silently take no lock.
pub fn def(
    comptime Ctx: type,
    comptime Args: type,
    comptime name: []const u8,
    description: []const u8,
    comptime annotations: Annotations,
    comptime handler: anytype,
) Tool(Ctx) {
    comptime {
        const HandlerCtx = @typeInfo(@TypeOf(handler)).@"fn".param_types[0].?;
        if (HandlerCtx != Ctx)
            @compileError("mcp.def: handler `" ++ name ++ "` takes " ++ @typeName(HandlerCtx) ++ " as its first parameter; expected " ++ @typeName(Ctx));
        if (annotations.lock == .root) requireRootArg(Args, name);
    }
    const Wrap = struct {
        fn call(ctx: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: Value, out: *std.ArrayList(u8), cancel: *const Cancel) Allocator.Error!bool {
            const parsed = switch (try parseArgsStrict(Args, arena, args)) {
                .ok => |v| v,
                .err => |msg| {
                    try out.print(gpa, "invalid arguments: {s}", .{msg});
                    return true;
                },
            };
            const outcome = handler(ctx, gpa, io, arena, parsed, cancel);
            try out.appendSlice(gpa, outcome.text);
            return outcome.is_error;
        }
    };
    return .{
        .name = name,
        .description = description,
        .annotations = annotations,
        .schema = comptime schemaFor(Args),
        .call = Wrap.call,
    };
}

/// Compile error unless `Args` has a required (no default), non-optional string field `root` -- what
/// a `lock = .root` tool's lock key is read from.
fn requireRootArg(comptime Args: type, comptime tool: []const u8) void {
    const info = @typeInfo(Args).@"struct";
    for (info.field_names, info.field_types, info.field_attrs) |field, F, attrs| {
        if (!std.mem.eql(u8, field, "root")) continue;
        if (F != []const u8 or attrs.default_value_ptr != null)
            @compileError("mcp.def: `" ++ tool ++ "` locks on `root`, which must be a required `[]const u8` (no default, not optional); it is " ++ @typeName(F));
        return;
    }
    @compileError("mcp.def: `" ++ tool ++ "` has lock = .root but its Args has no `root` field");
}

/// The JSON Schema `def` derives for `Args`. Exported so a caller can assert its own schema
/// expectations directly, or build a tool table entry by hand for a shape `def` cannot express.
/// Built only from `++`-joined single-line literals and `escapeJson`'d names, so it never carries a
/// raw newline byte (`tools/list` splices it into one JSON-RPC line unre-encoded).
pub fn schemaFor(comptime Args: type) []const u8 {
    return comptime objectSchema(Args);
}

fn escapeJson(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (s) |c| {
            out = out ++ switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\n' => "\\n",
                '\t' => "\\t",
                else => &[_]u8{c},
            };
        }
        return out;
    }
}

fn typeSchema(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .bool => "{\"type\":\"boolean\"}",
        // The width's range is advertised because `parseValue` enforces it.
        .int => std.fmt.comptimePrint("{{\"type\":\"integer\",\"minimum\":{d},\"maximum\":{d}}}", .{ std.math.minInt(T), std.math.maxInt(T) }),
        .float => "{\"type\":\"number\"}",
        // `parseValue` takes JSON `null` for any optional, so the schema says so: without the null
        // arm a `?T` field with no default -- required to appear, and `null` its only way to say
        // "none" -- would advertise no value a caller could send for "none".
        .optional => |o| "{\"anyOf\":[" ++ typeSchema(o.child) ++ ",{\"type\":\"null\"}]}",
        .@"enum" => |e| blk: {
            var s: []const u8 = "{\"type\":\"string\",\"enum\":[";
            inline for (e.field_names, 0..) |name, i| {
                if (i != 0) s = s ++ ",";
                s = s ++ "\"" ++ escapeJson(name) ++ "\"";
            }
            break :blk s ++ "]}";
        },
        .pointer => |p| blk: {
            if (p.size == .slice and p.child == u8) break :blk "{\"type\":\"string\"}";
            if (p.size == .slice) break :blk "{\"type\":\"array\",\"items\":" ++ typeSchema(p.child) ++ "}";
            @compileError("mcp.schemaFor: unsupported pointer type " ++ @typeName(T));
        },
        .@"struct" => objectSchema(T),
        .@"union" => unionSchema(T),
        else => @compileError("mcp.schemaFor: unsupported argument type " ++ @typeName(T)),
    };
}

// ── tagged unions: one wire representation, read by both the schema and the parser ───────────────
// A `union(enum)` is EXTERNALLY tagged, std.json's own representation: `{"<tag>": <payload>}`, an
// object with exactly one key. Two refinements keep common shapes short, each a pure function of the
// type so `unionSchema` and `parseUnion` read the same facts:
//
//   * a `void` variant is its bare tag string (`"start"`, not std.json's `{"start":{}}`), so a union
//     of only void variants has exactly an enum's wire shape;
//   * a union may name ONE variant as its untagged form with `pub const mcp_untagged = .<tag>;`, whose
//     payload is then written bare (`"verbatim"` beside `{"path": "/abs"}`). That payload may not be
//     an object-shaped type (a struct or union) or an optional, and the union may then have no void
//     variant, so every JSON value still selects at most one variant: an object is always a tagged
//     form, and a non-object is always the untagged or a void form, never both.
//
// Rejected: an internal discriminator (`{"kind": "<tag>", ...payload}`). It cannot carry a non-struct
// payload without inventing a field name for it, and exe_run's ruled contract (docs/server.md: an
// argument is "a string, passed verbatim, or `{path: ...}`") is already the external form.

/// The name of `T`'s untagged variant (`mcp_untagged`), or null.
fn untaggedName(comptime T: type) ?[]const u8 {
    if (!@hasDecl(T, "mcp_untagged")) return null;
    return @tagName(T.mcp_untagged);
}

const VariantForm = enum { void_string, untagged, keyed };

/// How variant `name` of `T` is written. Also the one place a union this representation cannot keep
/// unambiguous is refused, as a compile error naming the type.
fn variantForm(comptime T: type, comptime name: []const u8) VariantForm {
    const info = @typeInfo(T).@"union";
    if (info.tag_type == null) @compileError("mcp: bare union " ++ @typeName(T) ++ " has no wire form; declare it union(enum)");
    const untagged = untaggedName(T);
    if (untagged) |u| {
        var found = false;
        for (info.field_names, info.field_types) |fname, F| {
            if (F == void) @compileError("mcp: union " ++ @typeName(T) ++ " declares mcp_untagged, so its void variant ." ++ fname ++ " could not be told from the untagged payload");
            if (std.mem.eql(u8, fname, u)) {
                found = true;
                switch (@typeInfo(F)) {
                    .@"struct", .@"union", .optional => @compileError("mcp: " ++ @typeName(T) ++ ".mcp_untagged names ." ++ u ++ ", whose payload " ++ @typeName(F) ++ " is object-shaped or nullable and so could not be told from a tagged form"),
                    else => {},
                }
            }
        }
        if (!found) @compileError("mcp: " ++ @typeName(T) ++ ".mcp_untagged names ." ++ u ++ ", which is not a variant");
    }
    for (info.field_names, info.field_types) |fname, F| {
        if (!std.mem.eql(u8, fname, name)) continue;
        if (F == void) return .void_string;
        if (untagged != null and std.mem.eql(u8, untagged.?, name)) return .untagged;
        return .keyed;
    }
    @compileError("mcp: " ++ @typeName(T) ++ " has no variant ." ++ name);
}

/// `"a", "b"` over the variants of `T` written in `form`.
fn variantList(comptime T: type, comptime form: VariantForm) []const u8 {
    var s: []const u8 = "";
    for (@typeInfo(T).@"union".field_names) |name| {
        if (variantForm(T, name) != form) continue;
        if (s.len != 0) s = s ++ ", ";
        s = s ++ "\"" ++ name ++ "\"";
    }
    return s;
}

/// What a JSON value of type `T` looks like, in words, for a union's refusal message.
fn kindPhrase(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .bool => "a boolean",
        .int => "an integer",
        .float => "a number",
        .@"enum" => "one of " ++ enumTagList(T),
        .pointer => |p| if (p.child == u8) "a string" else "an array",
        else => @compileError("mcp: no kind phrase for " ++ @typeName(T)),
    };
}

/// Every form `T` accepts, in words: `one of "start", "end", or an object with exactly one key, one
/// of "offset"`.
fn unionExpectation(comptime T: type) []const u8 {
    var parts: []const u8 = "";
    const voids = variantList(T, .void_string);
    if (voids.len != 0) parts = "one of " ++ voids;
    if (untaggedName(T)) |u| {
        parts = kindPhrase(@FieldType(T, u));
    }
    const keyed = variantList(T, .keyed);
    if (keyed.len != 0) {
        if (parts.len != 0) parts = parts ++ ", or ";
        parts = parts ++ "an object with exactly one key, one of " ++ keyed;
    }
    return parts;
}

/// `oneOf` over `T`'s variant forms (`variantForm`): one string-enum entry for every void variant
/// together, the untagged payload's own schema, and per keyed variant an object whose single required
/// property is the tag. The entries are pairwise exclusive (distinct JSON kinds, or objects each
/// requiring a different sole key), so `oneOf` states exactly what `parseUnion` accepts.
fn unionSchema(comptime T: type) []const u8 {
    const info = @typeInfo(T).@"union";
    var entries: []const u8 = "";
    var count: usize = 0;
    var voids_emitted = false;
    for (info.field_names, info.field_types) |name, F| {
        var entry: []const u8 = "";
        switch (variantForm(T, name)) {
            .void_string => {
                if (voids_emitted) continue;
                voids_emitted = true;
                var tags: []const u8 = "";
                for (info.field_names, info.field_types) |g_name, G| {
                    if (G != void) continue;
                    if (tags.len != 0) tags = tags ++ ",";
                    tags = tags ++ "\"" ++ escapeJson(g_name) ++ "\"";
                }
                entry = "{\"type\":\"string\",\"enum\":[" ++ tags ++ "]}";
            },
            .untagged => entry = typeSchema(F),
            .keyed => {
                const key = "\"" ++ escapeJson(name) ++ "\"";
                entry = "{\"type\":\"object\",\"properties\":{" ++ key ++ ":" ++ typeSchema(F) ++ "},\"required\":[" ++ key ++ "],\"additionalProperties\":false}";
            },
        }
        if (count != 0) entries = entries ++ ",";
        entries = entries ++ entry;
        count += 1;
    }
    if (count == 0) @compileError("mcp: union " ++ @typeName(T) ++ " has no variants");
    if (count == 1) return entries;
    return "{\"oneOf\":[" ++ entries ++ "]}";
}

fn objectSchema(comptime T: type) []const u8 {
    const info = @typeInfo(T).@"struct";
    var props: []const u8 = "";
    var required: []const u8 = "";
    var first_req = true;
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, F, attrs, i| {
        if (i != 0) props = props ++ ",";
        props = props ++ "\"" ++ escapeJson(name) ++ "\":" ++ typeSchema(F);
        // Required iff std.json's own `fillDefaultStructValues` (std/json/static.zig) would refuse
        // to fill it when absent -- which is ANY field with no default value, optional-TYPED or
        // not (review finding 13, 01M2JCA4H). A `?T` field is genuinely optional to a CALLER only
        // when it also carries `= null`; `?T` alone is a nullable, still-required field, and the
        // schema must say so or a client that trusts it gets an unexplained "MissingField".
        if (attrs.default_value_ptr == null) {
            if (!first_req) required = required ++ ",";
            first_req = false;
            required = required ++ "\"" ++ escapeJson(name) ++ "\"";
        }
    }
    return "{\"type\":\"object\",\"properties\":{" ++ props ++ "},\"required\":[" ++ required ++ "],\"additionalProperties\":false}";
}

// ── the strict argument parser (finding 22, 01M2JFWYJ) ────────────────────────────────────────────
// docs/server.md's invariant is "validation and schema cannot disagree", but std.json's own parser
// (std/json/static.zig) does not honor it: it accepts an integer for an enum field and a JSON
// `null` for a non-optional field's slot in some paths, neither of which `schemaFor`'s derived
// schema advertises, and a parse failure names only `@errorName` ("MissingField",
// "InvalidEnumTag"), never which field. `parseValue`/`parseStruct` below walk `Args` against the
// raw `std.json.Value` themselves, MIRRORING `typeSchema`/`objectSchema`'s own reflection --  the
// same `@typeInfo` cases, in the same order, and the identical `attrs.default_value_ptr == null`
// test for "required" (finding 13, 01M2JCA4H) -- so the accepted shape and the advertised schema
// share one type walk and cannot drift the way finding 22 found them to.
//
// Ruled (01M2JFWYJ, orchestrator): this REPLACES `std.json.parseFromValue` in `def`'s call wrapper
// outright, not an opt-in "strict" mode -- an opt-in would leave some tools disagreeing with their
// own schema while others didn't, which is exactly what the invariant above forbids for every tool.

/// Renders one JSON value's kind and (for scalars) its content, for an error message naming what
/// was actually received -- `"null"`, `"true"`, `3`, `"foo"`, `"an array"`, `"an object"`. Never
/// the full contents of an array/object, and a string or number is cut at `describe_max_bytes`:
/// a value large enough to misparse is also too large to usefully echo back whole.
pub const describe_max_bytes: usize = 64;

/// `s` cut at `describe_max_bytes` (never inside a UTF-8 sequence), with `...` marking a cut.
fn capped(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const head = utf8Prefix(s, describe_max_bytes);
    if (head.len == s.len) return s;
    return arena.print("{s}...", .{head});
}

fn describeValue(arena: Allocator, v: Value) Allocator.Error![]const u8 {
    return switch (v) {
        .null => "null",
        .bool => |b| if (b) "true" else "false",
        .integer => |n| try arena.print("{d}", .{n}),
        .float => |f| try arena.print("{d}", .{f}),
        .number_string => |s| try capped(arena, s),
        .string => |s| try arena.print("\"{s}\"", .{try capped(arena, s)}),
        .array => "an array",
        .object => "an object",
    };
}

/// Builds one refusal message, `"<path>: <fmt>"` (or bare `<fmt>` at the root, where `path` is
/// empty) -- formatted exactly once, at the point of failure; every enclosing call in
/// `parseValue`/`parseStruct` propagates the string unchanged rather than re-wrapping it.
fn errAt(arena: Allocator, path: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
    const msg = try arena.print(fmt, args);
    if (path.len == 0) return msg;
    return arena.print("{s}: {s}", .{ path, msg });
}

fn childPath(arena: Allocator, path: []const u8, field_name: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0) return field_name;
    return arena.print("{s}.{s}", .{ path, field_name });
}

fn indexPath(arena: Allocator, path: []const u8, i: usize) Allocator.Error![]const u8 {
    return arena.print("{s}[{d}]", .{ path, i });
}

/// `"tag1", "tag2", "tag3"` -- comptime-only (its whole body is `++` concatenation, which needs
/// comptime-known operands); every call site forces evaluation with `comptime enumTagList(T)`
/// rather than relying on this pure-comptime body being folded automatically from a runtime caller
/// (`parseValue` calls it from a run path per real `tools/call`).
fn enumTagList(comptime T: type) []const u8 {
    const e = @typeInfo(T).@"enum";
    var s: []const u8 = "";
    for (e.field_names, 0..) |name, i| {
        if (i != 0) s = s ++ ", ";
        s = s ++ "\"" ++ name ++ "\"";
    }
    return s;
}

/// `parseValue`/`parseStruct`'s return shape: a value of `T`, or an already-fully-formatted
/// refusal from `errAt` (never re-wrapped by a caller).
fn ParseResult(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

/// Parses one JSON `value` as `T`, per `path`, walking the identical `@typeInfo(T)` cases
/// `typeSchema` advertises a schema for (a compile error for anything else, same as there). Every
/// branch requires the JSON kind its schema promises: an enum only a member string (never an
/// integer), a bool only `.bool`, an int only `.integer` (then range-checked), a float `.float` or
/// `.integer`, `[]const u8` only `.string`, a slice only `.array` (each element re-walked with an
/// indexed path), a struct only `.object` (`parseStruct`, below). A non-optional `T` therefore
/// refuses a JSON `null` FOR FREE: `null`'s tag matches none of those, so every branch but
/// `.optional` falls through to its own "expected <kind>, got null" refusal -- `.optional` is the
/// only branch that special-cases `.null` at all.
fn parseValue(comptime T: type, arena: Allocator, path: []const u8, value: Value) Allocator.Error!ParseResult(T) {
    switch (@typeInfo(T)) {
        .bool => {
            if (value != .bool) return .{ .err = try errAt(arena, path, "expected a boolean, got {s}", .{try describeValue(arena, value)}) };
            return .{ .ok = value.bool };
        },
        .int => {
            // std.json keeps an integer literal outside i64 as a `number_string` (a `u64` field's
            // top half, 2^63..2^64-1, arrives that way), so parse it at the field's own width.
            const n: i128 = switch (value) {
                .integer => |n| n,
                .number_string => |digits| std.fmt.parseInt(i128, digits, 10) catch |e| switch (e) {
                    error.Overflow => return .{ .err = try errAt(arena, path, "out of range for {s}: got {s}", .{ @typeName(T), try capped(arena, digits) }) },
                    error.InvalidCharacter => return .{ .err = try errAt(arena, path, "expected an integer, got {s}", .{try describeValue(arena, value)}) },
                },
                else => return .{ .err = try errAt(arena, path, "expected an integer, got {s}", .{try describeValue(arena, value)}) },
            };
            if (n < std.math.minInt(T) or n > std.math.maxInt(T)) {
                return .{ .err = try errAt(arena, path, "out of range for {s}: got {d}", .{ @typeName(T), n }) };
            }
            return .{ .ok = @intCast(n) };
        },
        .float => {
            const num: f64 = switch (value) {
                .float => |x| x,
                .integer => |n| @floatFromInt(n),
                else => return .{ .err = try errAt(arena, path, "expected a number, got {s}", .{try describeValue(arena, value)}) },
            };
            return .{ .ok = @floatCast(num) };
        },
        .optional => |o| {
            if (value == .null) return .{ .ok = null };
            return switch (try parseValue(o.child, arena, path, value)) {
                .ok => |v| .{ .ok = v },
                .err => |e| .{ .err = e },
            };
        },
        .@"enum" => |e| {
            const tags = comptime enumTagList(T);
            if (value != .string) return .{ .err = try errAt(arena, path, "expected one of {s}, got {s}", .{ tags, try describeValue(arena, value) }) };
            inline for (e.field_names) |name| {
                if (std.mem.eql(u8, name, value.string)) return .{ .ok = @field(T, name) };
            }
            return .{ .err = try errAt(arena, path, "expected one of {s}, got {s}", .{ tags, try describeValue(arena, value) }) };
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                if (value != .string) return .{ .err = try errAt(arena, path, "expected a string, got {s}", .{try describeValue(arena, value)}) };
                return .{ .ok = value.string };
            }
            if (p.size == .slice) {
                if (value != .array) return .{ .err = try errAt(arena, path, "expected an array, got {s}", .{try describeValue(arena, value)}) };
                var list: std.ArrayList(p.child) = .empty;
                for (value.array.items, 0..) |item, i| {
                    const elem_path = try indexPath(arena, path, i);
                    switch (try parseValue(p.child, arena, elem_path, item)) {
                        .ok => |v| try list.append(arena, v),
                        .err => |e| return .{ .err = e },
                    }
                }
                return .{ .ok = try list.toOwnedSlice(arena) };
            }
            @compileError("mcp.parseValue: unsupported pointer type " ++ @typeName(T));
        },
        .@"struct" => return parseStruct(T, arena, path, value),
        .@"union" => return parseUnion(T, arena, path, value),
        else => @compileError("mcp.parseValue: unsupported argument type " ++ @typeName(T)),
    }
}

/// True when `value` is the JSON kind `T` parses from, so a mismatch on a union's untagged payload is
/// refused with the union's whole expectation rather than just the payload's own.
fn kindMatches(comptime T: type, value: Value) bool {
    return switch (@typeInfo(T)) {
        .bool => value == .bool,
        .int => value == .integer or value == .number_string,
        .float => value == .integer or value == .float,
        .@"enum" => value == .string,
        .pointer => |p| if (p.child == u8) value == .string else value == .array,
        else => @compileError("mcp: no JSON kind for " ++ @typeName(T)),
    };
}

/// Parses one JSON `value` as the `union(enum)` `T`, per the forms `unionSchema` advertises
/// (`variantForm`). An object must have exactly one key -- none is a missing tag, two or more is
/// refused, a key naming no keyed variant is an unknown tag -- and its value is walked by `parseValue`
/// under `path.<tag>`, so a payload key foreign to the chosen variant is `parseStruct`'s own "unknown
/// field" at `path.<tag>.<key>`. A string names a void variant; any other non-object is the untagged
/// variant's payload. A form used for the wrong variant (`{"start": {}}` for a void one, `"offset"`
/// for a keyed one) is refused saying which form that variant takes.
fn parseUnion(comptime T: type, arena: Allocator, path: []const u8, value: Value) Allocator.Error!ParseResult(T) {
    const info = @typeInfo(T).@"union";
    const expectation = comptime unionExpectation(T);
    const keyed = comptime variantList(T, .keyed);
    if (value == .object) {
        const obj = value.object;
        if (keyed.len == 0) return .{ .err = try errAt(arena, path, "expected {s}, got an object", .{expectation}) };
        if (obj.count() == 0) return .{ .err = try errAt(arena, path, "missing variant tag: expected exactly one key, one of {s}", .{keyed}) };
        if (obj.count() > 1) return .{ .err = try errAt(arena, path, "expected exactly one variant key, one of {s}, got {d} keys", .{ keyed, obj.count() }) };
        var it = obj.iterator();
        const kv = it.next().?;
        const tag_path = try childPath(arena, path, kv.key_ptr.*);
        inline for (info.field_names, info.field_types) |name, F| {
            if (std.mem.eql(u8, name, kv.key_ptr.*)) {
                switch (comptime variantForm(T, name)) {
                    .void_string => return .{ .err = try errAt(arena, tag_path, "\"{s}\" takes no payload; write it as the string \"{s}\"", .{ name, name }) },
                    .untagged => return .{ .err = try errAt(arena, tag_path, "\"{s}\" is written bare, never as a key; expected {s}", .{ name, expectation }) },
                    .keyed => return switch (try parseValue(F, arena, tag_path, kv.value_ptr.*)) {
                        .ok => |v| .{ .ok = @unionInit(T, name, v) },
                        .err => |e| .{ .err = e },
                    },
                }
            }
        }
        return .{ .err = try errAt(arena, tag_path, "unknown variant tag; expected one of {s}", .{keyed}) };
    }
    if (value == .string and comptime variantList(T, .void_string).len != 0) {
        inline for (info.field_names) |name| {
            if (std.mem.eql(u8, name, value.string)) {
                switch (comptime variantForm(T, name)) {
                    .void_string => return .{ .ok = @unionInit(T, name, {}) },
                    else => return .{ .err = try errAt(arena, path, "\"{s}\" carries a payload; write it as {{\"{s}\": ...}}", .{ name, name }) },
                }
            }
        }
    }
    if (comptime untaggedName(T)) |u| {
        const P = @FieldType(T, u);
        if (kindMatches(P, value)) return switch (try parseValue(P, arena, path, value)) {
            .ok => |v| .{ .ok = @unionInit(T, u, v) },
            .err => |e| .{ .err = e },
        };
    }
    return .{ .err = try errAt(arena, path, "expected {s}, got {s}", .{ expectation, try describeValue(arena, value) }) };
}

/// Parses one JSON object `value` as `T`, per `path`. A field present in the JSON (even as
/// explicit `null`) is walked by `parseValue`; a field absent from the JSON uses its Zig default
/// when it has one, or refuses "missing required field" when it does not -- the SAME
/// `attrs.default_value_ptr == null` test `objectSchema` uses to decide `required` (finding 13,
/// 01M2JCA4H), so a field's requiredness can never disagree between the advertised schema and what
/// this parser actually enforces. Any JSON key that names none of `T`'s fields refuses "unknown
/// field" -- `additionalProperties: false`'s enforcement -- and is checked FIRST, since a misspelt or
/// outdated key is usually why a required field is missing, and the key is the thing to name.
fn parseStruct(comptime T: type, arena: Allocator, path: []const u8, value: Value) Allocator.Error!ParseResult(T) {
    if (value != .object) return .{ .err = try errAt(arena, path, "expected an object, got {s}", .{try describeValue(arena, value)}) };
    const obj = value.object;
    const info = @typeInfo(T).@"struct";
    var it = obj.iterator();
    outer: while (it.next()) |kv| {
        inline for (info.field_names) |name| {
            if (std.mem.eql(u8, name, kv.key_ptr.*)) continue :outer;
        }
        const bad_path = try childPath(arena, path, kv.key_ptr.*);
        return .{ .err = try errAt(arena, bad_path, "unknown field", .{}) };
    }
    var result: T = undefined;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        const field_path = try childPath(arena, path, name);
        if (obj.get(name)) |fv| {
            switch (try parseValue(F, arena, field_path, fv)) {
                .ok => |v| @field(result, name) = v,
                .err => |e| return .{ .err = e },
            }
        } else if (attrs.default_value_ptr != null) {
            @field(result, name) = comptime attrs.defaultValue(F).?;
        } else {
            return .{ .err = try errAt(arena, field_path, "missing required field", .{}) };
        }
    }
    return .{ .ok = result };
}

/// Strictly parses `value` (a `tools/call`'s `arguments` object) as `Args` -- what `def`'s call
/// wrapper uses in place of `std.json.parseFromValue`. Exported so a caller can assert its own
/// parsing expectations directly, same as `schemaFor`. Every allocation lands on `arena` (the
/// call's own, freed with the response).
pub fn parseArgsStrict(comptime Args: type, arena: Allocator, value: Value) Allocator.Error!ParseResult(Args) {
    return parseStruct(Args, arena, "", value);
}

/// One root's mutation lock (docs/server.md: "Mutations of one root serialize"). Held for the
/// duration of a `lock = .root` call; a distinct `RootLock` per lock key is what lets different roots
/// run in parallel.
const RootLock = struct {
    mutex: Io.Mutex = .init,
    /// Calls holding or waiting on `mutex`, guarded by `Server.root_locks_guard`. The entry leaves
    /// the table when this reaches zero, which is safe because nothing can then be waiting on it.
    refs: usize = 0,
    /// The table key (gpa-owned), kept here so the release path can remove the entry.
    key: []const u8,
};

// ── the PreToolUse hook: input parsing and fail-closed decision output ────────────────────────────
// docs/server.md "Scope and destructive refusals": "a PreToolUse hook keyed on `agent_id` ... failing
// closed." What lives here is exactly the generic half -- turning the hook's JSON stdin into a typed
// value, and turning a decision into the hook's output -- never the scope TABLE itself (which tool
// names are orchestrator-only, the argument-aware `.workbench.json` check, "no agent_id passes
// untouched"): that needs config discovery and a registered tool table, which is workbench's own
// `scope-check` mode, built with the server binary -- carried by 01M2G69M9 (review finding 12,
// 01M2JCA4H: an omitted piece names the tracker task that will build it, never just "later").

/// The PreToolUse hook's stdin shape, trimmed to what a scope decision needs. `tool_input` is left
/// as a raw `Value` -- this module has no reason to know any particular tool's argument shape, and
/// the argument-aware check that DOES need it (docs/server.md's `scope.subagent_main_checkout_writes`)
/// is scope-table policy, not parsing. `agent_id` absent or JSON `null` both mean "no agent_id" (an
/// orchestrator call, per Enix's `trk-scope-guard.sh`); every other field Claude Code's hook payload
/// carries (`session_id`, `transcript_path`, `cwd`, `hook_event_name`, ...) is ignored, never refused
/// (`ignore_unknown_fields`), because this parser's only job is the three fields a decision needs.
pub const HookInput = struct {
    tool_name: []const u8,
    tool_input: Value = .null,
    agent_id: ?[]const u8 = null,
};

/// What the hook does about one call. `deny`'s payload is the reason, safe to surface directly.
pub const Decision = union(enum) {
    allow,
    deny: []const u8,
};

/// Parses `json_bytes` as a `HookInput`, or -- for anything malformed -- returns a ready-made
/// `Decision.deny` directly, so there is no `!HookInput` a caller could catch and mistake for
/// "allowed": non-JSON, a non-object, a missing or mistyped `tool_name`, or a mistyped `agent_id`
/// each become their own denial. This is the whole of "fail-closed": a caller that only ever calls
/// `emitDecision` on what comes back cannot express an allow for input it could not understand.
pub fn parseHookInput(arena: Allocator, json_bytes: []const u8) union(enum) { ok: HookInput, refused: Decision } {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, json_bytes, .{}) catch |e|
        return .{ .refused = .{ .deny = arena.print("malformed hook input JSON: {s}", .{@errorName(e)}) catch "malformed hook input JSON" } };
    const obj = switch (parsed) {
        .object => |o| o,
        else => return .{ .refused = .{ .deny = "hook input must be a JSON object" } },
    };
    const tool_name = switch (obj.get("tool_name") orelse Value.null) {
        .string => |s| s,
        else => return .{ .refused = .{ .deny = "hook input missing a string tool_name" } },
    };
    const agent_id: ?[]const u8 = if (obj.get("agent_id")) |v| switch (v) {
        .string => |s| s,
        .null => null,
        else => return .{ .refused = .{ .deny = "hook input's agent_id must be a string when present" } },
    } else null;
    return .{ .ok = .{ .tool_name = tool_name, .tool_input = obj.get("tool_input") orelse Value.null, .agent_id = agent_id } };
}

/// Renders `decision` as the hook's process-level protocol (docs/server.md: "prints a deny with its
/// reason" behind `... scope-check || exit 2`): an allow writes nothing and returns 0; a deny writes
/// its reason to `out` (the process's stderr, in real use) and returns 2, the exit code Claude Code
/// treats as a block. The shell's `|| exit 2` wrapper covers what this function cannot see (a crash,
/// a missing binary) -- every path `emitDecision` itself renders already denies on failure to write.
/// `server_name` leads the deny line (`<server_name> scope-check: denied -- <reason>`): this module
/// is shared by every server built on it, so the name of the one whose hook denied comes from the
/// caller -- a constant here named one consumer in every other consumer's denials (Enix 01M2JS4FC).
pub fn emitDecision(out: *Io.Writer, server_name: []const u8, decision: Decision) Io.Writer.Error!u8 {
    switch (decision) {
        .allow => return 0,
        .deny => |reason| {
            try out.print("{s} scope-check: denied -- {s}\n", .{ server_name, reason });
            try out.flush();
            return 2;
        },
    }
}

/// A stdio MCP server over a caller-supplied verb table. `Ctx` is threaded through to every
/// handler unchanged (a server's own state, or `void`).
pub fn Server(comptime Ctx: type) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        io: Io,
        ctx: Ctx,
        tools: []const Tool(Ctx),
        server_name: []const u8,
        server_version: []const u8,
        write_lock: Io.Mutex = .init,
        group: Io.Group = .init,
        /// In-flight `cancelable` calls, keyed by a formatted JSON-RPC request id, so
        /// `notifications/cancelled` and end-of-input can find and arm the right `Cancel`. Entries
        /// point at a `Cancel` living on the owning `DispatchTask`'s own call stack (never heap
        /// allocated: the entry is removed before that stack frame returns).
        cancels: std.StringHashMapUnmanaged(*Cancel) = .empty,
        cancels_guard: Io.Mutex = .init,
        /// One reference-counted lock per root real path that some write-class call currently holds
        /// or waits on; an entry is removed when its last call releases it.
        root_locks: std.StringHashMapUnmanaged(*RootLock) = .empty,
        root_locks_guard: Io.Mutex = .init,
        /// Bounds concurrent dispatch (review finding 14, 01M2JCA4H): incremented before a task is
        /// created, decremented in `DispatchTask.run`'s own defer regardless of how it exits. A
        /// request read while this is at `max_inflight` is answered -32000 immediately.
        inflight: std.atomic.Value(usize) = .init(0),
        /// The concurrent-call cap. A field (defaulting to `default_max_inflight`) so a test can
        /// reach the cap without starting hundreds of calls.
        max_inflight: usize = default_max_inflight,
        /// Optional: the absolute root a caller that sent a relative `root` probably meant (workbench
        /// passes the enclosing work tree of the server's cwd, docs/server.md "Paths"). Text in the
        /// refusal only, never used to run the call.
        root_hint: ?*const fn (arena: Allocator, io: Io) ?[]const u8 = null,
        /// Optional: the lock key for an absolute `root` argument (`lock = .root` tools). Two
        /// spellings of one directory (`/r`, `/r/`, `/r/./`, a symlink to it) must key alike or
        /// they get different locks and stop serializing; workbench passes the root's real path
        /// (`roots.resolveRoot`, the same one every tool confines against). Without it the raw
        /// string is the key. Runs on the call's own task, after the loop's absolute-path check, so
        /// it may assume an absolute path.
        root_key: ?*const fn (arena: Allocator, io: Io, raw_root: []const u8) Allocator.Error![]const u8 = null,

        pub const default_max_inflight: usize = 256;
        /// The request-line size cap `serve` enforces via `streamDelimiterLimit` (review finding 14).
        pub const max_line_bytes: usize = max_request_bytes;

        pub fn init(gpa: Allocator, io: Io, ctx: Ctx, tools: []const Tool(Ctx), server_name: []const u8, server_version: []const u8) Self {
            return .{ .gpa = gpa, .io = io, .ctx = ctx, .tools = tools, .server_name = server_name, .server_version = server_version };
        }

        /// Releases the tables. Only callable once `serve` has returned (`Io.Group.await`
        /// guarantees every dispatch task is gone by then, and each task releases its root lock and
        /// cancellation entry before it ends), so both are empty; anything left is freed anyway.
        pub fn deinit(self: *Self) void {
            var it = self.root_locks.iterator();
            while (it.next()) |kv| {
                self.gpa.free(kv.key_ptr.*);
                self.gpa.destroy(kv.value_ptr.*);
            }
            self.root_locks.deinit(self.gpa);
            self.cancels.deinit(self.gpa);
        }

        /// Takes a reference on `real_root`'s lock, creating it if absent. The caller then locks
        /// `mutex` and must end with `releaseRootLock`.
        fn acquireRootLock(self: *Self, real_root: []const u8) !*RootLock {
            self.root_locks_guard.lockUncancelable(self.io);
            defer self.root_locks_guard.unlock(self.io);
            if (self.root_locks.get(real_root)) |rl| {
                rl.refs += 1;
                return rl;
            }
            const key = try self.gpa.dupe(u8, real_root);
            errdefer self.gpa.free(key);
            const rl = try self.gpa.create(RootLock);
            errdefer self.gpa.destroy(rl);
            rl.* = .{ .refs = 1, .key = key };
            try self.root_locks.put(self.gpa, key, rl);
            return rl;
        }

        /// Unlocks `rl` and drops the caller's reference, removing the entry at zero.
        fn releaseRootLock(self: *Self, rl: *RootLock) void {
            rl.mutex.unlock(self.io);
            self.root_locks_guard.lockUncancelable(self.io);
            defer self.root_locks_guard.unlock(self.io);
            rl.refs -= 1;
            if (rl.refs != 0) return;
            _ = self.root_locks.remove(rl.key);
            self.gpa.free(rl.key);
            self.gpa.destroy(rl);
        }

        const DispatchTask = struct {
            server: *Self,
            /// Owns every allocation this call makes -- the parsed `request` and `handleOne`'s own
            /// scratch -- and goes with the task. A task is parsed once, by `serve`, and every later
            /// stage (cancellation, capacity, pre-registration, `handleOne`) reads that one `Value`.
            arena: std.heap.ArenaAllocator,
            /// The line, parsed. Null when it was not valid JSON.
            request: ?Value = null,
            /// The line is a JSON object with no `id` key: never answered, whatever happens.
            is_notification: bool = false,
            /// Storage for this call's `Cancel`, heap-owned (the task is `gpa.create`d) so its
            /// address is stable across the task's whole concurrent lifetime -- unlike a stack local
            /// in `handleOne`, it can be armed from the READ LOOP itself (see `preRegisterIfCancelable`)
            /// before this task has even been scheduled to run, closing the race where a
            /// `notifications/cancelled` line dispatched immediately after this one could otherwise
            /// look up an entry that does not exist yet.
            cancel: Cancel = .{},
            cancel_registered: bool = false,
            cancel_key: []const u8 = "",
            /// Set by `preRegisterIfCancelable` when this call's id is already registered by another
            /// in-flight call; `handleOne` then refuses it.
            duplicate_id: bool = false,
            /// The request id's JSON bytes, copied here by `parse` as soon as the id is validated,
            /// so an out-of-memory answer can carry it without allocating. `id_len == 0` means
            /// unknown (the OOM line then says `null`).
            id_buf: [id_buf_bytes]u8 = undefined,
            id_len: usize = 0,

            const id_buf_bytes = 128;

            /// A task for `line`, parsed. The only failure is `OutOfMemory`: a line that is not JSON
            /// is a task whose `request` is null, answered -32700 when it runs.
            fn create(server: *Self, line: []const u8) Allocator.Error!*DispatchTask {
                const task = try server.gpa.create(DispatchTask);
                task.* = .{ .server = server, .arena = .init(server.gpa) };
                errdefer task.destroy();
                try task.parse(line);
                return task;
            }

            fn destroy(task: *DispatchTask) void {
                const gpa = task.server.gpa;
                task.arena.deinit();
                gpa.destroy(task);
            }

            /// Parses `line` into the task's arena and classifies it, once. `OutOfMemory` is
            /// propagated, never reported as a parse error: the line may be perfectly good.
            fn parse(task: *DispatchTask, line: []const u8) Allocator.Error!void {
                task.request = std.json.parseFromSliceLeaky(Value, task.arena.allocator(), line, .{}) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                };
                const obj = task.object() orelse return;
                const id = obj.get("id") orelse {
                    task.is_notification = true;
                    return;
                };
                if (!validId(id)) return;
                // Copied now, while nothing but the parse has allocated, for `run`'s OOM answer.
                var w: Io.Writer = .fixed(&task.id_buf);
                if (writeIdTo(&w, id)) |_| task.id_len = w.end else |_| task.id_len = 0;
            }

            fn object(task: *const DispatchTask) ?std.json.ObjectMap {
                return switch (task.request orelse return null) {
                    .object => |o| o,
                    else => null,
                };
            }

            /// The `method` string of a request or notification, or null.
            fn method(task: *const DispatchTask) ?[]const u8 {
                const obj = task.object() orelse return null;
                return switch (obj.get("method") orelse return null) {
                    .string => |s| s,
                    else => null,
                };
            }

            fn run(task: *DispatchTask, out: *Io.Writer) void {
                const self = task.server;
                // Defers run LIFO: destroy(task) is declared first so it runs LAST, after the
                // inflight count is released.
                defer task.destroy();
                defer _ = self.inflight.fetchSub(1, .monotonic);

                var resp: std.ArrayList(u8) = .empty;
                defer resp.deinit(self.gpa);

                self.handleOne(task, &resp) catch {
                    // OOM (review finding 15, 01M2JCA4H): NOT dropped silently -- a client waiting
                    // on this id would otherwise wait forever, since a dropped response is
                    // indistinguishable from a slow one. PREFORMATTED into a stack buffer, deliberately
                    // never routed through `resp`/`self.gpa`/an allocating JSON builder: whatever
                    // exhausted the arena may have exhausted `self.gpa` too (they are typically the
                    // same underlying allocator), so building even a tiny fallback response the
                    // normal way could itself fail. The id is not re-read out of the request:
                    // `parse` copied the validated id's bytes into `task.id_buf`, so they are spliced
                    // in from there, and the line says `null` only when the id was never valid.
                    var buf: [oom_response_prefix.len + id_buf_bytes + oom_response_suffix.len]u8 = undefined;
                    var w: Io.Writer = .fixed(&buf);
                    const id_text: []const u8 = if (task.id_len != 0) task.id_buf[0..task.id_len] else "null";
                    w.writeAll(oom_response_prefix) catch unreachable;
                    w.writeAll(id_text) catch unreachable;
                    w.writeAll(oom_response_suffix) catch unreachable;
                    self.writeLine(out, w.buffered());
                    return;
                };
                if (resp.items.len == 0) return; // a notification, or a dropped cancellation: never answered
                self.writeLine(out, resp.items);
            }
        };

        /// One whole response line, written and flushed under `write_lock` so no two lines interleave.
        fn writeLine(self: *Self, out: *Io.Writer, line: []const u8) void {
            self.write_lock.lockUncancelable(self.io);
            defer self.write_lock.unlock(self.io);
            out.writeAll(line) catch return;
            out.writeByte('\n') catch return;
            out.flush() catch return;
        }

        /// If `task` is a well-formed `notifications/cancelled` (an object with a `method` and no
        /// `id`), arms the matching in-flight call's `Cancel` RIGHT NOW, synchronously in the read
        /// loop, and returns `true` (the caller never dispatches it as a task at all -- a
        /// notification never produces a response, so there is nothing a task would do here that
        /// this has not already done). Processing it synchronously rather than as its own concurrent
        /// task (the norm for every other message) closes a real race: end-of-input's own
        /// `requestStop` sweep (below, in `serve`) and an ASYNC notification task's
        /// `requestStopAndDrop` would otherwise be two independently-scheduled writers to the same
        /// `Cancel`, and a target call's handler could observe the WEAKER `stop` (from EOF) and
        /// finish -- with `handleOne`'s response-drop check running before the notification task got
        /// a chance to upgrade it to `stop_and_drop` -- a response that should have been dropped is
        /// delivered instead. Measured as a rare flake in exactly that shape: a two-line input (a
        /// wait call immediately followed by its own cancellation) that also happens to be the whole
        /// input, so EOF and the notification raced. Handling the notification synchronously, in
        /// read-loop order, means it always lands before EOF's own sweep can run at all. A request
        /// that carries an id and this method is not a notification: it reaches `handleOne` and is
        /// answered -32601 like any other method that is not a request.
        fn consumeCancelNotification(self: *Self, task: *DispatchTask) bool {
            if (!task.is_notification) return false;
            const method = task.method() orelse return false;
            if (!std.mem.eql(u8, method, "notifications/cancelled")) return false;
            const params = task.object().?.get("params") orelse return true;
            if (params != .object) return true;
            const rid = params.object.get("requestId") orelse return true;
            const key = (idKey(task.arena.allocator(), rid) catch return true) orelse return true;
            self.cancels_guard.lockUncancelable(self.io);
            defer self.cancels_guard.unlock(self.io);
            if (self.cancels.get(key)) |c| c.requestStopAndDrop();
            return true;
        }

        /// Best-effort, synchronous: if `task` is a `tools/call` naming a `cancelable` tool,
        /// registers its `Cancel` in `self.cancels` RIGHT NOW, before the caller (the read loop)
        /// dispatches the task -- so a `notifications/cancelled` line read immediately afterward is
        /// guaranteed to find the entry no matter how the two tasks are later scheduled. Any failure
        /// (an unknown tool, a malformed shape, OOM) is swallowed: `handleOne`'s own
        /// `ensureCancelRegistered` still registers it lazily -- correctly, just without the
        /// ordering guarantee -- when this could not classify the message.
        fn preRegisterIfCancelable(self: *Self, task: *DispatchTask) void {
            if (task.is_notification) return; // nothing to register
            const obj = task.object() orelse return;
            const id = obj.get("id") orelse return;
            const method = task.method() orelse return;
            if (!std.mem.eql(u8, method, "tools/call")) return;
            const params = switch (obj.get("params") orelse return) {
                .object => |o| o,
                else => return,
            };
            const name = switch (params.get("name") orelse return) {
                .string => |s| s,
                else => return,
            };
            const found = self.findTool(name) orelse return;
            if (found.annotations.cancel == .runs_to_completion) return; // never registered
            const registered = self.ensureCancelRegistered(task.arena.allocator(), task, id) catch return;
            if (!registered) task.duplicate_id = true;
        }

        /// Registers `task.cancel` in `self.cancels` under `req_id`'s key, unless already done
        /// (idempotent: `preRegisterIfCancelable` may have beaten `handleOne` to it). Returns false,
        /// registering nothing, when another in-flight call already holds that key -- the caller
        /// refuses the request, because the key would otherwise name two calls (review A21: a
        /// second `put` kept the first call's key while the second recorded its own, so whichever
        /// unregistered first freed a key the other still held). An id that cannot name one call
        /// (`null`, or a kind `handleOne` refuses) is never registered and returns true.
        fn ensureCancelRegistered(self: *Self, arena: Allocator, task: *DispatchTask, req_id: Value) Allocator.Error!bool {
            if (task.cancel_registered) return true;
            const key = (try idKey(arena, req_id)) orelse return true;
            self.cancels_guard.lockUncancelable(self.io);
            defer self.cancels_guard.unlock(self.io);
            if (self.cancels.contains(key)) return false;
            const owned_key = try self.gpa.dupe(u8, key);
            self.cancels.put(self.gpa, owned_key, &task.cancel) catch |e| {
                self.gpa.free(owned_key);
                return e;
            };
            task.cancel_registered = true;
            task.cancel_key = owned_key;
            return true;
        }

        fn unregisterCancel(self: *Self, task: *DispatchTask) void {
            if (!task.cancel_registered) return;
            self.cancels_guard.lockUncancelable(self.io);
            if (self.cancels.fetchRemove(task.cancel_key)) |kv| self.gpa.free(kv.key);
            self.cancels_guard.unlock(self.io);
            task.cancel_registered = false;
        }

        /// Reads newline-delimited JSON-RPC messages from `in` until end of input, dispatching each
        /// as its own concurrent task and answering it on `out` (guarded by the writer lock). Blocks
        /// until every dispatched task has finished before returning, so nothing outlives the call.
        pub fn serve(self: *Self, in: *Io.Reader, out: *Io.Writer) !void {
            // Runs on EVERY exit path, including an early `try`-propagated error below (review
            // finding 14, 01M2JCA4H: `streamDelimiterLimit`'s ReadFailed/WriteFailed, or an
            // allocation failure in `gpa.create`/`gpa.dupe`, used to return from `serve` directly,
            // skipping this cleanup entirely -- a task dispatched on an EARLIER loop iteration could
            // then still be running, writing into `out` or touching `self`, after the caller of
            // `serve` has concluded it returned and is free to tear either down.
            //
            // Doubles as end-of-input's own cancellation sweep (docs/server.md: "the server cancels
            // in-flight waits, ... lets in-flight writes finish, and exits"): arms `stop` (never
            // `drop`) on every still-registered `Cancel` -- `runs_to_completion` calls were never registered,
            // so this touches only wait-class calls, and only ends their WAITING (so `serve` is not
            // held open by a call sitting on its own long deadline); it does not itself suppress a
            // response the way an explicit `notifications/cancelled` does, so a `cancelable` call that
            // finishes on its own right around EOF (as an ordinary fast read may) still gets
            // answered. `group.await` is what lets an in-flight WRITE (and any other call already
            // past its last cancellation check) run to completion before `serve` returns, on THIS
            // path as much as the normal one.
            defer {
                self.cancels_guard.lockUncancelable(self.io);
                var it = self.cancels.valueIterator();
                while (it.next()) |c| c.*.requestStop();
                self.cancels_guard.unlock(self.io);
                self.group.await(self.io) catch {};
            }

            var line: Io.Writer.Allocating = .init(self.gpa);
            defer line.deinit();
            while (true) {
                line.clearRetainingCapacity();
                const n_or_toolong = in.streamDelimiterLimit(&line.writer, '\n', .limited(max_line_bytes));
                if (n_or_toolong) |_| {} else |err| switch (err) {
                    error.StreamTooLong => {
                        // The line is oversized (review finding 14): resynchronize to the next
                        // delimiter WITHOUT growing `line` any further, then answer -32600 (no id
                        // can be trusted out of a line this malformed) and keep serving.
                        _ = in.discardDelimiterInclusive('\n') catch {}; // EndOfStream: nothing left either way
                        self.answerProtocolError(out, -32600, "Invalid Request: line exceeds the maximum request size");
                        continue;
                    },
                    // The line buffer could not grow (the only way `line.writer` fails): that line
                    // is lost, the server is not. Skip to its delimiter without buffering it.
                    error.WriteFailed => {
                        _ = in.discardDelimiterInclusive('\n') catch {};
                        self.answerCreateFailure(out, line.written());
                        continue;
                    },
                    else => |e| return e,
                }
                const at_eof = in.bufferedLen() == 0;
                if (!at_eof) in.toss(1); // the delimiter
                const msg = std.mem.trim(u8, line.written(), " \t\r");
                if (msg.len != 0) {
                    if (DispatchTask.create(self, msg)) |task| {
                        self.route(task, out);
                    } else |_| self.answerCreateFailure(out, msg);
                }
                if (at_eof) {
                    // `streamDelimiterEnding` leaves the buffer empty only at end of stream;
                    // confirm there is truly nothing more coming.
                    _ = in.peekByte() catch break;
                }
            }
        }

        /// Decides what becomes of one parsed line: a cancellation is applied here and now, a request
        /// past `max_inflight` is refused at once, anything else is dispatched as its own task.
        fn route(self: *Self, task: *DispatchTask, out: *Io.Writer) void {
            if (self.consumeCancelNotification(task)) return task.destroy();
            if (self.inflight.load(.monotonic) >= self.max_inflight) {
                // Bounds concurrent dispatch (review finding 14) WITHOUT stalling the reader: a
                // reader that slept here until a slot freed left `notifications/cancelled` and end
                // of input unread for as long as the slowest in-flight call ran (up to a wait's
                // whole deadline), so the calls a cancellation would have freed could not be
                // cancelled.
                self.answerOverCapacity(out, task);
                return task.destroy();
            }
            _ = self.inflight.fetchAdd(1, .monotonic);
            // Synchronous, in read-loop-order: closes the race where a `notifications/cancelled`
            // line read immediately after this one could be dispatched and looked up before this
            // call's own task ever runs.
            self.preRegisterIfCancelable(task);
            self.group.concurrent(self.io, DispatchTask.run, .{ task, out }) catch {
                // Concurrency unavailable (resource exhaustion, or a single-threaded Io): answer
                // inline rather than drop the request.
                task.run(out);
            };
        }

        /// A line that could not be buffered, or whose task could not be created or parsed, for lack
        /// of memory costs that line, not the server: the static -32603 line (id null, since the line
        /// could not be read), unless `line` is shown to be a notification, which is never answered.
        /// `line` may be only the prefix that was buffered. Never allocates (`topLevelId` scans on a
        /// stack buffer).
        fn answerCreateFailure(self: *Self, out: *Io.Writer, line: []const u8) void {
            if (topLevelId(line) == .absent) return;
            self.writeLine(out, oom_response_line);
        }

        /// A synchronous, immediate JSON-RPC error response (`id: null`), for a malformed line the
        /// read loop refuses before it ever becomes a dispatched task (review finding 14) -- goes
        /// through the same `write_lock` every dispatched task's response does, so it cannot
        /// interleave with one.
        fn answerProtocolError(self: *Self, out: *Io.Writer, code: i32, message: []const u8) void {
            var resp: std.ArrayList(u8) = .empty;
            defer resp.deinit(self.gpa);
            self.rpcError(&resp, null, code, message) catch return;
            self.writeLine(out, resp.items);
        }

        /// Answers a request read while `max_inflight` calls are running with -32000 (a JSON-RPC
        /// server error), carrying its id when one can be read; a notification gets nothing, as
        /// every notification but a cancellation (handled before this) is ignored anyway.
        fn answerOverCapacity(self: *Self, out: *Io.Writer, task: *DispatchTask) void {
            if (task.is_notification) return;
            const arena = task.arena.allocator();
            var id: ?Value = null;
            if (task.object()) |obj| {
                if (obj.get("id")) |raw| if (validId(raw)) {
                    id = raw;
                };
            }
            var resp: std.ArrayList(u8) = .empty;
            defer resp.deinit(self.gpa);
            const m = arena.print("Server busy: {d} calls already in flight; retry once one finishes", .{self.max_inflight}) catch
                "Server busy: too many calls in flight";
            self.rpcError(&resp, id, -32000, m) catch return;
            self.writeLine(out, resp.items);
        }

        /// The tool refusal for a `root` that is not an absolute path (docs/server.md "Paths"),
        /// naming `root_hint`'s suggestion when there is one.
        fn relativeRootRefusal(self: *Self, arena: Allocator, raw_root: []const u8) Allocator.Error![]const u8 {
            const rule = "root must be an absolute path to an existing directory; a relative path, an empty string or a keyword such as \"main\" is refused";
            const hint: ?[]const u8 = if (self.root_hint) |f| f(arena, self.io) else null;
            if (hint) |h| return arena.print("root '{s}' refused: {s} -- did you mean '{s}'?", .{ raw_root, rule, h });
            return arena.print("root '{s}' refused: {s}", .{ raw_root, rule });
        }

        /// Answers one JSON-RPC message into `resp` (left empty for a notification). Never returns
        /// an error except `OutOfMemory`; every other failure is encoded as a JSON-RPC error or an
        /// `isError` tool result.
        fn handleOne(self: *Self, task: *DispatchTask, resp: *std.ArrayList(u8)) Allocator.Error!void {
            // FIRST, so it covers every return below (review A20): `preRegisterIfCancelable` may
            // already have put `&task.cancel` in `self.cancels` before this ran, and `task` is
            // freed when `run` returns -- a registration left behind by an early refusal (a
            // non-object `arguments`, a malformed id) was a dangling pointer that end of input's
            // sweep, or a later `notifications/cancelled` for that id, wrote through.
            defer self.unregisterCancel(task);
            const arena = task.arena.allocator();
            const parsed = task.request orelse return self.rpcError(resp, null, -32700, "Parse error");
            const obj = switch (parsed) {
                .object => |o| o,
                else => return self.rpcError(resp, null, -32600, "Invalid Request: expected one JSON object"),
            };
            const id = obj.get("id");
            // A JSON-RPC id must be a string, a number, or null (review finding 21, 01M2JCA4H) --
            // a bool, array or object id was previously answered as if valid (falling through
            // `writeId`'s `else` branch to a literal `"id":null` in the RESPONSE, silently
            // discarding whatever the caller actually sent). Refused outright instead: an id this
            // malformed means the request itself is malformed, and this is checked before ANY
            // notification/method dispatch so it applies uniformly. (A number too large for an
            // `f64`, `1e400`, never becomes a float: std.json keeps it as a `number_string`, which
            // is echoed byte for byte.)
            if (id) |v| {
                if (!validId(v)) return self.rpcError(resp, null, -32600, "Invalid Request: id must be a string, a number, or null");
            }
            const method = switch (obj.get("method") orelse Value.null) {
                .string => |s| s,
                else => {
                    if (id == null) return; // malformed notification: never answered
                    return self.rpcError(resp, id, -32600, "Invalid Request: no method");
                },
            };

            const params: ?std.json.ObjectMap = if (obj.get("params")) |p| switch (p) {
                .object => |o| o,
                else => null,
            } else null;

            // A notification (no "id") is never answered. `notifications/cancelled` was already
            // applied by `serve` (`consumeCancelNotification`), so a request that reaches here with
            // that method carries an id and is simply an unknown method.
            const req_id = id orelse return; // a notification (no "id"): never answered

            if (std.mem.eql(u8, method, "initialize")) {
                var version: []const u8 = protocol_versions[0];
                if (params) |p| if (p.get("protocolVersion")) |v| if (v == .string) {
                    for (protocol_versions) |known| {
                        if (std.mem.eql(u8, known, v.string)) version = known;
                    }
                };
                try self.resultOpen(resp, req_id);
                try resp.appendSlice(self.gpa, "{\"protocolVersion\":");
                try writeJsonString(resp, self.gpa, version);
                try resp.appendSlice(self.gpa, ",\"capabilities\":{\"tools\":{\"listChanged\":false}},\"serverInfo\":{\"name\":");
                try writeJsonString(resp, self.gpa, self.server_name);
                try resp.appendSlice(self.gpa, ",\"version\":");
                try writeJsonString(resp, self.gpa, self.server_version);
                try resp.appendSlice(self.gpa, "}}}");
            } else if (std.mem.eql(u8, method, "ping")) {
                try self.resultOpen(resp, req_id);
                try resp.appendSlice(self.gpa, "{}}");
            } else if (std.mem.eql(u8, method, "tools/list")) {
                try self.resultOpen(resp, req_id);
                try self.writeToolList(resp);
                try resp.append(self.gpa, '}');
            } else if (std.mem.eql(u8, method, "tools/call")) {
                const p = params orelse return self.rpcError(resp, req_id, -32602, "tools/call needs params");
                const name = switch (p.get("name") orelse Value.null) {
                    .string => |s| s,
                    else => return self.rpcError(resp, req_id, -32602, "tools/call needs a string name"),
                };
                const found = self.findTool(name) orelse {
                    const m = try arena.print("Unknown tool: {s}", .{name});
                    return self.rpcError(resp, req_id, -32602, m);
                };
                const args: Value = switch (p.get("arguments") orelse Value.null) {
                    .object => |o| .{ .object = o },
                    .null => .{ .object = std.json.ObjectMap{} },
                    else => return self.rpcError(resp, req_id, -32602, "tools/call arguments must be an object"),
                };

                // Cancellation registration (docs/server.md: only a `cancelable` call is interruptible;
                // a `runs_to_completion` call's `Cancel` is created but never armed). Usually already done by
                // `preRegisterIfCancelable` before this task was even dispatched; `ensureCancelRegistered`
                // is idempotent, so this is a no-op in that case and a lazy fallback otherwise.
                // `task.cancel` is heap-owned (via `gpa.create(DispatchTask)`), so the pointer stays
                // valid for exactly as long as it can be found in `self.cancels`; the `defer` at the
                // top of this function removes it.
                const cancelable = found.annotations.cancel == .cancelable;
                if (cancelable) {
                    if (task.duplicate_id or !try self.ensureCancelRegistered(arena, task, req_id))
                        return self.rpcError(resp, req_id, -32600, "Invalid Request: this id is already in use by an in-flight call");
                }

                // The root rule (docs/server.md "Paths"), for every tool and before any handler or
                // resolver sees the value: several resolvers assert an absolute path, so a relative
                // root reaching one was a panic that took the whole server down (review A2).
                if (args.object.get("root")) |rv| if (rv == .string and !Io.Dir.path.isAbsolute(rv.string)) {
                    try self.resultOpen(resp, req_id);
                    try self.toolResultBody(resp, try self.relativeRootRefusal(arena, rv.string), true);
                    try resp.append(self.gpa, '}');
                    return;
                };

                // The per-root mutation lock (docs/server.md: "Mutations of one root serialize").
                // Only `lock = .root` calls take it, keyed on `root_key` of the `root` argument --
                // read directly off the untyped JSON here so this loop-level mechanism has no
                // dependency on any particular tool's typed `Args` (`def` guarantees a `.root` tool
                // has a required string `root`; a call that omits it is refused by its own parse).
                var root_lock: ?*RootLock = null;
                if (found.annotations.lock == .root) {
                    if (args.object.get("root")) |rv| if (rv == .string) {
                        const key = if (self.root_key) |f| try f(arena, self.io, rv.string) else rv.string;
                        root_lock = try self.acquireRootLock(key);
                    };
                }
                if (root_lock) |rl| rl.mutex.lockUncancelable(self.io);
                defer if (root_lock) |rl| self.releaseRootLock(rl);

                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.gpa);
                const is_error = try found.call(self.ctx, self.gpa, self.io, arena, args, &out, &task.cancel);

                if (cancelable and task.cancel.shouldDropResponse()) return; // dropped: never answered

                try self.resultOpen(resp, req_id);
                try self.toolResultBody(resp, out.items, is_error);
                try resp.append(self.gpa, '}');
            } else {
                const m = try arena.print("Method not found: {s}", .{method});
                return self.rpcError(resp, req_id, -32601, m);
            }
        }

        fn findTool(self: *Self, name: []const u8) ?*const Tool(Ctx) {
            for (self.tools) |*t| if (std.mem.eql(u8, t.name, name)) return t;
            return null;
        }

        fn resultOpen(self: *Self, resp: *std.ArrayList(u8), id: Value) Allocator.Error!void {
            try resp.appendSlice(self.gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
            try writeId(resp, self.gpa, id);
            try resp.appendSlice(self.gpa, ",\"result\":");
        }

        fn rpcError(self: *Self, resp: *std.ArrayList(u8), id: ?Value, code: i32, message: []const u8) Allocator.Error!void {
            try resp.appendSlice(self.gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
            try writeId(resp, self.gpa, id orelse .null);
            try resp.print(self.gpa, ",\"error\":{{\"code\":{d},\"message\":", .{code});
            try writeJsonString(resp, self.gpa, message);
            try resp.appendSlice(self.gpa, "}}");
        }

        fn toolResultBody(self: *Self, resp: *std.ArrayList(u8), text: []const u8, is_error: bool) Allocator.Error!void {
            try resp.appendSlice(self.gpa, "{\"content\":[{\"type\":\"text\",\"text\":");
            try writeJsonString(resp, self.gpa, text);
            try resp.print(self.gpa, "}}],\"isError\":{}}}", .{is_error});
        }

        fn writeToolList(self: *Self, resp: *std.ArrayList(u8)) Allocator.Error!void {
            const gpa = self.gpa;
            try resp.appendSlice(gpa, "{\"tools\":[");
            for (self.tools, 0..) |t, i| {
                if (i != 0) try resp.append(gpa, ',');
                try resp.appendSlice(gpa, "{\"name\":");
                try writeJsonString(resp, gpa, t.name);
                try resp.appendSlice(gpa, ",\"description\":");
                try writeJsonString(resp, gpa, t.description);
                try resp.appendSlice(gpa, ",\"inputSchema\":");
                try resp.appendSlice(gpa, t.schema);
                try resp.print(gpa, ",\"annotations\":{{\"readOnlyHint\":{},\"destructiveHint\":{}}}}}", .{
                    t.annotations.read_only,
                    t.annotations.destructive,
                });
            }
            try resp.appendSlice(gpa, "]}");
        }
    };
}

const IdScan = enum {
    /// `line` is a complete JSON object with an `"id"` key at its top level: a request.
    present,
    /// `line` is a complete JSON object with no top-level `"id"` key: a notification.
    absent,
    /// Not decidable without more memory or more of the line: truncated, not an object, malformed,
    /// nested too deeply for the scan buffer. Treated as a possible request by the caller.
    unknown,
};

/// Whether `line` has an `id` key at the top level of its object, by a scan that allocates only
/// from a small stack buffer (the point is to decide while the heap is exhausted). A key with an
/// escape in it is never `id`; a nested `"id"` (a `params` key) does not count.
fn topLevelId(line: []const u8) IdScan {
    var stack_buf: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&stack_buf);
    var scanner = std.json.Scanner.initCompleteInput(fba.allocator(), line);
    var depth: usize = 0;
    var expect_key = false;
    var key: [3]u8 = undefined;
    var key_len: usize = 0;
    var key_plain = true;
    while (true) {
        const tok = scanner.next() catch return .unknown;
        if (depth == 0) {
            switch (tok) {
                .object_begin => {
                    depth = 1;
                    expect_key = true;
                    key_len = 0;
                    key_plain = true;
                },
                else => return .unknown,
            }
            continue;
        }
        if (depth == 1 and expect_key) {
            switch (tok) {
                .partial_string => |frag| {
                    if (key_len + frag.len > key.len) key_plain = false else {
                        @memcpy(key[key_len..][0..frag.len], frag);
                        key_len += frag.len;
                    }
                },
                .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => key_plain = false,
                .string => |frag| {
                    const full_len = key_len + frag.len;
                    if (key_plain and full_len == 2) {
                        var full: [2]u8 = undefined;
                        @memcpy(full[0..key_len], key[0..key_len]);
                        @memcpy(full[key_len..2], frag);
                        if (std.mem.eql(u8, &full, "id")) return .present;
                    }
                    expect_key = false;
                    key_len = 0;
                    key_plain = true;
                },
                .object_end => return .absent,
                else => return .unknown,
            }
            continue;
        }
        // A value (at depth 1) or the inside of a nested one.
        switch (tok) {
            .object_begin, .array_begin => depth += 1,
            .object_end, .array_end => {
                depth -= 1;
                if (depth == 1) expect_key = true;
            },
            .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4, .partial_number => {},
            .string, .number, .true, .false, .null => if (depth == 1) {
                expect_key = true;
            },
            .allocated_string, .allocated_number, .end_of_document => return .unknown,
        }
    }
}

/// Is `id` an id this loop answers with: a string, an integer (or a `number_string` too large for
/// one), a float, or `null`?
fn validId(id: Value) bool {
    return switch (id) {
        .string, .integer, .number_string, .float, .null => true,
        .bool, .array, .object => false,
    };
}

/// A canonical string key for a JSON-RPC id, for the `cancels` map, prefixed by kind so the
/// integer `1` and the string `"1"` never collide. A float keys on its exact bit pattern, so two
/// distinct float ids never share a key (review A21: every float and `null` id used to key as `"?"`,
/// so cancelling one cancelled whichever call registered last). Returns null for an id that cannot
/// name exactly one call -- `null`, or a kind `validId` refuses -- which is therefore never
/// registered or looked up.
fn idKey(arena: Allocator, id: Value) Allocator.Error!?[]const u8 {
    return switch (id) {
        .integer => |n| try arena.print("i:{d}", .{n}),
        .string => |s| try arena.print("s:{s}", .{s}),
        .number_string => |s| try arena.print("n:{s}", .{s}),
        .float => |f| try arena.print("f:{x}", .{@as(u64, @bitCast(f))}),
        .null, .bool, .array, .object => null,
    };
}

fn writeId(resp: *std.ArrayList(u8), gpa: Allocator, id: Value) Allocator.Error!void {
    var aw: Io.Writer.Allocating = .fromArrayList(gpa, resp);
    defer resp.* = aw.toArrayList();
    writeIdTo(&aw.writer, id) catch return error.OutOfMemory;
}

/// `writeId`'s rendering onto any writer, so `handleOne` can copy an id into a fixed buffer for the
/// allocation-free OOM answer.
fn writeIdTo(w: *Io.Writer, id: Value) Io.Writer.Error!void {
    switch (id) {
        .integer => |n| try w.print("{d}", .{n}),
        // A non-integer numeric id (`1.5`, `1e2`, `-0`) previously fell through to the `else`
        // branch below and was echoed back as a literal `null` (review finding 21, 01M2JCA4H) --
        // silently discarding a caller's valid JSON-RPC id. `{d}` on a float prints a normal
        // decimal form (not necessarily byte-identical to the caller's own literal, which JSON's
        // own number grammar does not require: `1e2` and `100` are the same number). std.json never
        // produces a non-finite float (`Value.parseFromNumberSlice` keeps such a literal as a
        // `number_string`), so `{d}` never prints `inf`.
        .float => |f| try w.print("{d}", .{f}),
        .string => |s| try writeJsonStringTo(w, s),
        .number_string => |s| try w.writeAll(s),
        else => try w.writeAll("null"),
    }
}

/// Writes `s` as a JSON string. A plain-text tool result or error message that is not valid UTF-8 has
/// each invalid sequence replaced by U+FFFD (`utf8Lossy`), so the response line is always valid JSON
/// text; a JSON tool result already is (`jsonText`).
fn writeJsonString(resp: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    const fixed = try utf8Lossy(gpa, s);
    defer if (fixed) |f| gpa.free(f);
    var aw: Io.Writer.Allocating = .fromArrayList(gpa, resp);
    defer resp.* = aw.toArrayList();
    writeJsonStringTo(&aw.writer, fixed orelse s) catch return error.OutOfMemory;
}

fn writeJsonStringTo(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

const EchoArgs = struct {
    text: []const u8,
    loud: bool = false,
    count: ?i64 = null,
};

fn echoHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: EchoArgs, cancel: *const Cancel) Outcome {
    _ = ctx;
    _ = io;
    _ = cancel;
    if (std.mem.eql(u8, args.text, "explode")) return Outcome.err("refused: text was 'explode'");
    const out = arena.print("{s}{s}", .{ args.text, if (args.loud) "!" else "" }) catch return Outcome.err("oom");
    _ = gpa;
    return Outcome.ok(out);
}

fn testTools() [1]Tool(void) {
    return .{def(void, EchoArgs, "echo", "echoes text back", .{ .read_only = true }, echoHandler)};
}

fn runOnce(gpa: Allocator, io: Io, tools: []const Tool(void), input: []const u8) ![]u8 {
    var srv = Server(void).init(gpa, io, {}, tools, "test-server", "0");
    defer srv.deinit();
    var reader: Io.Reader = .fixed(input);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);
    return gpa.dupe(u8, writer.written());
}

fn expectJsonField(gpa: Allocator, line: []const u8, comptime path: []const []const u8, comptime T: type) !T {
    const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
    defer parsed.deinit();
    var v: Value = parsed.value;
    inline for (path) |k| v = v.object.get(k).?;
    return switch (T) {
        []const u8 => try gpa.dupe(u8, v.string),
        bool => v.bool,
        i64 => v.integer,
        else => @compileError("unsupported"),
    };
}

test "mcp: initialize echoes the requested protocol version and carries serverInfo" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const line = std.mem.trim(u8, out, "\n");

    const version = try expectJsonField(gpa, line, &.{ "result", "protocolVersion" }, []const u8);
    defer gpa.free(version);
    try testing.expectEqualStrings("2024-11-05", version);

    const name = try expectJsonField(gpa, line, &.{ "result", "serverInfo", "name" }, []const u8);
    defer gpa.free(name);
    try testing.expectEqualStrings("test-server", name);
}

test "mcp: tools/list derives the schema from the handler's argument struct" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const req = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const line = std.mem.trim(u8, out, "\n");

    const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
    defer parsed.deinit();
    const list = parsed.value.object.get("result").?.object.get("tools").?.array.items;
    try testing.expectEqual(@as(usize, 1), list.len);
    const tool = list[0].object;
    try testing.expectEqualStrings("echo", tool.get("name").?.string);
    try testing.expect(tool.get("annotations").?.object.get("readOnlyHint").?.bool);

    const schema = tool.get("inputSchema").?.object;
    try testing.expectEqualStrings("object", schema.get("type").?.string);
    const props = schema.get("properties").?.object;
    try testing.expectEqualStrings("string", props.get("text").?.object.get("type").?.string);
    try testing.expectEqualStrings("boolean", props.get("loud").?.object.get("type").?.string);
    // `count: ?i64 = null` -- nullable, since the parser takes an explicit `null` for it.
    const count = props.get("count").?.object.get("anyOf").?.array.items;
    try testing.expectEqualStrings("integer", count[0].object.get("type").?.string);
    try testing.expectEqualStrings("null", count[1].object.get("type").?.string);
    const required = schema.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 1), required.len);
    try testing.expectEqualStrings("text", required[0].string);
}

const KillArgs = struct { pid: i32, start_time: ?i64 };

fn killHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: KillArgs, cancel: *const Cancel) Outcome {
    _ = ctx;
    _ = gpa;
    _ = io;
    _ = cancel;
    const out = arena.print("pid={d} start_time={?d}", .{ args.pid, args.start_time }) catch return Outcome.err("oom");
    return Outcome.ok(out);
}

fn killTools() [1]Tool(void) {
    return .{def(void, KillArgs, "process_kill", "process_kill's exact shape (review finding 13)", .{}, killHandler)};
}

test "schemaFor: a `?T` field with NO default is required -- matching std.json's parser, not the drift review finding 13 reported" {
    // process_kill's own shape: `start_time: ?i64` with no `= null`. Before the fix, schemaFor's
    // `is_optional` short-circuit excluded ANY optional-typed field from `required` regardless of
    // whether it had a default, but std.json's `fillDefaultStructValues` (static.zig) only skips a
    // MISSING field when it has an actual default value -- an optional type with none still gets
    // `error.MissingField`. The schema must say what the parser will actually enforce.
    const schema_json = schemaFor(KillArgs);
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, schema_json, .{});
    defer parsed.deinit();
    const required = parsed.value.object.get("required").?.array.items;
    var saw_start_time = false;
    for (required) |r| {
        if (std.mem.eql(u8, r.string, "start_time")) saw_start_time = true;
    }
    try testing.expect(saw_start_time);
}

test "tools/call: omitting a `?T` field with no default is refused (isError), matching the schema's own claim (review finding 13)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = killTools();

    // Omitted entirely: refused, exactly as the (now-correct) schema's `required` list promises.
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":60,\"method\":\"tools/call\",\"params\":{\"name\":\"process_kill\",\"arguments\":{\"pid\":123}}}\n";
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const is_error = try expectJsonField(gpa, std.mem.trim(u8, out, "\n"), &.{ "result", "isError" }, bool);
        try testing.expect(is_error);
    }
    // Present (even as JSON null, since the field is optional-TYPED): accepted.
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":61,\"method\":\"tools/call\",\"params\":{\"name\":\"process_kill\",\"arguments\":{\"pid\":123,\"start_time\":null}}}\n";
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const is_error = try expectJsonField(gpa, std.mem.trim(u8, out, "\n"), &.{ "result", "isError" }, bool);
        try testing.expect(!is_error);
    }
}

// ── the strict argument parser (finding 22, 01M2JFWYJ) ────────────────────────────────────────────

const StrictKind = enum { alpha, beta, gamma };

const StrictItem = struct {
    n: i32,
    label: []const u8 = "x",
};

const StrictNested = struct {
    kind: StrictKind,
    depth: u8 = 0,
};

/// Exercises every rule at once: a nested struct, a slice of structs, a slice of enums, a slice of
/// strings, a plain string, a ranged int, a float, a bool, an optional with no default (required to
/// APPEAR, null or not), and an optional WITH a default (omittable).
const StrictArgs = struct {
    nested: StrictNested,
    items: []const StrictItem = &.{},
    tags: []const StrictKind = &.{},
    names: []const []const u8 = &.{},
    id: []const u8,
    count: u16,
    ratio: f32 = 1.0,
    flag: bool = false,
    necessary: ?i64,
    extra: ?i64 = null,
};

fn parseJsonStrict(comptime Args: type, arena: Allocator, json_bytes: []const u8) !ParseResult(Args) {
    const value = try std.json.parseFromSliceLeaky(Value, arena, json_bytes, .{});
    return try parseArgsStrict(Args, arena, value);
}

/// Parses `json_bytes` as `Args` and asserts the refusal message is exactly `expected` -- every
/// case uses its own arena (freed on return), so a leak in any one of them fails that test alone.
fn expectStrictErr(comptime Args: type, json_bytes: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (try parseJsonStrict(Args, arena, json_bytes)) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try testing.expectEqualStrings(expected, msg),
    }
}

test "parseArgsStrict: a full, valid object parses every supported shape (nested struct, slice of struct/enum/string, string, ranged int, float, bool, optional)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json =
        \\{"nested":{"kind":"beta","depth":2},"items":[{"n":1},{"n":2,"label":"two"}],
        \\ "tags":["alpha","gamma"],"names":["a","b"],
        \\ "id":"x1","count":42,"ratio":2.5,"flag":true,"necessary":null}
    ;
    const parsed = switch (try parseJsonStrict(StrictArgs, arena, json)) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected refusal: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqual(StrictKind.beta, parsed.nested.kind);
    try testing.expectEqual(@as(u8, 2), parsed.nested.depth);
    try testing.expectEqual(@as(usize, 2), parsed.items.len);
    try testing.expectEqual(@as(i32, 1), parsed.items[0].n);
    try testing.expectEqualStrings("x", parsed.items[0].label);
    try testing.expectEqualStrings("two", parsed.items[1].label);
    try testing.expectEqual(@as(usize, 2), parsed.tags.len);
    try testing.expectEqual(StrictKind.gamma, parsed.tags[1]);
    try testing.expectEqualStrings("b", parsed.names[1]);
    try testing.expectEqualStrings("x1", parsed.id);
    try testing.expectEqual(@as(u16, 42), parsed.count);
    try testing.expectApproxEqAbs(@as(f32, 2.5), parsed.ratio, 0.0001);
    try testing.expect(parsed.flag);
    try testing.expectEqual(@as(?i64, null), parsed.necessary);
    try testing.expectEqual(@as(?i64, null), parsed.extra); // omitted: took its Zig default
}

test "parseArgsStrict: a field with a default may be omitted -- items/tags/names/ratio/flag/extra all take their Zig defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = switch (try parseJsonStrict(StrictArgs, arena,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"necessary":5}
    )) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u8, 0), parsed.nested.depth); // a nested field's own default too
    try testing.expectEqual(@as(usize, 0), parsed.items.len);
    try testing.expectEqual(@as(usize, 0), parsed.tags.len);
    try testing.expectEqual(@as(usize, 0), parsed.names.len);
    try testing.expectApproxEqAbs(@as(f32, 1.0), parsed.ratio, 0.0001);
    try testing.expect(!parsed.flag);
    try testing.expectEqual(@as(?i64, null), parsed.extra);
    try testing.expectEqual(@as(?i64, 5), parsed.necessary);
}

test "parseArgsStrict: an optional field with no default is required to APPEAR (finding 13) -- omitted refuses, naming the field" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1}
    , "necessary: missing required field");
}

test "parseArgsStrict: an optional field with no default still accepts an explicit JSON null once it APPEARS" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = switch (try parseJsonStrict(StrictArgs, arena,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"necessary":null}
    )) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(?i64, null), parsed.necessary);
}

test "parseArgsStrict: a non-optional STRING field refuses JSON null" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":null,"count":1,"necessary":null}
    , "id: expected a string, got null");
}

test "parseArgsStrict: a non-optional NESTED STRUCT field refuses JSON null too -- \"refuses null\" is not just a scalar rule" {
    try expectStrictErr(StrictArgs,
        \\{"nested":null,"id":"x","count":1,"necessary":null}
    , "nested: expected an object, got null");
}

test "parseArgsStrict: an enum field accepts only its tag string, never an integer -- naming the nested JSON path (finding 22's own example shape)" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":3},"id":"x","count":1,"necessary":null}
    , "nested.kind: expected one of \"alpha\", \"beta\", \"gamma\", got 3");
}

test "parseArgsStrict: an enum field refuses an unrecognized string tag too, listing every accepted tag" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"delta"},"id":"x","count":1,"necessary":null}
    , "nested.kind: expected one of \"alpha\", \"beta\", \"gamma\", got \"delta\"");
}

test "parseArgsStrict: an unknown TOP-LEVEL field is refused, naming it" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"necessary":null,"bogus":1}
    , "bogus: unknown field");
}

test "parseArgsStrict: a misspelt key is named as unknown, not reported as the required field it was meant to be" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"necesary":null}
    , "necesary: unknown field");
    // Paired positive: with no stray key, the same omission is still "missing required field".
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1}
    , "necessary: missing required field");
}

test "parseArgsStrict: an unknown NESTED field is refused, naming its dotted path" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha","bogus":1},"id":"x","count":1,"necessary":null}
    , "nested.bogus: unknown field");
}

test "parseArgsStrict: a slice of structs is parsed element-wise, naming a bracketed-then-dotted path on an element's own field failure" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"items":[{"n":1},{"n":"two"}],"id":"x","count":1,"necessary":null}
    , "items[1].n: expected an integer, got \"two\"");
}

test "parseArgsStrict: a slice of enums / a slice of strings each refuse per-element with a bracketed index" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"tags":["alpha",5],"id":"x","count":1,"necessary":null}
    , "tags[1]: expected one of \"alpha\", \"beta\", \"gamma\", got 5");
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"names":["a",5],"id":"x","count":1,"necessary":null}
    , "names[1]: expected a string, got 5");
}

test "parseArgsStrict: a non-array value for a slice field is refused" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"items":"nope","id":"x","count":1,"necessary":null}
    , "items: expected an array, got \"nope\"");
}

test "parseArgsStrict: an int field enforces its width's range in both directions, naming the Zig type" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":70000,"necessary":null}
    , "count: out of range for u16: got 70000");
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":-1,"necessary":null}
    , "count: out of range for u16: got -1");
}

test "parseArgsStrict: an int field refuses a JSON float, never silently truncating it" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1.5,"necessary":null}
    , "count: expected an integer, got 1.5");
}

test "parseArgsStrict: a float field accepts an integer JSON literal too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = switch (try parseJsonStrict(StrictArgs, arena,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"ratio":3,"necessary":null}
    )) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectApproxEqAbs(@as(f32, 3.0), parsed.ratio, 0.0001);
}

test "parseArgsStrict: a float field refuses a non-numeric value" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"ratio":"x","necessary":null}
    , "ratio: expected a number, got \"x\"");
}

test "parseArgsStrict: a bool field refuses a non-boolean value" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"flag":1,"necessary":null}
    , "flag: expected a boolean, got 1");
}

test "parseArgsStrict: a []const u8 field refuses a non-string value" {
    try expectStrictErr(StrictArgs,
        \\{"nested":{"kind":"alpha"},"id":5,"count":1,"necessary":null}
    , "id: expected a string, got 5");
}

test "parseArgsStrict: a non-object top-level `arguments` value is refused with a BARE message (empty path: no leading \"nil: \")" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (try parseArgsStrict(StrictArgs, arena, Value{ .integer = 5 })) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try testing.expectEqualStrings("expected an object, got 5", msg),
    }
}

// ── tagged unions, and schema/parser agreement ────────────────────────────────────────────────────

/// Every union form at once: void variants (`start`, `end`) beside a keyed one (`offset`); an
/// untagged string beside a keyed string (`text`/`path`, exe_run's argument shape); and keyed struct
/// and slice payloads (`exits`/`line`/`any`), nested inside optionals and slices.
const UnionFrom = union(enum) { start, end, offset: u64 };

const UnionArg = union(enum) {
    text: []const u8,
    path: []const u8,
    pub const mcp_untagged = .text;
};

const UnionCondition = union(enum) {
    exits: struct { pid: i32, start_time: ?u64 = null },
    line: struct { path: []const u8, from: UnionFrom },
    any: []const UnionArg,
};

const UnionArgs = struct {
    cond: UnionCondition,
    args: []const UnionArg = &.{},
    from: ?UnionFrom = null,
};

/// `v` as an integer, by the JSON Schema meaning of the word: a `.integer`, or the digits of a
/// `.number_string` std.json kept because they overflow an i64.
fn integerOf(v: Value) ?i128 {
    return switch (v) {
        .integer => |n| n,
        .number_string => |digits| std.fmt.parseInt(i128, digits, 10) catch null,
        else => null,
    };
}

/// A JSON Schema validator for exactly the keywords `schemaFor` emits (`type`, `enum`, `minimum`,
/// `maximum`, `properties`, `required`, `additionalProperties`, `items`, `oneOf`, `anyOf`) -- written
/// against the JSON Schema meaning of each, never against `parseValue`, so the agreement tests below
/// compare two independent readings of one type. An unknown keyword fails the test rather than being
/// ignored, so a new emitted keyword cannot silently go unchecked.
fn schemaAccepts(schema: Value, v: Value) error{UnknownSchemaKeyword}!bool {
    const s = schema.object;
    var it = s.iterator();
    while (it.next()) |kv| {
        const known = [_][]const u8{ "type", "enum", "minimum", "maximum", "properties", "required", "additionalProperties", "items", "oneOf", "anyOf" };
        for (known) |k| {
            if (std.mem.eql(u8, k, kv.key_ptr.*)) break;
        } else return error.UnknownSchemaKeyword;
    }
    if (s.get("oneOf")) |alts| {
        var n: usize = 0;
        for (alts.array.items) |a| {
            if (try schemaAccepts(a, v)) n += 1;
        }
        if (n != 1) return false;
    }
    if (s.get("anyOf")) |alts| {
        var any = false;
        for (alts.array.items) |a| {
            if (try schemaAccepts(a, v)) any = true;
        }
        if (!any) return false;
    }
    if (s.get("type")) |t| {
        const ty = t.string;
        const ok = if (std.mem.eql(u8, ty, "object")) v == .object else if (std.mem.eql(u8, ty, "array")) v == .array else if (std.mem.eql(u8, ty, "string")) v == .string else if (std.mem.eql(u8, ty, "integer")) integerOf(v) != null else if (std.mem.eql(u8, ty, "number")) (v == .integer or v == .float or v == .number_string) else if (std.mem.eql(u8, ty, "boolean")) v == .bool else if (std.mem.eql(u8, ty, "null")) v == .null else return error.UnknownSchemaKeyword;
        if (!ok) return false;
    }
    if (s.get("enum")) |e| {
        if (v != .string) return false;
        for (e.array.items) |m| {
            if (std.mem.eql(u8, m.string, v.string)) break;
        } else return false;
    }
    if (integerOf(v)) |n| {
        const bound = struct {
            fn of(b: Value) i128 {
                return integerOf(b).?;
            }
        };
        if (s.get("minimum")) |m| if (n < bound.of(m)) return false;
        if (s.get("maximum")) |m| if (n > bound.of(m)) return false;
    }
    if (v == .object) {
        const props = if (s.get("properties")) |p| p.object else null;
        if (s.get("required")) |req| for (req.array.items) |r| {
            if (v.object.get(r.string) == null) return false;
        };
        var vit = v.object.iterator();
        while (vit.next()) |kv| {
            const sub = if (props) |p| p.get(kv.key_ptr.*) else null;
            if (sub) |sch| {
                if (!try schemaAccepts(sch, kv.value_ptr.*)) return false;
            } else if (s.get("additionalProperties")) |ap| {
                if (ap == .bool and !ap.bool) return false;
            }
        }
    }
    if (v == .array) if (s.get("items")) |items| for (v.array.items) |item| {
        if (!try schemaAccepts(items, item)) return false;
    };
    return true;
}

/// For each of `accepted` and `refused`: `schemaFor(Args)` and `parseArgsStrict(Args)` must give the
/// same verdict, and that verdict must be the listed one -- so a case where the two agree only by
/// both being wrong fails too.
fn expectAgreement(comptime Args: type, accepted: []const []const u8, refused: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try std.json.parseFromSliceLeaky(Value, arena, schemaFor(Args), .{});
    for ([_][]const []const u8{ accepted, refused }, [_]bool{ true, false }) |cases, want| {
        for (cases) |json| {
            const instance = try std.json.parseFromSliceLeaky(Value, arena, json, .{});
            const by_schema = try schemaAccepts(schema, instance);
            const by_parser = try parseArgsStrict(Args, arena, instance) == .ok;
            if (by_schema != want or by_parser != want) {
                std.debug.print("disagreement on {s}: want {}, schema says {}, parser says {}\n", .{ json, want, by_schema, by_parser });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "schemaFor/parseArgsStrict agree over a union-bearing Args type: every accepted form, and every refused one (unknown tag, missing tag, foreign payload key, wrong form)" {
    try expectAgreement(UnionArgs, &.{
        \\{"cond":{"exits":{"pid":5}}}
        ,
        \\{"cond":{"exits":{"pid":5,"start_time":null}}}
        ,
        \\{"cond":{"line":{"path":"/x","from":"start"}},"from":"end"}
        ,
        \\{"cond":{"line":{"path":"/x","from":{"offset":7}}},"args":["a",{"path":"/p"}]}
        ,
        \\{"cond":{"any":["a",{"path":"/b"}]},"from":null}
        ,
        \\{"cond":{"any":[]},"from":{"offset":0}}
    }, &.{
        \\{"cond":{}}
        ,
        \\{"cond":{"exits":{"pid":5},"line":{"path":"/x","from":"end"}}}
        ,
        \\{"cond":{"bogus":{"pid":5}}}
        ,
        \\{"cond":{"exits":{"pid":5,"path":"/x"}}}
        ,
        \\{"cond":{"exits":{}}}
        ,
        \\{"cond":"exits"}
        ,
        \\{"cond":null}
        ,
        \\{"cond":{"line":{"path":"/x","from":{"start":{}}}}}
        ,
        \\{"cond":{"line":{"path":"/x","from":"offset"}}}
        ,
        \\{"cond":{"line":{"path":"/x","from":"middle"}}}
        ,
        \\{"cond":{"line":{"path":"/x","from":{"offset":-1}}}}
        ,
        \\{"cond":{"exits":{"pid":5}},"args":[42]}
        ,
        \\{"cond":{"exits":{"pid":5}},"args":[{"text":"a"}]}
        ,
        \\{"cond":{"exits":{"pid":5}},"args":[{"path":5}]}
        ,
        \\{"cond":{"exits":{"pid":5}},"args":[{"path":"/a","text":"b"}]}
        ,
        \\{"cond":{"exits":{"pid":3000000000}}}
        ,
        \\{"cond":{"exits":{"pid":5}},"extra":1}
    });
}

test "schemaFor/parseArgsStrict agree over StrictArgs too: a nullable required field, and an int width's range, are advertised exactly as enforced" {
    try expectAgreement(StrictArgs, &.{
        \\{"nested":{"kind":"alpha"},"id":"x","count":1,"necessary":null}
        ,
        \\{"nested":{"kind":"beta","depth":255},"id":"x","count":65535,"necessary":5,"extra":null}
    }, &.{
        \\{"nested":{"kind":"alpha"},"id":"x","count":70000,"necessary":null}
        ,
        \\{"nested":{"kind":"alpha","depth":-1},"id":"x","count":1,"necessary":null}
        ,
        \\{"nested":{"kind":"alpha"},"id":"x","count":1}
        ,
        \\{"nested":{"kind":"alpha"},"id":null,"count":1,"necessary":null}
    });
}

test "schemaFor: a union-bearing schema is a oneOf per union, carries no raw newline, and every union site is additionalProperties:false" {
    const schema_json = schemaFor(UnionArgs);
    try testing.expect(std.mem.findScalar(u8, schema_json, '\n') == null);
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, schema_json, .{});
    defer parsed.deinit();
    const props = parsed.value.object.get("properties").?.object;

    const cond = props.get("cond").?.object.get("oneOf").?.array.items;
    try testing.expectEqual(@as(usize, 3), cond.len);
    for (cond, [_][]const u8{ "exits", "line", "any" }) |entry, tag| {
        try testing.expectEqualStrings("object", entry.object.get("type").?.string);
        try testing.expectEqualStrings(tag, entry.object.get("required").?.array.items[0].string);
        try testing.expect(!entry.object.get("additionalProperties").?.bool);
    }

    const args = props.get("args").?.object.get("items").?.object.get("oneOf").?.array.items;
    try testing.expectEqual(@as(usize, 2), args.len);
    try testing.expectEqualStrings("string", args[0].object.get("type").?.string); // untagged, bare

    // `from: ?UnionFrom`: nullable, and the void variants share ONE string-enum entry.
    const from = props.get("from").?.object.get("anyOf").?.array.items;
    const from_forms = from[0].object.get("oneOf").?.array.items;
    try testing.expectEqual(@as(usize, 2), from_forms.len);
    try testing.expectEqual(@as(usize, 2), from_forms[0].object.get("enum").?.array.items.len);
    try testing.expectEqualStrings("null", from[1].object.get("type").?.string);
}

test "parseArgsStrict: a union parses each of its forms to the right variant" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = switch (try parseJsonStrict(UnionArgs, arena,
        \\{"cond":{"line":{"path":"/x","from":{"offset":7}}},"args":["a",{"path":"/p"}],"from":"end"}
    )) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected refusal: {s}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqualStrings("/x", parsed.cond.line.path);
    try testing.expectEqual(@as(u64, 7), parsed.cond.line.from.offset);
    try testing.expectEqualStrings("a", parsed.args[0].text);
    try testing.expectEqualStrings("/p", parsed.args[1].path);
    try testing.expect(parsed.from.? == .end);
}

test "parseArgsStrict: each union refusal names the JSON path it happened at" {
    try expectStrictErr(UnionArgs,
        \\{"cond":{}}
    , "cond: missing variant tag: expected exactly one key, one of \"exits\", \"line\", \"any\"");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"exits":{"pid":5},"any":[]}}
    , "cond: expected exactly one variant key, one of \"exits\", \"line\", \"any\", got 2 keys");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"bogus":{}}}
    , "cond.bogus: unknown variant tag; expected one of \"exits\", \"line\", \"any\"");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"exits":{"pid":5,"path":"/x"}}}
    , "cond.exits.path: unknown field");
    try expectStrictErr(UnionArgs,
        \\{"cond":"exits"}
    , "cond: expected an object with exactly one key, one of \"exits\", \"line\", \"any\", got \"exits\"");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"line":{"path":"/x","from":{"start":{}}}}}
    , "cond.line.from.start: \"start\" takes no payload; write it as the string \"start\"");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"line":{"path":"/x","from":"offset"}}}
    , "cond.line.from: \"offset\" carries a payload; write it as {\"offset\": ...}");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"line":{"path":"/x","from":"middle"}}}
    , "cond.line.from: expected one of \"start\", \"end\", or an object with exactly one key, one of \"offset\", got \"middle\"");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"any":[{"text":"a"}]}}
    , "cond.any[0].text: \"text\" is written bare, never as a key; expected a string, or an object with exactly one key, one of \"path\"");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"exits":{"pid":5}},"args":["a",42]}
    , "args[1]: expected a string, or an object with exactly one key, one of \"path\", got 42");
    try expectStrictErr(UnionArgs,
        \\{"cond":{"exits":{"pid":5}},"args":[{"path":5}]}
    , "args[0].path: expected a string, got 5");
}

fn strictNoopHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: StrictArgs, cancel: *const Cancel) Outcome {
    _ = ctx;
    _ = gpa;
    _ = io;
    _ = arena;
    _ = cancel;
    _ = args;
    return Outcome.ok("ok");
}

fn strictTools() [1]Tool(void) {
    return .{def(void, StrictArgs, "strict_test", "exercises the strict parser end to end", .{}, strictNoopHandler)};
}

test "tools/call: an invalid argument's isError text is \"invalid arguments: <path>: <message>\" -- def's call wrapper, end to end" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = strictTools();
    const req = "{\"jsonrpc\":\"2.0\",\"id\":90,\"method\":\"tools/call\",\"params\":{\"name\":\"strict_test\",\"arguments\":{\"nested\":{\"kind\":3},\"id\":\"x\",\"count\":1,\"necessary\":null}}}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const line = std.mem.trim(u8, out, "\n");
    const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("result").?.object;
    try testing.expect(result.get("isError").?.bool);
    const text = result.get("content").?.array.items[0].object.get("text").?.string;
    try testing.expectEqualStrings("invalid arguments: nested.kind: expected one of \"alpha\", \"beta\", \"gamma\", got 3", text);
}

test "mcp: tools/call succeeds, and unknown/invalid arguments come back as isError, not a protocol error" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();

    // Success.
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\",\"loud\":true}}}\n";
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const line = std.mem.trim(u8, out, "\n");
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        try testing.expect(!result.get("isError").?.bool);
        const text = result.get("content").?.array.items[0].object.get("text").?.string;
        try testing.expectEqualStrings("hi!", text);
        try testing.expect(parsed.value.object.get("error") == null);
    }
    // The handler itself refuses -- isError:true, not a JSON-RPC error.
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"explode\"}}}\n";
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const line = std.mem.trim(u8, out, "\n");
        const is_error = try expectJsonField(gpa, line, &.{ "result", "isError" }, bool);
        try testing.expect(is_error);
        try testing.expect(std.mem.find(u8, line, "\"error\"") == null); // never a protocol error
    }
    // An unknown tool is a JSON-RPC error (-32602), not a silent no-op.
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\",\"arguments\":{}}}\n";
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const line = std.mem.trim(u8, out, "\n");
        try testing.expect(std.mem.find(u8, line, "\"error\"") != null);
    }
    // An unknown FIELD is refused (unknown fields are never silently dropped): isError:true.
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\",\"bogus\":1}}}\n";
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const line = std.mem.trim(u8, out, "\n");
        const is_error = try expectJsonField(gpa, line, &.{ "result", "isError" }, bool);
        try testing.expect(is_error);
    }
}

test "mcp: an id-less notification is never answered, but the request after it still is" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const req =
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    const only = lines.next().?;
    try testing.expect(lines.next() == null); // exactly one response line
    try testing.expect(std.mem.find(u8, only, "\"id\":7") != null);
}

test "mcp: malformed JSON is answered with a JSON-RPC parse error, not a crash" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const out = try runOnce(gpa, io, &tools, "{ this is not json\n");
    defer gpa.free(out);
    const line = std.mem.trim(u8, out, "\n");
    const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, -32700), parsed.value.object.get("error").?.object.get("code").?.integer);
}

test "mcp: a non-integer numeric id round-trips instead of being echoed as null (review finding 21)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const parsed = try std.json.parseFromSlice(Value, gpa, std.mem.trim(u8, out, "\n"), .{});
    defer parsed.deinit();
    const id = parsed.value.object.get("id").?;
    try testing.expect(id != .null);
    try testing.expectApproxEqAbs(@as(f64, 1.5), id.float, 0.0001);
}

test "mcp: a bool, array, or object id is refused -32600, never answered as if it were valid (review finding 21)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const bad_ids = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":[1,2],\"method\":\"ping\"}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":{\"a\":1},\"method\":\"ping\"}\n",
    };
    for (bad_ids) |req| {
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const line = std.mem.trim(u8, out, "\n");
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(i64, -32600), parsed.value.object.get("error").?.object.get("code").?.integer);
    }
}

test "serve: a request line beyond the size cap is answered -32600 (never grown further), and the NEXT line still gets served (review finding 14)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();

    const huge_len = Server(void).max_line_bytes + 1024;
    const huge = try gpa.alloc(u8, huge_len);
    defer gpa.free(huge);
    @memset(huge, 'x');

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    try input.appendSlice(gpa, huge);
    try input.append(gpa, '\n');
    try input.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":80,\"method\":\"ping\"}\n");

    const out = try runOnce(gpa, io, &tools, input.items);
    defer gpa.free(out);

    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    const first = lines.next() orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, first, "\"code\":-32600") != null);
    const second = lines.next() orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, second, "\"id\":80") != null);
    try testing.expect(lines.next() == null);
}

test "DispatchTask.run: an OOM anywhere in handleOne answers the static preformatted -32603 line, never drops the response (review finding 15)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    // Fails EVERY allocation from the first, including the "Parse error" answer for a line that is
    // not JSON -- exactly the case a dynamically-built fallback response could not survive, which
    // is why the real fix never routes through an allocator at all.
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var srv = Server(void).init(failing.allocator(), io, {}, &tools, "s", "0");
    defer srv.deinit();

    const task = try gpa.create(Server(void).DispatchTask);
    task.* = .{ .server = &srv, .arena = .init(gpa) }; // `request` null: not JSON

    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    task.run(&writer.writer);

    try testing.expectEqualStrings(oom_response_line ++ "\n", writer.written());
}

const SlowArgs = struct { marker: u8, ms: i64 };

var concurrency_inflight: std.atomic.Value(u32) = .init(0);
var concurrency_peak: std.atomic.Value(u32) = .init(0);

fn slowHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: SlowArgs, cancel: *const Cancel) Outcome {
    _ = ctx;
    _ = cancel;
    const n = concurrency_inflight.fetchAdd(1, .monotonic) + 1;
    var peak = concurrency_peak.load(.monotonic);
    while (n > peak) {
        peak = concurrency_peak.cmpxchgWeak(peak, n, .monotonic, .monotonic) orelse n;
    }
    Io.sleep(io, .fromMilliseconds(args.ms), .awake) catch {};
    _ = concurrency_inflight.fetchSub(1, .monotonic);
    const text = arena.alloc(u8, 4000) catch return Outcome.err("oom");
    @memset(text, args.marker);
    _ = gpa;
    return Outcome.ok(text);
}

fn slowTools() [1]Tool(void) {
    return .{def(void, SlowArgs, "slow", "sleeps then returns a marker-filled block", .{}, slowHandler)};
}

test "mcp: two slow tools/call requests overlap, and their responses are never interleaved" {
    concurrency_inflight.store(0, .monotonic);
    concurrency_peak.store(0, .monotonic);
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = slowTools();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"slow\",\"arguments\":{\"marker\":65,\"ms\":40}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"slow\",\"arguments\":{\"marker\":66,\"ms\":10}}}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);

    // Overlap actually happened: both handlers were inside their sleep at the same time.
    try testing.expectEqual(@as(u32, 2), concurrency_peak.load(.monotonic));

    // Never interleaved: exactly two complete, individually-valid JSON-RPC response lines, one
    // per id, each carrying its own marker run with no stray bytes from the other.
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    var count: usize = 0;
    var saw_a = false;
    var saw_b = false;
    while (lines.next()) |line| {
        count += 1;
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const text = parsed.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try testing.expectEqual(@as(usize, 4000), text.len);
        const marker = text[0];
        try testing.expect(marker == 65 or marker == 66);
        for (text) |b| try testing.expectEqual(marker, b); // homogeneous: no torn write from the other call
        if (marker == 65) saw_a = true;
        if (marker == 66) saw_b = true;
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expect(saw_a and saw_b);
}

// ── cancellation, EOF, and the per-root mutation lock (docs/server.md; 01M2JCA4H) ─────────────────

const WaitArgs = struct { max_ms: i64, poll_ms: i64 = 10 };
var wait_stopped_early: std.atomic.Value(bool) = .init(false);

/// A wait-class ("read-only", default `cancel = .cancelable`) tool that polls `cancel` every
/// `poll_ms` -- the cooperative behaviour docs/server.md expects of a real `wait` tool.
fn waitHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: WaitArgs, cancel: *const Cancel) Outcome {
    _ = ctx;
    _ = gpa;
    _ = arena;
    var waited: i64 = 0;
    while (waited < args.max_ms) {
        if (cancel.isRequested()) {
            wait_stopped_early.store(true, .monotonic);
            return Outcome.ok("cancelled");
        }
        Io.sleep(io, .fromMilliseconds(args.poll_ms), .awake) catch {};
        waited += args.poll_ms;
    }
    return Outcome.ok("finished waiting");
}

fn waitTools() [1]Tool(void) {
    return .{def(void, WaitArgs, "wait", "test wait-class tool; polls Cancel", .{}, waitHandler)};
}

const WriteArgs = struct { root: []const u8, ms: i64 };
var write_inflight: std.atomic.Value(u32) = .init(0);
var write_peak: std.atomic.Value(u32) = .init(0);
var write_completed: std.atomic.Value(u32) = .init(0);

/// A write-class (`runs_to_completion`, root-locked) tool that never looks at `cancel` at all -- exactly what a
/// real `edt_*`/`git_*` write does (docs/server.md: "runs to completion or refusal").
fn writeHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: WriteArgs, cancel: *const Cancel) Outcome {
    _ = ctx;
    _ = gpa;
    _ = arena;
    _ = cancel;
    const n = write_inflight.fetchAdd(1, .monotonic) + 1;
    var peak = write_peak.load(.monotonic);
    while (n > peak) peak = write_peak.cmpxchgWeak(peak, n, .monotonic, .monotonic) orelse n;
    Io.sleep(io, .fromMilliseconds(args.ms), .awake) catch {};
    _ = write_inflight.fetchSub(1, .monotonic);
    _ = write_completed.fetchAdd(1, .monotonic);
    return Outcome.ok("written");
}

fn writeTools() [1]Tool(void) {
    return .{def(void, WriteArgs, "write", "test write-class tool", .{ .cancel = .runs_to_completion, .lock = .root }, writeHandler)};
}

fn waitAndWriteTools() [2]Tool(void) {
    return .{
        def(void, WaitArgs, "wait", "test wait-class tool; polls Cancel", .{}, waitHandler),
        def(void, WriteArgs, "write", "test write-class tool", .{ .cancel = .runs_to_completion, .lock = .root }, writeHandler),
    };
}

fn countLines(s: []const u8) usize {
    var it = std.mem.tokenizeScalar(u8, s, '\n');
    var n: usize = 0;
    while (it.next() != null) n += 1;
    return n;
}

fn resetWriteCounters() void {
    write_inflight.store(0, .monotonic);
    write_peak.store(0, .monotonic);
    write_completed.store(0, .monotonic);
}

fn nowTs(io: Io) Io.Timestamp {
    return Io.Clock.awake.now(io);
}

fn elapsedMs(io: Io, start: Io.Timestamp) i64 {
    const end = nowTs(io);
    const ns: i64 = @intCast(end.nanoseconds - start.nanoseconds);
    return @divTrunc(ns, std.time.ns_per_ms);
}

test "mcp: notifications/cancelled ends an in-flight wait-class call quickly, and its response is dropped" {
    wait_stopped_early.store(false, .monotonic);
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitTools();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":2000,\"poll_ms\":10}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":20}}\n";
    const start = nowTs(io);
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const elapsed = elapsedMs(io, start);

    try testing.expect(wait_stopped_early.load(.monotonic));
    try testing.expect(elapsed < 500); // far short of the 2000ms it would take to finish unwatched
    try testing.expectEqual(@as(usize, 0), countLines(out)); // dropped: never answered
}

test "mcp: notifications/cancelled never interrupts a write-class call, and its response IS delivered" {
    resetWriteCounters();
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = writeTools();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":80}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":21}}\n";
    const start = nowTs(io);
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const elapsed = elapsedMs(io, start);

    try testing.expectEqual(@as(u32, 1), write_completed.load(.monotonic));
    try testing.expect(elapsed >= 70); // ran to completion, not cut short
    try testing.expectEqual(@as(usize, 1), countLines(out)); // never dropped: writes always answer
    try testing.expect(std.mem.find(u8, out, "\"id\":21") != null);
}

test "mcp: two write calls on the SAME root serialize; on two DIFFERENT roots they overlap" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = writeTools();

    resetWriteCounters();
    const same_root_req =
        "{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":60}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":10}}}\n";
    {
        const out = try runOnce(gpa, io, &tools, same_root_req);
        defer gpa.free(out);
        try testing.expectEqual(@as(usize, 2), countLines(out));
    }
    try testing.expectEqual(@as(u32, 1), write_peak.load(.monotonic)); // never overlapped
    try testing.expectEqual(@as(u32, 2), write_completed.load(.monotonic));

    resetWriteCounters();
    const two_root_req =
        "{\"jsonrpc\":\"2.0\",\"id\":32,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":60}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":33,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/tmp\",\"ms\":10}}}\n";
    {
        const out = try runOnce(gpa, io, &tools, two_root_req);
        defer gpa.free(out);
        try testing.expectEqual(@as(usize, 2), countLines(out));
    }
    try testing.expectEqual(@as(u32, 2), write_peak.load(.monotonic)); // ran in parallel
}

test "mcp: stdin EOF ends an in-flight wait-class call's polling loop before its own deadline" {
    wait_stopped_early.store(false, .monotonic);
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitTools();
    // A single request, no cancellation notification -- EOF (the end of `input`) is the only thing
    // that can end this call early. Unlike an explicit `notifications/cancelled`, EOF does not
    // suppress the response: the handler noticed `isRequested` and returned promptly, so its
    // (quick) answer is still delivered -- this is what keeps an ordinary fast non-write call
    // dispatched right at the tail of input (no cancellation intended at all) from losing its
    // answer merely because it was still "in flight" the instant EOF was detected.
    const req = "{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":2000,\"poll_ms\":10}}}\n";
    const start = nowTs(io);
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const elapsed = elapsedMs(io, start);

    try testing.expect(wait_stopped_early.load(.monotonic));
    try testing.expect(elapsed < 500); // far short of the 2000ms max_ms
    try testing.expectEqual(@as(usize, 1), countLines(out));
    try testing.expect(std.mem.find(u8, out, "\"id\":40") != null);
}

test "mcp: stdin EOF lets an in-flight write-class call finish before serve returns" {
    resetWriteCounters();
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = writeTools();
    const req = "{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":80}}}\n";
    const start = nowTs(io);
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    const elapsed = elapsedMs(io, start);

    try testing.expectEqual(@as(u32, 1), write_completed.load(.monotonic));
    try testing.expect(elapsed >= 70); // serve() waited for it (Io.Group.await), not cut short
    try testing.expectEqual(@as(usize, 1), countLines(out));
}

test "mcp: a cancelled wait-class call and a concurrently in-flight write-class call both behave correctly" {
    wait_stopped_early.store(false, .monotonic);
    resetWriteCounters();
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitAndWriteTools();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":2000,\"poll_ms\":10}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":80}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":50}}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);

    try testing.expect(wait_stopped_early.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), write_completed.load(.monotonic));
    // Only the write's response survives -- the wait's was dropped.
    try testing.expectEqual(@as(usize, 1), countLines(out));
    try testing.expect(std.mem.find(u8, out, "\"id\":51") != null);
    try testing.expect(std.mem.find(u8, out, "\"id\":50") == null);
}

// ── the loop's own refusals and table hygiene (review wave 2: A2, A20, A21, NITs) ─────────────────

/// Like `runOnce`, but over a caller-owned server, so a test can configure it first and assert on
/// its tables after `serve` returned.
fn runChecked(gpa: Allocator, srv: *Server(void), input: []const u8) ![]u8 {
    var reader: Io.Reader = .fixed(input);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);
    return gpa.dupe(u8, writer.written());
}

fn fixedHint(arena: Allocator, io: Io) ?[]const u8 {
    _ = arena;
    _ = io;
    return "/the/enclosing/tree";
}

test "tools/call: a relative or empty root is refused (isError, naming the hint) before any handler or resolver runs; an absolute root still runs (review A2)" {
    resetWriteCounters();
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitAndWriteTools();
    var srv = Server(void).init(gpa, io, {}, &tools, "s", "0");
    defer srv.deinit();
    srv.root_hint = fixedHint;
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":60,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"main\",\"ms\":1}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":61,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"\",\"ms\":1}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":62,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":1}}}\n";
    const out = try runChecked(gpa, &srv, req);
    defer gpa.free(out);

    try testing.expectEqual(@as(u32, 1), write_completed.load(.monotonic)); // only the absolute root ran
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    var refused: usize = 0;
    var ran: usize = 0;
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        const text = result.get("content").?.array.items[0].object.get("text").?.string;
        if (result.get("isError").?.bool) {
            refused += 1;
            try testing.expect(std.mem.find(u8, text, "absolute path") != null);
            try testing.expect(std.mem.find(u8, text, "/the/enclosing/tree") != null);
        } else {
            ran += 1;
            try testing.expectEqualStrings("written", text);
        }
    }
    try testing.expectEqual(@as(usize, 2), refused);
    try testing.expectEqual(@as(usize, 1), ran);
}

test "serve: a root's lock leaves the table once no call holds it -- distinct roots never accumulate (review NIT)" {
    resetWriteCounters();
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = writeTools();
    var srv = Server(void).init(gpa, io, {}, &tools, "s", "0");
    defer srv.deinit();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":63,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":30}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":64,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/\",\"ms\":1}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":65,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/nonexistent-root-a\",\"ms\":1}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":66,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/nonexistent-root-b\",\"ms\":1}}}\n";
    const out = try runChecked(gpa, &srv, req);
    defer gpa.free(out);
    try testing.expectEqual(@as(usize, 4), countLines(out));
    try testing.expectEqual(@as(u32, 4), write_completed.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), srv.root_locks.count());
}

test "tools/call: a cancelable call refused before its handler (non-object arguments, or an id that cannot be keyed) leaves no cancellation entry behind (review A20)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitTools();
    var srv = Server(void).init(gpa, io, {}, &tools, "s", "0");
    defer srv.deinit();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":[]}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":1}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ping\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7}}\n";
    const out = try runChecked(gpa, &srv, req);
    defer gpa.free(out);
    try testing.expectEqual(@as(u32, 0), srv.cancels.count());
    try testing.expect(std.mem.find(u8, out, "\"code\":-32602") != null); // the non-object arguments
    try testing.expect(std.mem.find(u8, out, "\"code\":-32600") != null); // the bool id
    try testing.expect(std.mem.find(u8, out, "\"id\":8") != null); // later requests still served
}

test "tools/call: two float ids are cancelled independently -- cancelling 1.5 never touches 2.5 (review A21)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitTools();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":300,\"poll_ms\":5}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2.5,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":300,\"poll_ms\":5}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1.5}}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    // 1.5 was cancelled (dropped); 2.5 was only stopped by end of input, so it IS answered.
    try testing.expectEqual(@as(usize, 1), countLines(out));
    try testing.expect(std.mem.find(u8, out, "\"id\":2.5") != null);
}

test "tools/call: a cancelable call reusing an in-flight id is refused -32600 and the first call is unaffected; a null id is answered but never registered (review A21)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitTools();
    var srv = Server(void).init(gpa, io, {}, &tools, "s", "0");
    defer srv.deinit();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":300,\"poll_ms\":5}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":300,\"poll_ms\":5}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":1}}}\n";
    const out = try runChecked(gpa, &srv, req);
    defer gpa.free(out);
    try testing.expectEqual(@as(usize, 3), countLines(out));
    var dup_refusals: usize = 0;
    var results_for_9: usize = 0;
    var null_results: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        const id = o.get("id").?;
        if (o.get("error")) |e| {
            try testing.expectEqual(@as(i64, -32600), e.object.get("code").?.integer);
            try testing.expectEqual(@as(i64, 9), id.integer);
            dup_refusals += 1;
        } else if (id == .null) {
            null_results += 1;
        } else {
            try testing.expectEqual(@as(i64, 9), id.integer);
            results_for_9 += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), dup_refusals);
    try testing.expectEqual(@as(usize, 1), results_for_9);
    try testing.expectEqual(@as(usize, 1), null_results);
    try testing.expectEqual(@as(u32, 0), srv.cancels.count());
}

test "mcp: an id too large for f64 (1e400) is echoed byte for byte and a float literal is echoed as its number -- every response line is valid JSON, never inf (review A21's inf claim, refuted)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const out = try runOnce(gpa, io, &tools, "{\"jsonrpc\":\"2.0\",\"id\":1e400,\"method\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"id\":2e1,\"method\":\"ping\"}\n");
    defer gpa.free(out);
    try testing.expect(std.mem.find(u8, out, "inf") == null);
    try testing.expect(std.mem.find(u8, out, "\"id\":1e400,") != null);
    var saw_twenty = false;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{}); // every line is JSON
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("error") == null);
        switch (parsed.value.object.get("id").?) {
            .integer => |n| saw_twenty = saw_twenty or n == 20,
            .float => |f| saw_twenty = saw_twenty or f == 20,
            else => {},
        }
    }
    try testing.expect(saw_twenty);
}

test "DispatchTask.run: an OOM after the id was parsed answers -32603 carrying that id, not null (review A21)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    var saw_id = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var srv = Server(void).init(failing.allocator(), io, {}, &tools, "s", "0");
        defer srv.deinit();
        const task = try gpa.create(Server(void).DispatchTask);
        task.* = .{ .server = &srv, .arena = .init(gpa) };
        try task.parse("{\"jsonrpc\":\"2.0\",\"id\":\"req-77\",\"method\":\"ping\"}");
        var writer: Io.Writer.Allocating = .init(gpa);
        defer writer.deinit();
        // `run` frees `task` through the server's (failing) allocator, which never fails a free --
        // the same block `gpa.create` made underneath.
        task.run(&writer.writer);
        const line = std.mem.trim(u8, writer.written(), "\n");
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{}); // always one valid line
        defer parsed.deinit();
        const e = parsed.value.object.get("error") orelse continue; // this index let the ping succeed
        if (e.object.get("code").?.integer != -32603) continue;
        const id = parsed.value.object.get("id").?;
        if (id == .string) {
            try testing.expectEqualStrings("req-77", id.string);
            saw_id = true;
        }
    }
    try testing.expect(saw_id);
}

test "serve: at the in-flight cap a request is answered -32000 at once, and cancellation/EOF are still read (review NIT: the cap used to stall the reader)" {
    wait_stopped_early.store(false, .monotonic);
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitTools();
    var srv = Server(void).init(gpa, io, {}, &tools, "s", "0");
    defer srv.deinit();
    srv.max_inflight = 2;
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":90,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":3000,\"poll_ms\":5}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":91,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":3000,\"poll_ms\":5}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":92,\"method\":\"ping\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":90}}\n";
    const start = nowTs(io);
    const out = try runChecked(gpa, &srv, req);
    defer gpa.free(out);
    const elapsed = elapsedMs(io, start);

    try testing.expect(elapsed < 1500); // never waited for a 3000 ms call to free a slot
    // 90 cancelled (dropped), 91 stopped by EOF (answered), 92 refused busy, the notification ignored.
    try testing.expectEqual(@as(usize, 2), countLines(out));
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    var saw_busy = false;
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const id = parsed.value.object.get("id").?.integer;
        if (parsed.value.object.get("error")) |e| {
            try testing.expectEqual(@as(i64, 92), id);
            try testing.expectEqual(@as(i64, -32000), e.object.get("code").?.integer);
            saw_busy = true;
        } else try testing.expectEqual(@as(i64, 91), id);
    }
    try testing.expect(saw_busy);
}

const NoRootArgs = struct { ms: i64 };

/// What `server_install` is shaped like: no `root`, and an effect that has happened by the time a
/// cancel could land, so it must not be cancelable.
fn noRootHandler(_: void, _: Allocator, io: Io, _: Allocator, args: NoRootArgs, _: *const Cancel) Outcome {
    Io.sleep(io, .fromMilliseconds(args.ms), .awake) catch {};
    _ = write_completed.fetchAdd(1, .monotonic);
    return Outcome.ok("done");
}

test "mcp: a runs_to_completion call with no lock (the shape of server_install) still answers when cancelled mid-flight" {
    resetWriteCounters();
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = [_]Tool(void){def(void, NoRootArgs, "install", "no root, not cancelable", .{ .destructive = true, .cancel = .runs_to_completion }, noRootHandler)};
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"tools/call\",\"params\":{\"name\":\"install\",\"arguments\":{\"ms\":60}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":41}}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    try testing.expectEqual(@as(u32, 1), write_completed.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), countLines(out));
    try testing.expect(std.mem.find(u8, out, "\"id\":41") != null);

    // The same tool left cancelable loses its response: the annotation is what keeps it.
    resetWriteCounters();
    const droppable = [_]Tool(void){def(void, NoRootArgs, "install", "no root, cancelable", .{}, noRootHandler)};
    const dropped = try runOnce(gpa, io, &droppable, req);
    defer gpa.free(dropped);
    try testing.expectEqual(@as(usize, 0), countLines(dropped));
}

test "mcp: a request that carries an id and the method notifications/cancelled is answered once, -32601, and cancels nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = waitTools();
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":6}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"wait\",\"arguments\":{\"max_ms\":60,\"poll_ms\":5}}}\n";
    const out = try runOnce(gpa, io, &tools, req);
    defer gpa.free(out);
    try testing.expectEqual(@as(usize, 2), countLines(out));
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    var saw_refusal = false;
    var saw_call = false;
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
        defer parsed.deinit();
        const id = parsed.value.object.get("id").?.integer;
        if (id == 5) {
            try testing.expectEqual(@as(i64, -32601), parsed.value.object.get("error").?.object.get("code").?.integer);
            saw_refusal = true;
        } else {
            try testing.expect(parsed.value.object.get("result") != null); // not cancelled, so answered
            saw_call = true;
        }
    }
    try testing.expect(saw_refusal and saw_call);
}

test "mcp: a request id alone on a notifications/cancelled line (nothing to cancel) is answered exactly once" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const out = try runOnce(gpa, io, &tools, "{\"id\":5,\"method\":\"notifications/cancelled\"}\n");
    defer gpa.free(out);
    try testing.expectEqual(@as(usize, 1), countLines(out));
    try testing.expect(std.mem.find(u8, out, "-32601") != null);
}

/// An allocator that fails exactly one allocation (the `fail_at`-th, from 0) and serves every other,
/// so a test can lose one line's memory and watch the server carry on.
const FailOnce = struct {
    child: Allocator,
    fail_at: usize,
    count: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *FailOnce) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        if (self.count.fetchAdd(1, .monotonic) == self.fail_at) return null;
        return self.child.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ra);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        if (self.count.fetchAdd(1, .monotonic) == self.fail_at) return null;
        return self.child.rawRemap(memory, alignment, new_len, ra);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

test "serve: failing to grow the line buffer costs that line -- answered -32603 id null -- and the next line is still served" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    // Allocation 0 is the first line's buffer growth.
    var once: FailOnce = .{ .child = gpa, .fail_at = 0 };
    var srv = Server(void).init(once.allocator(), io, {}, &tools, "s", "0");
    defer srv.deinit();
    var reader: Io.Reader = .fixed("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n");
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);
    const out = writer.written();
    try testing.expect(std.mem.startsWith(u8, out, oom_response_line ++ "\n"));
    try testing.expect(std.mem.find(u8, out, "\"id\":2,\"result\"") != null);
    try testing.expect(std.mem.find(u8, out, "\"id\":1,") == null);
}

test "serve: losing one allocation anywhere never ends the server, and every line written is valid JSON" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    const input = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n";
    var saw_static_line = false;
    var fail_at: usize = 0;
    while (fail_at < 24) : (fail_at += 1) {
        var once: FailOnce = .{ .child = gpa, .fail_at = fail_at };
        var srv = Server(void).init(once.allocator(), io, {}, &tools, "s", "0");
        defer srv.deinit();
        var reader: Io.Reader = .fixed(input);
        var writer: Io.Writer.Allocating = .init(gpa);
        defer writer.deinit();
        try srv.serve(&reader, &writer.writer);
        var lines = std.mem.tokenizeScalar(u8, writer.written(), '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, oom_response_line)) saw_static_line = true;
            const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
            parsed.deinit();
        }
    }
    try testing.expect(saw_static_line);
}

test "answerCreateFailure: a notification gets nothing even when its params carry an id key; a request, a malformed or a cut-off line gets the static line" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = testTools();
    var srv = Server(void).init(gpa, io, {}, &tools, "s", "0");
    defer srv.deinit();
    const cases = [_]struct { line: []const u8, answered: bool }{
        .{ .line = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"id\":5,\"requestId\":7}}", .answered = false },
        .{ .line = "{\"method\":\"x\",\"params\":[{\"id\":1},{\"a\":{\"id\":2}}]}", .answered = false },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .answered = true },
        .{ .line = "{\"params\":{\"x\":1},\"id\":null,\"method\":\"ping\"}", .answered = true },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"par", .answered = true },
        .{ .line = "", .answered = true },
        .{ .line = "[1,2]", .answered = true },
        .{ .line = "not json", .answered = true },
    };
    for (cases) |c| {
        var writer: Io.Writer.Allocating = .init(gpa);
        defer writer.deinit();
        srv.answerCreateFailure(&writer.writer, c.line);
        if (c.answered) {
            try testing.expectEqualStrings(oom_response_line ++ "\n", writer.written());
        } else {
            try testing.expectEqual(@as(usize, 0), writer.written().len);
        }
    }
}

fn trimSlashKey(arena: Allocator, io: Io, raw_root: []const u8) Allocator.Error![]const u8 {
    _ = io;
    return arena.dupe(u8, std.mem.trimEnd(u8, raw_root, "/"));
}

/// Holds its call open until a second one is inside too (or `args.ms` passes), so whether two calls
/// overlap is decided by the lock alone, never by how long a sleep happens to be.
fn barrierHandler(_: void, _: Allocator, io: Io, _: Allocator, args: WriteArgs, _: *const Cancel) Outcome {
    const n = write_inflight.fetchAdd(1, .monotonic) + 1;
    var peak = write_peak.load(.monotonic);
    while (n > peak) peak = write_peak.cmpxchgWeak(peak, n, .monotonic, .monotonic) orelse n;
    const start = nowTs(io);
    while (write_inflight.load(.monotonic) < 2 and elapsedMs(io, start) < args.ms)
        Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    _ = write_inflight.fetchSub(1, .monotonic);
    return Outcome.ok("done");
}

test "serve: root_key makes two spellings of one root share a lock; without it they get two" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tools = [_]Tool(void){def(void, WriteArgs, "write", "waits for a second call", .{ .cancel = .runs_to_completion, .lock = .root }, barrierHandler)};
    // `ms` is the longest a call waits for the other: only the lock decides whether it comes.
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":70,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/r\",\"ms\":200}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":71,\"method\":\"tools/call\",\"params\":{\"name\":\"write\",\"arguments\":{\"root\":\"/r/\",\"ms\":200}}}\n";
    for ([_]?*const fn (Allocator, Io, []const u8) Allocator.Error![]const u8{ trimSlashKey, null }, [_]u32{ 1, 2 }) |key_fn, want_peak| {
        resetWriteCounters();
        var srv = Server(void).init(gpa, io, {}, &tools, "s", "0");
        defer srv.deinit();
        srv.root_key = key_fn;
        const out = try runChecked(gpa, &srv, req);
        defer gpa.free(out);
        try testing.expectEqual(@as(usize, 2), countLines(out));
        try testing.expectEqual(want_peak, write_peak.load(.monotonic));
    }
}

test "describeValue: a string or number echoed in a refusal is capped, never the whole received value" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = try arena.alloc(u8, 100_000);
    @memset(long, 'x');
    const s = try describeValue(arena, .{ .string = long });
    try testing.expect(s.len < 100);
    try testing.expect(std.mem.endsWith(u8, s, "...\""));
    const n = try describeValue(arena, .{ .number_string = long });
    try testing.expect(n.len < 100);
    // A cut never lands inside a multi-byte character.
    const wide = try arena.alloc(u8, 1000);
    for (0..500) |i| @memcpy(wide[i * 2 ..][0..2], "\u{e9}");
    try testing.expect(std.unicode.utf8ValidateSlice(try describeValue(arena, .{ .string = wide })));
    try testing.expectEqualStrings("\"short\"", try describeValue(arena, .{ .string = "short" }));
}

const BigIntArgs = struct { offset: u64, count: usize = 0, signed: i64 = 0 };

test "parseArgsStrict: a u64 above 2^63-1 (std.json's number_string) parses, and one above 2^64-1 is refused as out of range" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try parseJsonStrict(BigIntArgs, arena, "{\"offset\":9223372036854775808}");
    try testing.expectEqual(@as(u64, 9223372036854775808), ok.ok.offset);
    const top = try parseJsonStrict(BigIntArgs, arena, "{\"offset\":18446744073709551615}");
    try testing.expectEqual(std.math.maxInt(u64), top.ok.offset);
    try expectStrictErr(BigIntArgs, "{\"offset\":18446744073709551616}", "offset: out of range for u64: got 18446744073709551616");
    try expectStrictErr(BigIntArgs, "{\"offset\":1,\"signed\":9223372036854775808}", "signed: out of range for i64: got 9223372036854775808");
    try expectStrictErr(BigIntArgs, "{\"offset\":1e400}", "offset: expected an integer, got 1e400");
}

test "schemaFor/parseArgsStrict agree on the top half of u64: 2^63 is advertised and accepted, 2^64 is neither" {
    try expectAgreement(BigIntArgs, &.{
        \\{"offset":9223372036854775808}
        ,
        \\{"offset":18446744073709551615,"count":9223372036854775808}
    }, &.{
        \\{"offset":18446744073709551616}
        ,
        \\{"offset":-1}
        ,
        \\{"offset":1,"signed":9223372036854775808}
    });
}

// ── PreToolUse hook input parsing and decision output ──────────────────────────────────────────────

test "parseHookInput: a well-formed call with an agent_id parses; tool_input and unknown fields pass through/are ignored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const json =
        \\{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"mcp__workbench__git_push",
        \\ "tool_input":{"root":"/a/b"},"agent_id":"agent-123"}
    ;
    const result = parseHookInput(arena, json);
    switch (result) {
        .ok => |hi| {
            try testing.expectEqualStrings("mcp__workbench__git_push", hi.tool_name);
            try testing.expectEqualStrings("agent-123", hi.agent_id.?);
            try testing.expectEqualStrings("/a/b", hi.tool_input.object.get("root").?.string);
        },
        .refused => return error.TestUnexpectedResult,
    }
}

test "parseHookInput: an absent or null agent_id means orchestrator (null), not a refusal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "{\"tool_name\":\"mcp__workbench__edt_apply\"}",
        "{\"tool_name\":\"mcp__workbench__edt_apply\",\"agent_id\":null}",
    }) |json| {
        switch (parseHookInput(arena, json)) {
            .ok => |hi| try testing.expectEqual(@as(?[]const u8, null), hi.agent_id),
            .refused => return error.TestUnexpectedResult,
        }
    }
}

test "parseHookInput: malformed input fails CLOSED (a Decision.deny), never a crash or a silent allow" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bad_inputs = [_][]const u8{
        "", // empty
        "not json at all", // not JSON
        "[1,2,3]", // a JSON array, not an object
        "{}", // missing tool_name entirely
        "{\"tool_name\":123}", // tool_name wrong type
        "{\"tool_name\":\"x\",\"agent_id\":42}", // agent_id wrong type
        "{ \"tool_name\": ", // truncated/invalid JSON
    };
    for (bad_inputs) |json| {
        switch (parseHookInput(arena, json)) {
            .ok => {
                std.debug.print("expected refusal for: {s}\n", .{json});
                return error.TestUnexpectedResult;
            },
            .refused => |d| switch (d) {
                .deny => |reason| try testing.expect(reason.len > 0),
                .allow => return error.TestUnexpectedResult, // structurally unreachable, asserted anyway
            },
        }
    }
}

test "emitDecision: allow writes nothing and returns 0" {
    const gpa = testing.allocator;
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    const code = try emitDecision(&writer.writer, "workbench", .allow);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqual(@as(usize, 0), writer.written().len);
}

test "emitDecision: deny writes the reason and returns 2 (the hook's block exit code)" {
    const gpa = testing.allocator;
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    const code = try emitDecision(&writer.writer, "workbench", .{ .deny = "subagent may not git_push" });
    try testing.expectEqual(@as(u8, 2), code);
    try testing.expect(std.mem.find(u8, writer.written(), "subagent may not git_push") != null);
}

test "emitDecision: the deny line names the CALLER's server, not a fixed one (01M2JS4FC)" {
    const gpa = testing.allocator;
    // Two consumers render the same deny; each line leads with its own name and never the other's.
    const names = [_][]const u8{ "workbench", "enixdev" };
    for (names, 0..) |name, i| {
        var writer: Io.Writer.Allocating = .init(gpa);
        defer writer.deinit();
        const code = try emitDecision(&writer.writer, name, .{ .deny = "lane_remove is orchestrator-only" });
        try testing.expectEqual(@as(u8, 2), code);
        const want = try gpa.print("{s} scope-check: denied -- lane_remove is orchestrator-only\n", .{name});
        defer gpa.free(want);
        try testing.expectEqualStrings(want, writer.written());
        const other = names[1 - i];
        try testing.expect(std.mem.find(u8, writer.written(), other) == null);
    }
}

test "parseHookInput -> emitDecision: a malformed hook call ends in a deny, exit 2, never allow/exit 0" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();

    const decision = switch (parseHookInput(arena, "{ this is not json")) {
        .ok => Decision.allow, // unreachable for this input; written out so the type-check proves it
        .refused => |d| d,
    };
    const code = try emitDecision(&writer.writer, "workbench", decision);
    try testing.expectEqual(@as(u8, 2), code);
    try testing.expect(writer.written().len > 0);
}

// ── result text (valid UTF-8 everywhere) ─────────────────────────────────────────────────────────

test "utf8Prefix: a cut never splits a UTF-8 character" {
    try testing.expectEqualStrings("a", utf8Prefix("a\xc3\xa9", 2));
    try testing.expectEqualStrings("a\xc3\xa9", utf8Prefix("a\xc3\xa9b", 3));
    try testing.expectEqualStrings("ab", utf8Prefix("ab\xe2\x82\xac", 4));
    try testing.expectEqualStrings("abc", utf8Prefix("abc", 10));
}

test "utf8CutTail/utf8CutHead: drop only the character a limit cut in half" {
    try testing.expectEqualStrings("ab", utf8CutTail("ab\xe2\x82"));
    try testing.expectEqualStrings("ab\xe2\x82\xac", utf8CutTail("ab\xe2\x82\xac"));
    try testing.expectEqualStrings("abc", utf8CutTail("abc"));
    // A Latin-1 byte before the end is not a cut character: it stays, for `utf8Lossy` to flag.
    try testing.expectEqualStrings("caf\xe9x", utf8CutTail("caf\xe9x"));
    try testing.expectEqualStrings("b", utf8CutHead("\x82\xacb"));
    try testing.expectEqualStrings("\xe2\x82\xacb", utf8CutHead("\xe2\x82\xacb"));
}

test "encodeContent: valid UTF-8 is carried as itself; anything else is standard base64 that round-trips" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try encodeContent(arena, "caf\xc3\xa9\n");
    try testing.expectEqual(Encoding.utf8, text.encoding);
    try testing.expectEqualStrings("caf\xc3\xa9\n", text.text);

    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\xff\xfe\xfb";
    const bin = try encodeContent(arena, png);
    try testing.expectEqual(Encoding.base64, bin.encoding);
    try testing.expect(std.mem.findAny(u8, bin.text, "-_") == null); // standard alphabet, not URL-safe
    const back = try arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(bin.text));
    try std.base64.standard.Decoder.decode(back, bin.text);
    try testing.expectEqualSlices(u8, png, back);
}

const SanInner = struct { name: []const u8, lossy: bool = false };
const SanNoFlag = struct { note: []const u8 };
const SanUnion = union(enum) { text: []const u8, inner: SanInner, none };
const SanOuter = struct {
    items: []const SanInner,
    tags: []const []const u8,
    maybe: ?[]const u8,
    choice: SanUnion,
    bare: SanNoFlag,
    lossy: bool = false,
};

test "sanitizeUtf8: every invalid string at any depth is replaced, and each enclosing `lossy` is set" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const items = [_]SanInner{ .{ .name = "ok" }, .{ .name = "caf\xe9" } };
    const tags = [_][]const u8{ "fine", "\xff" };
    var v: SanOuter = .{ .items = &items, .tags = &tags, .maybe = "x\xe9", .choice = .{ .text = "\xc3" }, .bare = .{ .note = "b\xe9" } };
    const r = try sanitizeUtf8(arena, &v);
    try testing.expect(r.replaced);
    try testing.expect(!r.unflagged); // every replacement had `SanOuter.lossy` above it
    try testing.expect(v.lossy);
    try testing.expect(!v.items[0].lossy); // the paired positive: a valid record is not flagged
    try testing.expect(v.items[1].lossy);
    try testing.expectEqualStrings("caf\u{FFFD}", v.items[1].name);
    try testing.expectEqualStrings("\u{FFFD}", v.tags[1]);
    try testing.expectEqualStrings("x\u{FFFD}", v.maybe.?);
    try testing.expectEqualStrings("\u{FFFD}", v.choice.text);
    try testing.expectEqualStrings("b\u{FFFD}", v.bare.note);
    // The original memory is never written through.
    try testing.expectEqualStrings("caf\xe9", items[1].name);
    try testing.expectEqualStrings("\xff", tags[1]);

    // All valid: nothing replaced, nothing flagged.
    var clean: SanOuter = .{ .items = items[0..1], .tags = tags[0..1], .maybe = null, .choice = .none, .bare = .{ .note = "fine" } };
    const rc = try sanitizeUtf8(arena, &clean);
    try testing.expect(!rc.replaced and !clean.lossy);

    // A replacement with no `lossy` anywhere above it is reported as unflagged.
    var bare: SanNoFlag = .{ .note = "\xe9" };
    const rb = try sanitizeUtf8(arena, &bare);
    try testing.expect(rb.replaced and rb.unflagged);
}

test "jsonText: a non-UTF-8 field is a JSON string with U+FFFD, never Stringify's integer array" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try jsonText(arena, SanInner{ .name = "caf\xe9" });
    try testing.expectEqualStrings("{\"name\":\"caf\u{FFFD}\",\"lossy\":true}", text);
    const valid = try jsonText(arena, SanInner{ .name = "caf\xc3\xa9" });
    try testing.expectEqualStrings("{\"name\":\"caf\xc3\xa9\",\"lossy\":false}", valid);
}

/// An error-set payload in every shape the walk has to reach it through: bare, optional, and an
/// element of a slice. `note` is the paired positive -- a string in the SAME record that still gets
/// replaced and still sets `lossy`, so "the errors were left alone" is not "the walk did nothing".
const SanErrors = struct {
    failed: anyerror,
    maybe_failed: ?anyerror,
    all_failed: []const anyerror,
    note: []const u8,
    lossy: bool = false,
};

test "sanitizeUtf8/jsonText: an error value is walked untouched and serialized as its name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const errs = [_]anyerror{ error.AccessDenied, error.FileNotFound };
    var v: SanErrors = .{
        .failed = error.OutOfMemory,
        .maybe_failed = error.BrokenPipe,
        .all_failed = &errs,
        .note = "caf\xe9",
    };
    const r = try sanitizeUtf8(arena, &v);
    // The paired positive: the string beside the errors was replaced and the record says so.
    try testing.expect(r.replaced and !r.unflagged);
    try testing.expect(v.lossy);
    try testing.expectEqualStrings("caf\u{FFFD}", v.note);
    // The errors themselves are untouched -- the walk only had to stop refusing them.
    try testing.expectEqual(@as(anyerror, error.OutOfMemory), v.failed);
    try testing.expectEqual(@as(?anyerror, error.BrokenPipe), v.maybe_failed);
    try testing.expectEqualSlices(anyerror, &errs, v.all_failed);

    const text = try jsonText(arena, SanErrors{
        .failed = error.OutOfMemory,
        .maybe_failed = error.BrokenPipe,
        .all_failed = &errs,
        .note = "caf\xe9",
    });
    try testing.expectEqualStrings(
        "{\"failed\":\"OutOfMemory\",\"maybe_failed\":\"BrokenPipe\"," ++
            "\"all_failed\":[\"AccessDenied\",\"FileNotFound\"],\"note\":\"caf\u{FFFD}\",\"lossy\":true}",
        text,
    );

    // The other half of the pair: the same error fields beside a VALID string leave `lossy` false,
    // so the flag tracks the string and never the errors.
    const clean = try jsonText(arena, SanErrors{
        .failed = error.OutOfMemory,
        .maybe_failed = null,
        .all_failed = &.{},
        .note = "caf\xc3\xa9",
    });
    try testing.expectEqualStrings(
        "{\"failed\":\"OutOfMemory\",\"maybe_failed\":null,\"all_failed\":[]," ++
            "\"note\":\"caf\xc3\xa9\",\"lossy\":false}",
        clean,
    );
}

const SanVector = struct { dims: @Vector(2, i32), note: []const u8, lossy: bool = false };

test "sanitizeUtf8/jsonText: a vector of scalars is walked untouched and serialized as an array" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var v: SanVector = .{ .dims = .{ 3, -4 }, .note = "caf\xe9" };
    const r = try sanitizeUtf8(arena, &v);
    try testing.expect(r.replaced and v.lossy); // the paired positive, again beside the scalar
    try testing.expectEqualStrings("caf\u{FFFD}", v.note);
    try testing.expectEqual(@as(i32, 3), v.dims[0]);
    try testing.expectEqual(@as(i32, -4), v.dims[1]);

    const text = try jsonText(arena, SanVector{ .dims = .{ 3, -4 }, .note = "ok" });
    try testing.expectEqualStrings("{\"dims\":[3,-4],\"note\":\"ok\",\"lossy\":false}", text);
}

fn rawBytesHandler(_: void, _: Allocator, _: Io, _: Allocator, args: EchoArgs, _: *const Cancel) Outcome {
    return if (args.loud) Outcome.err("bad \xe9 bytes") else Outcome.ok("fine");
}

test "tools/call: a plain-text result that is not UTF-8 is written as a valid JSON string" {
    const gpa = testing.allocator;
    const tools = [_]Tool(void){def(void, EchoArgs, "raw", "returns raw bytes", .{ .read_only = true }, rawBytesHandler)};
    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"raw\",\"arguments\":{\"text\":\"x\",\"loud\":true}}}\n";
    const out = try runOnce(gpa, testing.io, &tools, req);
    defer gpa.free(out);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    const line = std.mem.trim(u8, out, "\n");
    const parsed = try std.json.parseFromSlice(Value, gpa, line, .{});
    defer parsed.deinit();
    const text = parsed.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
    try testing.expectEqualStrings("bad \u{FFFD} bytes", text);
}
