//! A deliberately SMALL regex matcher for edt's `regex` op.
//!
//! WHY A SUBSET AND NOT A REAL ENGINE (measured 2026-08-26 over 14,446 real Bash calls): of 104
//! regex-using edits in the corpus -- 67 `sed -i` plus 37 python `re.sub` bodies -- only **5** use a
//! capture group and only **2** use a backreference. 66 of the 67 sed calls use nothing beyond
//! `. * + ?`, and 16 use a character class. So groups buy ~5% of the need and cost the majority of an
//! engine's complexity, its worst failure modes, and its whole class of catastrophic-backtracking
//! surprises. They are left out on evidence, not on taste.
//!
//! WHAT IS SUPPORTED: literals, `.`, `[...]` classes (ranges, `^` negation), the quantifiers `*`,
//! `+`, `?` (greedy), the anchors `^` and `$`, and the escapes `\d \D \w \W \s \S \n \t` (inside a
//! class too) plus `\<punctuation>` for a literal metacharacter. Any other alphanumeric escape
//! (`\b`, `\1`, `\x`...) is refused, never read as the bare letter.
//!
//! ANCHORS ARE PER LINE, like sed's: `^` matches at offset 0 or right after a `\n` that is followed by a line (not at the end of a
//! file that ends in a newline, which has no further line), `$` at the end of
//! the input or right before a `\n` -- also before a `\r\n`, so a CRLF file behaves like an LF one and
//! the `\r` is not consumed by the anchor. `.` never matches a `\n`, nor the `\r` of a `\r\n` line end
//! (a lone `\r` is an ordinary byte), so `^.*$` is one line on either kind of file; a class such as
//! `[^\n]` still matches `\r`. Each of `^`/`$` is allowed only at the pattern's start/end.
//!
//! MATCHES do not overlap, and an empty match starting where the previous non-empty one ended is
//! skipped (sed's rule), so `[ \t]*$` is one match per line; see `Walker`.
//!
//! A search is bounded by a step budget (`Budget`): a pattern that would run away on a large input
//! fails with `TooComplex` instead of hanging the caller.
//!
//! WHAT IS REFUSED, LOUDLY: `(`, `)`, `|`, `{`, and backreferences. A pattern using them is an ERROR,
//! never a silent mis-parse -- if the engine quietly treated `(ab)+` as a literal paren the caller
//! would get a confidently wrong edit, which is precisely the failure edt exists to prevent.
//! Refusing is also what keeps the subset honest: nobody can believe they have more engine than
//! they do.

const std = @import("std");

pub const Error = error{
    UnsupportedPattern, // groups / alternation / {m,n} -- refused, never guessed at
    BadPattern, // malformed class, reversed range, dangling escape, quantifier with nothing to repeat
    TooComplex, // the step budget ran out: the pattern is pathological for this input
};

/// How many matcher steps one search may take before it is refused.
pub const default_budget: usize = 1 << 28;

/// A countdown of matcher steps, shared by every `find` of one logical operation (a `count`, an edit's
/// rewrite loop) so the bound holds for the whole operation, not per call.
pub const Budget = struct {
    left: usize = default_budget,

    fn spend(b: *Budget, n: usize) Error!void {
        if (n > b.left) {
            b.left = 0;
            return Error.TooComplex;
        }
        b.left -= n;
    }
};

const Piece = struct {
    /// What one position matches.
    kind: enum { literal, any, class },
    ch: u8 = 0,
    /// Class membership, indexed by byte. Only meaningful for .class.
    set: [256]bool = @splat(false),
    /// Greedy quantifier applied to this piece.
    quant: enum { one, star, plus, question } = .one,
};

pub const Regex = struct {
    pieces: []Piece,
    anchored_start: bool,
    anchored_end: bool,

    pub fn deinit(self: *Regex, gpa: std.mem.Allocator) void {
        gpa.free(self.pieces);
    }
};

