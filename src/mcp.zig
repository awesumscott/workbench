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
//! required, `?T`/a defaulted field is optional -- so a tool's accepted shape and its advertised
//! schema cannot drift apart. A call parses its `arguments` object into that struct with
//! `ignore_unknown_fields = false` (std.json's own default): an unknown field is refused, never
//! silently dropped.
//!
//! Deliberately NOT built here (docs/server.md assigns these to `mcp` too, but they are workbench's
//! own server policy, not a primitive a second server composes, and are out of scope for the Enix
//! dependency this package exists for -- Enix tracker 01M2HJBXC): the PreToolUse hook's input parsing
//! and fail-closed scope decision, and any notion of a "scope class" beyond the plain
//! `Annotations` a tool declares for its own `tools/list` entry.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Newest first; the first is what a client that names nothing recognized gets back.
pub const protocol_versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };

pub const Annotations = struct {
    read_only: bool = false,
    destructive: bool = false,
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
        call: *const fn (ctx: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: Value, out: *std.ArrayList(u8)) Allocator.Error!bool,
    };
}

/// Builds one `Tool(Ctx)` from a typed handler. `Args` must be a plain struct (nesting allowed);
/// supported field types are `bool`, any integer, `[]const u8`, an enum (rendered as a JSON string
/// enum), an optional of any supported type, a slice of any supported type, or another such struct.
/// Anything else is a compile error naming the offending type, since a schema this module cannot
/// express for a type it also cannot parse would silently disagree with itself.
pub fn def(
    comptime Ctx: type,
    comptime Args: type,
    name: []const u8,
    description: []const u8,
    annotations: Annotations,
    comptime handler: fn (ctx: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: Args) Outcome,
) Tool(Ctx) {
    const Wrap = struct {
        fn call(ctx: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: Value, out: *std.ArrayList(u8)) Allocator.Error!bool {
            const parsed = std.json.parseFromValue(Args, arena, args, .{}) catch |e| {
                try out.print(gpa, "invalid arguments: {s}", .{@errorName(e)});
                return true;
            };
            const outcome = handler(ctx, gpa, io, arena, parsed.value);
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

/// The JSON Schema `def` derives for `Args`. Exported so a caller can assert its own schema
/// expectations directly, or build a tool table entry by hand for a shape `def` cannot express.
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
        .int => "{\"type\":\"integer\"}",
        .float => "{\"type\":\"number\"}",
        .optional => |o| typeSchema(o.child),
        .@"enum" => |e| blk: {
            var s: []const u8 = "{\"type\":\"string\",\"enum\":[";
            inline for (e.fields, 0..) |f, i| {
                if (i != 0) s = s ++ ",";
                s = s ++ "\"" ++ escapeJson(f.name) ++ "\"";
            }
            break :blk s ++ "]}";
        },
        .pointer => |p| blk: {
            if (p.size == .slice and p.child == u8) break :blk "{\"type\":\"string\"}";
            if (p.size == .slice) break :blk "{\"type\":\"array\",\"items\":" ++ typeSchema(p.child) ++ "}";
            @compileError("mcp.schemaFor: unsupported pointer type " ++ @typeName(T));
        },
        .@"struct" => objectSchema(T),
        else => @compileError("mcp.schemaFor: unsupported argument type " ++ @typeName(T)),
    };
}

fn objectSchema(comptime T: type) []const u8 {
    const info = @typeInfo(T).@"struct";
    var props: []const u8 = "";
    var required: []const u8 = "";
    var first_req = true;
    inline for (info.fields, 0..) |f, i| {
        if (i != 0) props = props ++ ",";
        props = props ++ "\"" ++ escapeJson(f.name) ++ "\":" ++ typeSchema(f.type);
        const is_optional = @typeInfo(f.type) == .optional;
        if (f.default_value_ptr == null and !is_optional) {
            if (!first_req) required = required ++ ",";
            first_req = false;
            required = required ++ "\"" ++ escapeJson(f.name) ++ "\"";
        }
    }
    return "{\"type\":\"object\",\"properties\":{" ++ props ++ "},\"required\":[" ++ required ++ "],\"additionalProperties\":false}";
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

        pub fn init(gpa: Allocator, io: Io, ctx: Ctx, tools: []const Tool(Ctx), server_name: []const u8, server_version: []const u8) Self {
            return .{ .gpa = gpa, .io = io, .ctx = ctx, .tools = tools, .server_name = server_name, .server_version = server_version };
        }

        const DispatchTask = struct {
            server: *Self,
            msg: []const u8,

            fn run(task: *DispatchTask, out: *Io.Writer) void {
                const self = task.server;
                // Defers run LIFO: destroy(task) is declared first so it runs LAST, after
                // free(task.msg) has read `task.msg` -- reversed, that free would read a
                // just-destroyed `task` (measured: a segfault on every dispatched call).
                defer self.gpa.destroy(task);
                defer self.gpa.free(task.msg);

                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();

                var resp: std.ArrayList(u8) = .empty;
                defer resp.deinit(self.gpa);

                self.handleOne(arena, task.msg, &resp) catch return; // OOM: drop rather than crash the loop
                if (resp.items.len == 0) return; // a notification: never answered

                self.write_lock.lockUncancelable(self.io);
                defer self.write_lock.unlock(self.io);
                out.writeAll(resp.items) catch return;
                out.writeAll("\n") catch return;
                out.flush() catch return;
            }
        };

        /// Reads newline-delimited JSON-RPC messages from `in` until end of input, dispatching each
        /// as its own concurrent task and answering it on `out` (guarded by the writer lock). Blocks
        /// until every dispatched task has finished before returning, so nothing outlives the call.
        pub fn serve(self: *Self, in: *Io.Reader, out: *Io.Writer) !void {
            var line: Io.Writer.Allocating = .init(self.gpa);
            defer line.deinit();
            while (true) {
                line.clearRetainingCapacity();
                _ = try in.streamDelimiterEnding(&line.writer, '\n');
                const at_eof = in.bufferedLen() == 0;
                if (!at_eof) in.toss(1); // the delimiter
                const msg = std.mem.trim(u8, line.written(), " \t\r");
                if (msg.len != 0) {
                    const task = try self.gpa.create(DispatchTask);
                    task.* = .{ .server = self, .msg = try self.gpa.dupe(u8, msg) };
                    self.group.concurrent(self.io, DispatchTask.run, .{ task, out }) catch {
                        // Concurrency unavailable (resource exhaustion, or a single-threaded Io):
                        // answer inline rather than drop the request.
                        task.run(out);
                    };
                }
                if (at_eof) {
                    // `streamDelimiterEnding` leaves the buffer empty only at end of stream;
                    // confirm there is truly nothing more coming.
                    _ = in.peekByte() catch break;
                }
            }
            self.group.await(self.io) catch {};
        }

        /// Answers one JSON-RPC message into `resp` (left empty for a notification). Never returns
        /// an error except `OutOfMemory`; every other failure is encoded as a JSON-RPC error or an
        /// `isError` tool result.
        fn handleOne(self: *Self, arena: Allocator, msg: []const u8, resp: *std.ArrayList(u8)) Allocator.Error!void {
            const parsed = std.json.parseFromSliceLeaky(Value, arena, msg, .{}) catch
                return self.rpcError(arena, resp, null, -32700, "Parse error");
            const obj = switch (parsed) {
                .object => |o| o,
                else => return self.rpcError(arena, resp, null, -32600, "Invalid Request: expected one JSON object"),
            };
            const id = obj.get("id");
            const method = switch (obj.get("method") orelse Value.null) {
                .string => |s| s,
                else => {
                    if (id == null) return; // malformed notification: never answered
                    return self.rpcError(arena, resp, id, -32600, "Invalid Request: no method");
                },
            };
            const req_id = id orelse return; // a notification (no "id"): never answered

            const params: ?std.json.ObjectMap = if (obj.get("params")) |p| switch (p) {
                .object => |o| o,
                else => null,
            } else null;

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
                const p = params orelse return self.rpcError(arena, resp, req_id, -32602, "tools/call needs params");
                const name = switch (p.get("name") orelse Value.null) {
                    .string => |s| s,
                    else => return self.rpcError(arena, resp, req_id, -32602, "tools/call needs a string name"),
                };
                const found = self.findTool(name) orelse {
                    const m = try std.fmt.allocPrint(arena, "Unknown tool: {s}", .{name});
                    return self.rpcError(arena, resp, req_id, -32602, m);
                };
                const args: Value = switch (p.get("arguments") orelse Value.null) {
                    .object => |o| .{ .object = o },
                    .null => .{ .object = std.json.ObjectMap{} },
                    else => return self.rpcError(arena, resp, req_id, -32602, "tools/call arguments must be an object"),
                };
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.gpa);
                const is_error = try found.call(self.ctx, self.gpa, self.io, arena, args, &out);
                try self.resultOpen(resp, req_id);
                try self.toolResultBody(resp, out.items, is_error);
                try resp.append(self.gpa, '}');
            } else {
                const m = try std.fmt.allocPrint(arena, "Method not found: {s}", .{method});
                return self.rpcError(arena, resp, req_id, -32601, m);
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

        fn rpcError(self: *Self, arena: Allocator, resp: *std.ArrayList(u8), id: ?Value, code: i32, message: []const u8) Allocator.Error!void {
            _ = arena;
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

fn writeId(resp: *std.ArrayList(u8), gpa: Allocator, id: Value) Allocator.Error!void {
    switch (id) {
        .integer => |n| try resp.print(gpa, "{d}", .{n}),
        .string => |s| try writeJsonString(resp, gpa, s),
        .number_string => |s| try resp.appendSlice(gpa, s),
        else => try resp.appendSlice(gpa, "null"),
    }
}

fn writeJsonString(resp: *std.ArrayList(u8), gpa: Allocator, s: []const u8) Allocator.Error!void {
    try resp.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try resp.appendSlice(gpa, "\\\""),
            '\\' => try resp.appendSlice(gpa, "\\\\"),
            '\n' => try resp.appendSlice(gpa, "\\n"),
            '\r' => try resp.appendSlice(gpa, "\\r"),
            '\t' => try resp.appendSlice(gpa, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try resp.print(gpa, "\\u{x:0>4}", .{c}),
            else => try resp.append(gpa, c),
        }
    }
    try resp.append(gpa, '"');
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

const EchoArgs = struct {
    text: []const u8,
    loud: bool = false,
    count: ?i64 = null,
};

fn echoHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: EchoArgs) Outcome {
    _ = ctx;
    _ = io;
    if (std.mem.eql(u8, args.text, "explode")) return Outcome.err("refused: text was 'explode'");
    const out = std.fmt.allocPrint(arena, "{s}{s}", .{ args.text, if (args.loud) "!" else "" }) catch return Outcome.err("oom");
    _ = gpa;
    return Outcome.ok(out);
}

fn testTools() [1]Tool(void) {
    return .{def(void, EchoArgs, "echo", "echoes text back", .{ .read_only = true }, echoHandler)};
}

fn runOnce(gpa: Allocator, io: Io, tools: []const Tool(void), input: []const u8) ![]u8 {
    var srv = Server(void).init(gpa, io, {}, tools, "test-server", "0");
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
    try testing.expectEqualStrings("integer", props.get("count").?.object.get("type").?.string);
    const required = schema.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 1), required.len);
    try testing.expectEqualStrings("text", required[0].string);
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
        try testing.expect(std.mem.indexOf(u8, line, "\"error\"") == null); // never a protocol error
    }
    // An unknown tool is a JSON-RPC error (-32602), not a silent no-op.
    {
        const req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\",\"arguments\":{}}}\n";
        const out = try runOnce(gpa, io, &tools, req);
        defer gpa.free(out);
        const line = std.mem.trim(u8, out, "\n");
        try testing.expect(std.mem.indexOf(u8, line, "\"error\"") != null);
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
    try testing.expect(std.mem.indexOf(u8, only, "\"id\":7") != null);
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

const SlowArgs = struct { marker: u8, ms: i64 };

var concurrency_inflight: std.atomic.Value(u32) = .init(0);
var concurrency_peak: std.atomic.Value(u32) = .init(0);

fn slowHandler(ctx: void, gpa: Allocator, io: Io, arena: Allocator, args: SlowArgs) Outcome {
    _ = ctx;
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
