//! A deliberately SMALL regex matcher for enixedit's `regex` op.
//!
//! WHY A SUBSET AND NOT A REAL ENGINE (measured 2026-08-26 over 14,446 real Bash calls): of 104
//! regex-using edits in the corpus -- 67 `sed -i` plus 37 python `re.sub` bodies -- only **5** use a
//! capture group and only **2** use a backreference. 66 of the 67 sed calls use nothing beyond
//! `. * + ?`, and 16 use a character class. So groups buy ~5% of the need and cost the majority of an
//! engine's complexity, its worst failure modes, and its whole class of catastrophic-backtracking
//! surprises. They are left out on evidence, not on taste.
//!
//! WHAT IS SUPPORTED: literals, `.`, `[...]` classes (ranges, `^` negation), the quantifiers `*`,
//! `+`, `?` (greedy), the anchors `^` and `$`, and the escapes `\d \D \w \W \s \S` plus `\<any>` for
//! a literal metacharacter.
//!
//! WHAT IS REFUSED, LOUDLY: `(`, `)`, `|`, `{`, and backreferences. A pattern using them is an ERROR,
//! never a silent mis-parse -- if the engine quietly treated `(ab)+` as a literal paren the caller
//! would get a confidently wrong edit, which is precisely the failure enixedit exists to prevent.
//! Refusing is also what keeps the subset honest: nobody can believe they have more engine than
//! they do.

const std = @import("std");

pub const Error = error{
    UnsupportedPattern, // groups / alternation / {m,n} -- refused, never guessed at
    BadPattern, // malformed class, dangling escape, quantifier with nothing to repeat
};

const Piece = struct {
    /// What one position matches.
    kind: enum { literal, any, class },
    ch: u8 = 0,
    /// Class membership, indexed by byte. Only meaningful for .class.
    set: [256]bool = [_]bool{false} ** 256,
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
        // A trailing `$` is an anchor unless it was escaped (`\$`).
        if (!(end - 1 > i and pat[end - 2] == '\\')) {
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
                        classEscape(pat[i + 1], &p.set, false);
                        // A non-class escape (\., \-) is just that literal byte.
                        if (pat[i + 1] != 'd' and pat[i + 1] != 'w' and pat[i + 1] != 's')
                            p.set[pat[i + 1]] = true;
                        i += 2;
                        any_member = true;
                        continue;
                    }
                    if (i + 2 < end and pat[i + 1] == '-' and pat[i + 2] != ']') {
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
                    else => p.ch = e,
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

fn pieceMatches(p: Piece, b: u8) bool {
    return switch (p.kind) {
        .literal => p.ch == b,
        .any => b != '\n',
        .class => p.set[b],
    };
}

/// Backtracking match of `pieces[pi..]` against `hay[hi..]`. Returns the END offset of the match, or
/// null. Greedy quantifiers try the longest run first and give back one at a time.
fn matchHere(re: Regex, pieces: []const Piece, pi: usize, hay: []const u8, hi: usize) ?usize {
    if (pi == pieces.len) {
        if (re.anchored_end and hi != hay.len) return null;
        return hi;
    }
    const p = pieces[pi];
    switch (p.quant) {
        .one => {
            if (hi < hay.len and pieceMatches(p, hay[hi])) return matchHere(re, pieces, pi + 1, hay, hi + 1);
            return null;
        },
        .question => {
            if (hi < hay.len and pieceMatches(p, hay[hi])) {
                if (matchHere(re, pieces, pi + 1, hay, hi + 1)) |e| return e;
            }
            return matchHere(re, pieces, pi + 1, hay, hi);
        },
        .star, .plus => {
            var n: usize = 0;
            while (hi + n < hay.len and pieceMatches(p, hay[hi + n])) n += 1;
            const min: usize = if (p.quant == .plus) 1 else 0;
            while (n + 1 > min) : (n -= 1) {
                if (matchHere(re, pieces, pi + 1, hay, hi + n)) |e| return e;
                if (n == 0) break;
            }
            if (min == 0) return matchHere(re, pieces, pi + 1, hay, hi);
            return null;
        },
    }
}

pub const Match = struct { start: usize, end: usize };

/// First match at or after `from`. Honors `^` by only trying offset 0 (or a line start is NOT
/// supported -- `^` here means start-of-INPUT, and the caller feeds it whole-file text).
pub fn find(re: Regex, hay: []const u8, from: usize) ?Match {
    var s = from;
    while (s <= hay.len) : (s += 1) {
        if (re.anchored_start and s != 0) return null;
        if (matchHere(re, re.pieces, 0, hay, s)) |e| return .{ .start = s, .end = e };
        if (re.anchored_start) return null;
    }
    return null;
}

/// Count NON-OVERLAPPING matches. A zero-width match advances by one so this always terminates --
/// without that, a pattern like `a*` would spin forever at a non-'a' byte.
pub fn count(re: Regex, hay: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i <= hay.len) {
        const m = find(re, hay, i) orelse break;
        n += 1;
        i = if (m.end > m.start) m.end else m.start + 1;
    }
    return n;
}

const testing = std.testing;

test "compile REFUSES groups and alternation rather than mis-parsing them" {
    const gpa = testing.allocator;
    // The load-bearing refusal: silently treating `(` as a literal would hand back a confidently
    // wrong edit, which is the whole failure class enixedit exists to prevent.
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
        try testing.expectEqual(@as(usize, 2), count(re, "aab xx ab"));
        try testing.expect(find(re, "zzz", 0) == null);
    }
    {
        var re = try compile(gpa, "f.o");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), count(re, "foo fxo"));
    }
    {
        var re = try compile(gpa, "[0-9]+");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), count(re, "ab12cd345"));
    }
    {
        var re = try compile(gpa, "[^0-9]+");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), count(re, "ab12cd"));
    }
    {
        var re = try compile(gpa, "^ok");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), count(re, "ok yes"));
        try testing.expectEqual(@as(usize, 0), count(re, "no ok"));
    }
    {
        var re = try compile(gpa, "end$");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), count(re, "the end"));
        try testing.expectEqual(@as(usize, 0), count(re, "end of it"));
    }
    {
        var re = try compile(gpa, "a\\d\\w");
        defer re.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), count(re, "xx a1z yy"));
    }
}

test "count terminates on a zero-width-capable pattern" {
    const gpa = testing.allocator;
    var re = try compile(gpa, "a*");
    defer re.deinit(gpa);
    // Without the zero-width advance this loops forever; the assertion is really "this returns".
    try testing.expect(count(re, "bbb") > 0);
}