fn classEscape(c: u8, set: *[256]bool, negate: bool) void {
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        const b: u8 = @intCast(i);
        const in = switch (c) {
            'd' => b >= '0' and b <= '9',
            'w' => (b >= '0' and b <= '9') or (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_',
            's' => b == ' ' or b == '\t' or b == '\n' or b == '\r',
            else => false,
        };
        if (in != negate) set[i] = true;
    }
}

pub fn compile(gpa: std.mem.Allocator, pat: []const u8) (Error || error{OutOfMemory})!Regex {
    var pieces: std.ArrayList(Piece) = .empty;
    errdefer pieces.deinit(gpa);
    var i: usize = 0;
    var astart = false;
    var aend = false;
    if (pat.len > 0 and pat[0] == '^') {
        astart = true;
        i = 1;
    }
    var end = pat.len;
    if (end > i and pat[end - 1] == '$') {
        // A trailing `$` is an anchor unless an ODD run of backslashes precedes it (`\$` is a literal
        // dollar, `\\$` is a literal backslash then the anchor).
        var bs: usize = 0;
        while (end - 1 - bs > i and pat[end - 2 - bs] == '\\') bs += 1;
        if (bs % 2 == 0) {
            aend = true;
            end -= 1;
        }
    }
    while (i < end) {
        var p: Piece = .{ .kind = .literal };
        const c = pat[i];
        switch (c) {
            '(', ')', '|', '{', '}' => return Error.UnsupportedPattern,
            '.' => {
                p.kind = .any;
                i += 1;
            },
            '[' => {
                p.kind = .class;
                i += 1;
                if (i >= end) return Error.BadPattern;
                var neg = false;
                if (pat[i] == '^') {
                    neg = true;
                    i += 1;
                }
                var any_member = false;
                while (i < end and pat[i] != ']') {
                    if (pat[i] == '\\' and i + 1 < end) {
                        const e = pat[i + 1];
                        switch (e) {
                            'd', 'w', 's' => classEscape(e, &p.set, false),
                            'D', 'W', 'S' => classEscape(e + 32, &p.set, true),
                            'n' => p.set['\n'] = true,
                            't' => p.set['\t'] = true,
                            else => {
                                // Only punctuation escapes as itself (\., \-, \]); \b, \1 ... are refused.
                                if (std.ascii.isAlphanumeric(e)) return Error.UnsupportedPattern;
                                p.set[e] = true;
                            },
                        }
                        i += 2;
                        any_member = true;
                        continue;
                    }
                    if (i + 2 < end and pat[i + 1] == '-' and pat[i + 2] != ']') {
                        if (pat[i] > pat[i + 2]) return Error.BadPattern;
                        var b: usize = pat[i];
                        while (b <= pat[i + 2]) : (b += 1) p.set[b] = true;
                        i += 3;
                        any_member = true;
                        continue;
                    }
                    p.set[pat[i]] = true;
                    i += 1;
                    any_member = true;
                }
                if (i >= end or pat[i] != ']' or !any_member) return Error.BadPattern;
                i += 1;
                if (neg) {
                    var k: usize = 0;
                    while (k < 256) : (k += 1) p.set[k] = !p.set[k];
                }
            },
            '\\' => {
                i += 1;
                if (i >= end) return Error.BadPattern;
                const e = pat[i];
                switch (e) {
                    'd', 'w', 's' => {
                        p.kind = .class;
                        classEscape(e, &p.set, false);
                    },
                    'D', 'W', 'S' => {
                        p.kind = .class;
                        classEscape(e + 32, &p.set, true);
                    },
                    'n' => {
                        p.ch = '\n';
                    },
                    't' => {
                        p.ch = '\t';
                    },
                    else => {
                        if (std.ascii.isAlphanumeric(e)) return Error.UnsupportedPattern;
                        p.ch = e;
                    },
                }
                i += 1;
            },
            '*', '+', '?' => return Error.BadPattern, // quantifier with nothing to repeat
            else => {
                p.ch = c;
                i += 1;
            },
        }
        if (i < end) {
            switch (pat[i]) {
                '*' => {
                    p.quant = .star;
                    i += 1;
                },
                '+' => {
                    p.quant = .plus;
                    i += 1;
                },
                '?' => {
                    p.quant = .question;
                    i += 1;
                },
                else => {},
            }
        }
        try pieces.append(gpa, p);
    }
    return .{ .pieces = try pieces.toOwnedSlice(gpa), .anchored_start = astart, .anchored_end = aend };
}

/// Does `p` match `hay[i]`? `.` stops at a line end: a `\n`, and the `\r` of a `\r\n`.
fn pieceMatches(p: Piece, hay: []const u8, i: usize) bool {
    const b = hay[i];
    return switch (p.kind) {
        .literal => p.ch == b,
        .any => b != '\n' and !(b == '\r' and i + 1 < hay.len and hay[i + 1] == '\n'),
        .class => p.set[b],
    };
}

/// `^`: offset 0, or right after a `\n` that has a line after it. The end of a file that ends in a
/// newline is not the start of a line (as in sed), so `^$` counts the empty lines, not a phantom one.
fn atLineStart(hay: []const u8, i: usize) bool {
    return i == 0 or (hay[i - 1] == '\n' and i < hay.len);
}

/// `$`: the end of the input (unless it ends in a newline: that is not a line, as for `^`), or right
/// before a `\n` that is not the second half of a `\r\n`, or before the `\r` of a `\r\n`. So a CRLF
/// line has exactly one `$`, before its `\r`, which is not consumed.
fn atLineEnd(hay: []const u8, i: usize) bool {
    if (i == hay.len) return hay.len == 0 or hay[hay.len - 1] != '\n';
    if (hay[i] == '\n') return !(i > 0 and hay[i - 1] == '\r');
    return hay[i] == '\r' and i + 1 < hay.len and hay[i + 1] == '\n';
}

/// Backtracking match of `pieces[pi..]` against `hay[hi..]`. Returns the END offset of the match, or
/// null. Greedy quantifiers try the longest run first and give back one at a time. Every call and
/// every byte a quantifier scans is charged to `budget`.
fn matchHere(re: Regex, pieces: []const Piece, pi: usize, hay: []const u8, hi: usize, budget: *Budget) Error!?usize {
    try budget.spend(1);
    if (pi == pieces.len) {
        if (re.anchored_end and !atLineEnd(hay, hi)) return null;
        return hi;
    }
    const p = pieces[pi];
    switch (p.quant) {
        .one => {
            if (hi < hay.len and pieceMatches(p, hay, hi)) return matchHere(re, pieces, pi + 1, hay, hi + 1, budget);
            return null;
        },
        .question => {
            if (hi < hay.len and pieceMatches(p, hay, hi)) {
                if (try matchHere(re, pieces, pi + 1, hay, hi + 1, budget)) |e| return e;
            }
            return matchHere(re, pieces, pi + 1, hay, hi, budget);
        },
        .star, .plus => {
            var n: usize = 0;
            while (hi + n < hay.len and pieceMatches(p, hay, hi + n)) n += 1;
            try budget.spend(n);
            const min: usize = if (p.quant == .plus) 1 else 0;
            while (n + 1 > min) : (n -= 1) {
                if (try matchHere(re, pieces, pi + 1, hay, hi + n, budget)) |e| return e;
                if (n == 0) break;
            }
            if (min == 0) return matchHere(re, pieces, pi + 1, hay, hi, budget);
            return null;
        },
    }
}

pub const Match = struct { start: usize, end: usize };

/// First match at or after `from`, charging `budget`. A `^` pattern is tried only at line starts
/// (offset 0, or right after a `\n`); each tried offset is charged, skipped ones are not worth a step.
pub fn findWithin(re: Regex, hay: []const u8, from: usize, budget: *Budget) Error!?Match {
    var s = from;
    while (s <= hay.len) {
        if (re.anchored_start and !atLineStart(hay, s)) {
            // Jump to the next line start (just past the next `\n`).
            const nl = std.mem.findScalarPos(u8, hay, s, '\n') orelse return null;
            s = nl + 1;
            continue;
        }
        if (try matchHere(re, re.pieces, 0, hay, s, budget)) |e| return .{ .start = s, .end = e };
        s += 1;
    }
    return null;
}

/// `findWithin` with a fresh default budget.
pub fn find(re: Regex, hay: []const u8, from: usize) Error!?Match {
    var b: Budget = .{};
    return findWithin(re, hay, from, &b);
}

/// The ONE walk over a text's matches, shared by `count`, edt's rewrite and its site list so their
/// counts and positions can never differ. Matches are non-overlapping, left to right, and an EMPTY
/// match starting exactly where the previous non-empty match ended is skipped (sed/awk semantics): so
/// `[ \t]*$` is one match per line, not a match plus an empty one. Any other empty match counts, and
/// after one the walk advances a byte, so it always terminates (`a*` on `b` would otherwise spin).
pub const Walker = struct {
    re: Regex,
    hay: []const u8,
    budget: *Budget,
    pos: usize = 0,
    /// End of the last non-empty match, or null.
    last_end: ?usize = null,

    pub fn next(w: *Walker) Error!?Match {
        while (w.pos <= w.hay.len) {
            const m = (try findWithin(w.re, w.hay, w.pos, w.budget)) orelse {
                w.pos = w.hay.len + 1;
                return null;
            };
            if (m.end == m.start) {
                w.pos = m.start + 1;
                if (w.last_end) |le| if (le == m.start) continue;
                return m;
            }
            w.pos = m.end;
            w.last_end = m.end;
            return m;
        }
        return null;
    }
};

/// Count matches along `Walker`'s rules. The whole count shares one budget.
pub fn count(re: Regex, hay: []const u8) Error!usize {
    var b: Budget = .{};
    var w: Walker = .{ .re = re, .hay = hay, .budget = &b };
    var n: usize = 0;
    while (try w.next()) |_| n += 1;
    return n;
}

const testing = std.testing;

test "compile REFUSES groups and alternation rather than mis-parsing them" {
    const gpa = testing.allocator;
    // The load-bearing refusal: silently treating `(` as a literal would hand back a confidently
    // wrong edit, which is the whole failure class edt exists to prevent.
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "(ab)+"));
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "a|b"));
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "a{2,3}"));
}

test "compile rejects malformed patterns" {
    const gpa = testing.allocator;
    try testing.expectError(Error.BadPattern, compile(gpa, "[abc"));
    try testing.expectError(Error.BadPattern, compile(gpa, "*abc"));
    try testing.expectError(Error.BadPattern, compile(gpa, "abc\\"));
}

test "literals, dot, quantifiers, classes, anchors" {
    const gpa = testing.allocator;
    {
        var re = try compile(gpa, "a+b");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), try count(re, "aab xx ab"));
        try testing.expect((try find(re, "zzz", 0)) == null);
    }
    {
        var re = try compile(gpa, "f.o");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), try count(re, "foo fxo"));
    }
    {
        var re = try compile(gpa, "[0-9]+");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), try count(re, "ab12cd345"));
    }
    {
        var re = try compile(gpa, "[^0-9]+");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), try count(re, "ab12cd"));
    }
    {
        var re = try compile(gpa, "^ok");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), try count(re, "ok yes"));
        try testing.expectEqual(@as(usize, 0), try count(re, "no ok"));
    }
    {
        var re = try compile(gpa, "end$");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), try count(re, "the end"));
        try testing.expectEqual(@as(usize, 0), try count(re, "end of it"));
    }
    {
        var re = try compile(gpa, "a\\d\\w");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), try count(re, "xx a1z yy"));
    }
}

fn countOf(pat: []const u8, hay: []const u8) !usize {
    var re = try compile(testing.allocator, pat);
    defer re.deinit(testing.allocator);
    return count(re, hay);
}

test "^ anchors at every line start: line 1, a middle line, the last line without a trailing newline" {
    try testing.expectEqual(@as(usize, 3), try countOf("^x", "x1\nx2\nx3"));
    try testing.expectEqual(@as(usize, 2), try countOf("^x", "x1\nyx\nx3\n"));
    try testing.expectEqual(@as(usize, 0), try countOf("^x", "ax\nbx"));
    var re = try compile(testing.allocator, "^x");
    defer re.deinit(testing.allocator);
    const m = (try find(re, "ax\nx", 0)).?;
    try testing.expectEqual(@as(usize, 3), m.start);
}

test "$ anchors before \\n, before \\r\\n (not consuming the \\r) and at EOF" {
    try testing.expectEqual(@as(usize, 3), try countOf("x$", "x\nx\nx"));
    // One `$` per line: none between a CR and its LF, none after a file's trailing newline.
    try testing.expectEqual(@as(usize, 1), try countOf("$", "ab\r\n"));
    try testing.expectEqual(@as(usize, 2), try countOf("$", "a\nb\n"));
    try testing.expectEqual(@as(usize, 1), try countOf("$", ""));
    try testing.expectEqual(@as(usize, 2), try countOf("x$", "x\r\nx\r\ny"));
    try testing.expectEqual(@as(usize, 0), try countOf("x$", "xy\nxz"));
    var re = try compile(testing.allocator, "x$");
    defer re.deinit(testing.allocator);
    const m = (try find(re, "ax\r\nb", 0)).?;
    try testing.expectEqual(@as(usize, 1), m.start);
    try testing.expectEqual(@as(usize, 2), m.end); // the \r is not part of the match
    // A lone \r (no \n after it) is not a line end.
    try testing.expectEqual(@as(usize, 0), try countOf("x$", "x\ry"));
}

test "^$ matches each empty line, and ^.*$ is one line on LF and CRLF alike" {
    try testing.expectEqual(@as(usize, 2), try countOf("^$", "a\n\nb\n\n"));
    try testing.expectEqual(@as(usize, 1), try countOf("^$", ""));
    // The end of a file ending in a newline is not a line: no phantom empty match there.
    try testing.expectEqual(@as(usize, 1), try countOf("^", "a\n"));
    try testing.expectEqual(@as(usize, 3), try countOf("^.*$", "a\nbb\nccc"));
    var re = try compile(testing.allocator, "^.*$");
    defer re.deinit(testing.allocator);
    const m = (try find(re, "ab\r\ncd", 0)).?;
    try testing.expectEqual(@as(usize, 2), m.end);
    try testing.expectEqual(@as(usize, 3), try countOf("^.*$", "a\r\nb\r\nc"));
}

test "an empty match right after a non-empty one is skipped, so line-end patterns match once per line" {
    // LF and CRLF alike: one match per line for the common trailing-blank idioms.
    for ([_][]const u8{ "[ \\t]*$", "[^\\n]*$", "\\s*$" }) |pat| {
        try testing.expectEqual(@as(usize, 2), try countOf(pat, "a  \nb \n"));
        try testing.expectEqual(@as(usize, 2), try countOf(pat, "a  \r\nb \r\n"));
    }
    try testing.expectEqual(@as(usize, 2), try countOf("[^\\n]*$", "ab\r\ncd\r\n"));
    // Not anchored: `x*` on `axb` is the empty match before a, `x`, and the empty one at the end
    // (the empty match right after `x`, before b, is skipped) -- sed's `s/x*/-/g` gives `-a-b-`.
    try testing.expectEqual(@as(usize, 3), try countOf("x*", "axb"));
    try testing.expectEqual(@as(usize, 4), try countOf("x*", "bbb"));
}

test "count terminates on a zero-width-capable pattern" {
    const gpa = testing.allocator;
    var re = try compile(gpa, "a*");
    defer re.deinit(gpa);
    // Without the zero-width advance this loops forever; the assertion is really "this returns".
    try testing.expect((try count(re, "bbb")) > 0);
}

test "[^\\n] inside a class is newline, so it stops at a line end" {
    const gpa = testing.allocator;
    var re = try compile(gpa, "[^\\n]+");
    defer re.deinit(gpa);
    const m = (try find(re, "abc\ndef", 0)).?;
    try testing.expectEqual(@as(usize, 3), m.end);
    try testing.expectEqual(@as(usize, 2), try count(re, "abc\ndef"));
    // The old reading was "anything but the letter n".
    try testing.expectEqual(@as(usize, 1), try count(re, "nnn"));
}

test "[\\s] equals \\s, [\\D] and [\\W] are the negated classes, [\\t] is a tab" {
    const gpa = testing.allocator;
    var a = try compile(gpa, "[\\s]");
    defer a.deinit(gpa);
    var b = try compile(gpa, "\\s");
    defer b.deinit(gpa);
    try testing.expect(std.mem.eql(bool, &a.pieces[0].set, &b.pieces[0].set));
    var d = try compile(gpa, "[\\D]+");
    defer d.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), try count(d, "ab1cd"));
    var w = try compile(gpa, "[\\W]");
    defer w.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), try count(w, "a b"));
    var t = try compile(gpa, "[\\t]");
    defer t.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), try count(t, "ttt"));
    try testing.expectEqual(@as(usize, 1), try count(t, "a\tb"));
    var lit = try compile(gpa, "[\\]\\-]+");
    defer lit.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), try count(lit, "x]-]y"));
}

test "alphanumeric escapes other than d w s D W S n t are refused, in and out of a class" {
    const gpa = testing.allocator;
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "(\\1)"));
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "a\\1"));
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "\\bfoo"));
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "[\\b]"));
    try testing.expectError(Error.UnsupportedPattern, compile(gpa, "[\\1]"));
    var dot = try compile(gpa, "a\\.b");
    defer dot.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), try count(dot, "a.b axb"));
}

test "a trailing `$` is an anchor after an even run of backslashes, a literal after an odd run" {
    const gpa = testing.allocator;
    var anchored = try compile(gpa, "a\\\\$");
    defer anchored.deinit(gpa);
    try testing.expect(anchored.anchored_end);
    try testing.expectEqual(@as(usize, 1), try count(anchored, "xa\\"));
    try testing.expectEqual(@as(usize, 0), try count(anchored, "xa\\ "));
    var lit = try compile(gpa, "a\\$");
    defer lit.deinit(gpa);
    try testing.expect(!lit.anchored_end);
    try testing.expectEqual(@as(usize, 1), try count(lit, "a$ b"));
    var lit3 = try compile(gpa, "a\\\\\\$");
    defer lit3.deinit(gpa);
    try testing.expect(!lit3.anchored_end);
}

test "a reversed class range is a BadPattern" {
    try testing.expectError(Error.BadPattern, compile(testing.allocator, "[z-a]"));
    var ok = try compile(testing.allocator, "[a-z]");
    ok.deinit(testing.allocator);
}

test "a pathological pattern on a large input is refused within the budget" {
    const gpa = testing.allocator;
    const hay = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(hay);
    @memset(hay, 'a');
    var re = try compile(gpa, "[^;]*NOPE");
    defer re.deinit(gpa);
    try testing.expectError(Error.TooComplex, count(re, hay));
    try testing.expectError(Error.TooComplex, find(re, hay, 0));
    // An ordinary search of the same input is unaffected.
    var ok = try compile(gpa, "a+");
    defer ok.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), try count(ok, hay));
}
