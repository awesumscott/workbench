# edt — the bulk edits `Edit` structurally cannot do

**Status:** `[active]` — extracted from the Enix monorepo (`tools/enixedit/`, Enix tracker task
`01M2GMJN0`) into this standalone repository and renamed `enixedit` → `edt`, following the same
extraction shape `trk` took earlier out of the same monorepo. Enix consumes it from `PATH`; the
Enix-side adoption doc is `docs/design/process/edt.md` in that repo. Promotion trigger inherited from
the pre-extraction doc: the first fan-out wave in which no lane reaches for `python3 - <<'PY'` to
perform a file edit.

This doc is `edt`'s. The repository's other product, the `workbench` MCP server that serves `edt`'s
verbs as tools beside git, process, wait, Windows-exe and scratch-fs verbs, is designed in `server.md`;
nothing there changes the strictness contract below.

## The problem, measured

Agents route file edits through the shell. Measured 2026-08-26 across all 56 session transcripts for
the Enix project (14,343 Bash calls, 1.4 GB):

| shape | count | share of heredoc calls |
|---|---|---|
| `python3 -` inline script | 846 | 52% |
| ├ of which **file edits** (read + write) | 721 | 85% of those |
| │  ├ single-site edit | 543 | 75% of those |
| │  ├ multi-file edit | 96 | 13% |
| │  ├ loop / programmatic edit | 42 | 5% |
| │  └ regex-driven edit | 40 | 5% |
| `cat >` / `cat >>` file write | 496 | 31% |
| `git commit -F -` | 111 | 7% |
| `trk edit --append-body` | 37 | 2% |

**1,147 of 1,614 heredoc calls (71%) are file edit/write routed through a shell.** Median body 1,406
bytes, p90 3,538, max 9,811.

Three separate costs fall out of that, and only the third needs new code:

1. **Quoting hazards.** Text crossing the shell can be mangled by it. Measured the same day: a
   backtick-quoted identifier inside a double-quoted bash array assignment was *executed*, silently
   deleting a word from the text being written. Nothing errored.
2. **Opacity.** A multi-KB heredoc body becomes "the command" in every log, transcript and guard. A
   `PreToolUse` guard that pattern-matched raw command text was denying `git commit` because the
   commit *message* described a gate run — prose matched as code.
3. **No atomicity, no dry-run, no anchor discipline.** An inline script editing six files that throws
   on the fourth leaves the tree half-changed, with no report of what landed.

## What is NOT this tool's problem

**543 of the 721 edits are single-site** — one file, one exact replacement. A harness's own file-edit
tool (Claude Code's `Edit`, the tool this was originally scoped against) does those natively, with no
shell, no quoting, and no heredoc. That is a behavioural fix, not a missing tool, and building a CLI
for it would institutionalise the detour instead of removing it.

Likewise the ~150 prose calls (commit messages, task bodies): `git commit -F <file>` already exists,
and a `--body-file`-shaped flag is the right shape for a structured backlog tool (`trk` has one).
Writing the file with the harness's own `Write` tool keeps the content out of the shell entirely.

So this tool exists for the **~180 edits a native single-site edit tool cannot serve**: multi-file,
regex-driven, and loop/programmatic.

## The transport ruling

There are exactly **two ways for bytes to reach a program without the shell touching them: a file, or an
fd the shell did not populate from text.** Everything else is a quoting exercise. Ranked:

- **Args** — correct for single-line values. For prose or code they are strictly worse than a heredoc:
  single quotes cannot contain single quotes, and double quotes expand backticks and `$`.
- **Heredoc** — `<<'TAG'` with a *quoted* tag is byte-exact and performs no expansion at all. Its
  failing is not correctness but opacity (cost 2 above).
- **stdin is not a third option.** It inherits whichever source fills it: `< file` is the file option,
  `<<'EOF'` is the heredoc option. Naming it separately double-counts.
- **File** — the content never touches the shell, and the command line stays short and greppable. This
  is why `git commit -F <file>` exists.

**Ruling: single-line args for simple verbs, a JSON plan file for the compound case, and no heredoc path
at all.** The simple verbs are sugar that desugars to a one-edit plan, so there is one execution path,
not two.

## Why a JSON plan rather than richer args

A plan file is not merely a transport that dodges quoting — it is what makes the guarantees expressible:

- **Atomicity.** Every edit applies or none does. Nothing else on this list is available to a shell
  one-liner.
- **Dry-run.** Report every hunk before touching the tree.
- **Anchor discipline.** An anchor matching 0 or >1 times is a **refusal**, never a guess. This is the
  invariant that makes the tool safe to trust, and the one inline Python does not have — a `str.replace`
  silently rewrites every occurrence, and a non-matching one silently does nothing.
- **An inspectable artifact.** The plan is diffable and re-runnable, and matters most when several
  agents are editing in parallel and one of them is wrong.

JSON specifically because a caller writes it with a dedicated file-write tool (no shell involvement)
and its escaping is well-defined, unlike any delimiter-based format, which reintroduces the
terminator-collision problem a heredoc already has.

## Invariants

1. **Strictness is the product.** A permissive bulk-edit tool is *more* dangerous than the Python it
   replaces, because it will be trusted more. Ambiguity fails the run.
2. **All-or-nothing.** A failed edit leaves the tree byte-identical to its pre-run state.
3. **No shell in the data path.** No verb ever takes multi-line text as an argument.
4. **Report what changed, per hunk.** A silent success is indistinguishable from a no-op, which is the
   defect class this whole area keeps producing.
   Every outcome lists each match's line, column and before/after preview (capped), refusals and
   dry runs included.

## Code shape: a library module, and a thin CLI shell over it

`src/edit.zig` holds every verb's logic — the `Edit`/`Plan`/`Outcome` types, `validate`,
`applyToBuf`, the glob/regex/conflict machinery, and the `apply` / `simpleEdit` / `conflictList` /
`conflictResolve` entry points — as typed functions: typed inputs (plus an allocator/`Io`), and a
typed result or a typed error carrying enough detail to render every message the CLI prints today.
Nothing in `edit.zig` prints or calls `std.process.exit`. `src/main.zig` is a thin shell over it:
argv parsing, one call into `edit.zig` (via the `edt` module below), and rendering the typed
result/error as stdout/stderr text and an exit code — it decides nothing about what a valid plan is
or whether an anchor count matched.

`src/edt.zig` is the library's **module root** (the `edt` module `build.zig` exposes via
`b.addModule`), re-exporting `edit.zig` and the small regex matcher `rx.zig` it uses for `op: regex`.
This is the shape `trk` uses for its own `tracker` module (`src/tracker.zig` re-exporting `model.zig`/
`store.zig`/etc.) and exists for the same reason: a future consumer that is not the CLI — the
workbench MCP server (Enix tracker `01M29TNCR`) — imports `edt` as a Zig module and calls its typed
functions directly, with no shell and no schema drift, since the MCP tool schema is derived from the
same `verb_table` the CLI's `--help`/dispatch already reads.

**A test-reachability gotcha, load-bearing enough to restate here:** Zig only discovers a `test` block
inside an `@import`-ed file when something in a test-reachable path actually references that file's
contents — a plain `@import` that is never used, or a call from ordinary (non-test) code like
`main()`, does **not** pull the imported file's tests into the binary. `src/edt.zig` carries a
`test { std.testing.refAllDecls(edit); }` forcer for exactly this reason: without it, `zig build test`
silently drops `edit.zig`'s (and transitively `rx.zig`'s) tests to whatever `main.zig` alone
contributes, staying green at a smaller count. `build.zig`'s `test` step runs two separate `addTest`
artifacts — one rooted at `edt.zig` (picks up the forcer, and through it every verb-logic and regex
test) and one rooted at `main.zig` (its own small CLI-parsing test) — so the full suite needs no
single shared root and no fragile ordering between the two files.

The strictness contract above is unchanged by any of this: `apply`/`simpleEdit` run the exact
validate-before-write path (glob expansion, per-file/chained-count validation, one write per distinct
file only once every edit has validated), returning a typed `ApplyResult` — `ok`, `dry_run`, per-edit
`outcomes`, `empty_globs`, and the paths actually `files_written`. A refusal that needs to carry
numbers (a conflict's hunk count vs. an asserted `--count`, or vs. a requested `--hunk`) is returned as
DATA on a typed result, the same "expected, structured no" shape `Outcome`/`ValidateResult` already
use, rather than as a bare error tag that would lose the numbers the message needs.

## Rejected alternatives

- **A delimiter-based plan format** (`REPLACE <<< old >>> new`) — reintroduces terminator collision,
  the exact problem heredocs have, with a bespoke parser instead of a standard one.
- **Extending a native single-site edit tool's semantics for bulk edits** — would institutionalise the
  shell detour for the 543 cases that need no tool at all.
- **A `--body` arg accepting multi-line text** — the quoting hazard is the thing being removed; adding
  a shell-parsed path back in defeats the exercise, and it would become the default because it is one
  call shorter.

## Line endings (01M9B9CWX)

Replacement text is written byte for byte, so a `\n` in `to` used to land LF lines inside a CRLF file with
no warning, and Windows is a shipped target. Invariant 1 decides it: an edit never writes a mixed ending.
Each edit classifies the text it runs on as LF, CRLF, mixed or none (`edit.endingOf`, the one classifier).
An LF or CRLF file gets `to`'s newlines translated to its ending, and the outcome `note` records it; a file
with no newline takes `to` verbatim; a mixed file has no ending to follow, so an edit whose `to` contains a
newline is refused; a `to` that mixes both endings is refused. Matching is out of scope and stays strict:
`find` never matches across endings (a `\n` does not match `\r\n`), which surfaces as a count refusal.

## Scope amendment: per-hunk conflict resolution (2026-08-26)

The original scope was "the edits a native single-site edit tool cannot express" — multi-file, regex,
programmatic. Merge conflict resolution is a different domain, so it is recorded here as a deliberate
WIDENING rather than slipped in under the existing wording.

**Why it belongs.** It is the same product: strict, atomic, reviewable file mutation that never routes
content through the shell. And it earns its place on the same evidence base. Measured across the
session transcripts, 59 commands touch conflict markers:

| | count |
|---|---|
| **RESOLVE** (rewrites the file) | **20** |
| LOCATE (`grep -n`) | 24 |
| COUNT (`grep -c`) | 10 |
| other inspection | 5 |
| `git checkout --ours/--theirs` | **0** |

The zero is the argument. Git's only CLI resolution is **whole-file** `--ours`/`--theirs`, and across
the entire history nobody used it once — it is too blunt for the actual job. Per-hunk resolution simply
does not exist in git's CLI, which is why twenty hand-written resolvers had to be written instead.

**One-at-a-time is the safety property, not a limitation.** Every one of those 20 scripts resolved
*every* conflict in the file by dropping one side wholesale. That is fine when the merge happens to be
uniform and silently wrong the moment two hunks need different answers — and nothing in the script
would say so. `--hunk N` makes the blunt version impossible to reach by accident.

**`--keep` names the SURVIVOR, not the casualty** (`head` | `incoming` | `both`), because after the
edit you review what is in the file. `both` is a real resolution the drop-framing cannot express, and
`--flip` puts the incoming side first — order carries meaning whenever the conflicting region is a
sequence (a CHANGELOG, an import block, a registry). Passing `--flip` without `--keep both` is an
ERROR, never silently ignored: a flag that cannot apply must say so.

**`--keep text`** (`--to <s>`, or `--to-file <path>` read by edt itself) covers the merge that is a
combination of both sides: the caller's content replaces the whole hunk, markers and any diff3 base
included, in one atomic step, where `both` plus a second edit was two non-atomic steps with nothing tying
the second to the hunk. `--to` stays single-line per the transport ruling; `--to-file` is how multi-line
text reaches edt without crossing a shell. `to` with another keep, or `text` without it, is an error.

Unbalanced or nested markers are refused rather than guessed at, and `--count M` asserts the file still
holds M conflicts, so a file that moved underneath you fails instead of resolving the wrong hunk.

## The regex subset, and why groups are absent

`op: regex` supports literals, `.`, `[...]` classes (ranges, `^` negation), `* + ?`, anchors `^ $`, and
the escapes `\d \D \w \W \s \S`. It **refuses** capture groups, alternation and `{m,n}`.

That is an evidence call, not taste. Measured over 104 real regex edits in the pre-extraction Enix
history — 67 `sed -i` invocations plus 37 python `re.sub` bodies — **5 used a capture group and 2 a
backreference**, while 66 of the 67 sed calls used nothing beyond `. * + ?` and 16 used a character
class. Groups buy ~5% of the need at the cost of most of an engine's complexity and its entire
catastrophic-backtracking failure class.

The refusal is the load-bearing part: a pattern containing `(` is an error, because silently treating
it as a literal paren would hand back a confidently wrong edit — the exact failure this tool exists to
prevent. `count` then defuses the remaining regex footgun, since an over-broad pattern matching nine
things when three were asserted fails the whole run and writes nothing. That is strictly safer than
`sed -i`, which rewrites all nine silently.

**Anchors are per line** (01M9B9FP3). `^` and `$` anchored the whole input while `.` already stopped at a
newline, so "every line starting with X" was unexpressible and a migrated `sed` pattern (whose anchors are
per line) meant the opposite of what edt did. `^` now matches at offset 0 or after a `\n` that has a line after it (no phantom empty line after a trailing newline, so `^$` counts real empty lines); `$` at the end
or before a `\n` or `\r\n` without consuming the `\r`, and `.` stops before a CRLF's `\r`, so CRLF files
behave like LF ones. The grammar is not widened: each is still only at the pattern's start/end. It was a
safe failure (a count refusal) and is now a served need; a pattern whose count changes is refused by
`count`, never over-edited.

**A whole-match reference, still no groups** (01M9B9CWY). Without one, "wrap, prefix or suffix every match"
was impossible (`insert_*` take literal anchors only). The replacement token `$&` expands to the matched
bytes, which needs no engine change since the span is already known; `$$` is a literal `$`, and any other
`$` is refused, so a habitual `$1` fails instead of writing a literal "$1" (Invariant 1). The group evidence
above is unchanged: a group is still an engine feature, and a pattern with one is still refused. Only
`regex` interprets `$`.

## `replace_between`: nesting-naive, nearest-following-end pairing

Of the 50 corpus cases that looked like line manipulation: 0 used a literal line index, 3 were
anchor-relative inserts `insert_after` already covers, 10 were incidental split/join, and the dominant
32 were *scan-and-rewrite* — of which 9 operate on a region BETWEEN TWO ANCHORS (e.g. rfind a
`## 2026-08-20` heading, split head/block, replace the block) and 6 are stateful line machines (5 of
them conflict resolvers, now served by the `conflict` verb). `replace_between` serves the 9; a state
machine is not expressible as find/replace, and forcing the remaining 1 into a plan format would be
worse than the Python it replaces, so that shape stays absent.

Shape: `{"op":"replace_between","file":F,"find":<start>,"until":<end>,"replace":<text>,"count":N}`.
`count` asserts the number of REGIONS found, not a byte-anchor count. Both anchors are left
byte-identical in the output — only the interior between them is replaced — so a caller can chain
regions where one region's end anchor is the next region's start anchor text.

**The load-bearing ruling: the end anchor is searched FORWARD FROM the start anchor and paired with
the NEAREST following match, then scanning resumes immediately after that end anchor for the next
region.** Rejected: "first start .. last end" — global-extremes pairing that, given N separate regions
in one file, reports ONE region spanning the whole span and silently swallows everything BETWEEN the
regions as if it were interior content. That is exactly the over-broad silent rewrite this tool exists
to refuse, so it was never a candidate once named. The chosen shape is also deliberately
NESTING-NAIVE: a start anchor found INSIDE an already-open region is not treated as a region of its
own. That is a feature, not a gap — this op serves "rewrite the block between two headings", not
bracket-matching, and nested matching is the stateful-line-machine shape ruled out above.

A start anchor with no following end anchor anywhere in the file is simply not counted as a region —
that surfaces as an ordinary `count` mismatch (a refusal), the same policy as every other anchor in
this tool, not a distinct error path.

Asserted by `regionsOf`'s and `applyToBuf`'s tests in `src/edit.zig`, load-bearing one named "TWO
regions in one file" — a file with two independent `START..END` spans, asserting both the region count
AND that the untouched gap between them survives byte-identical. That is the one test that would fail
under the rejected "first..last" shape and pass under a shape that only handles a single region.

## `--glob`: per-file count, never aggregated across the matched set

Of 34 multi-file corpus cases, 25 iterate a literal path list, which a plan already expresses as one
edit per file; a glob serves the other 9, which discover their file set by glob/`os.walk` rather than
naming it. Supports `*` within one `/`-separated path segment and `**` matching zero or more whole
segments (the only construct that crosses a directory boundary) — no `?`, no `[...]` classes, no brace
expansion, the same evidence-minimal stance as the regex subset.

**The load-bearing ruling: `count` is enforced PER FILE, never aggregated across the glob's matched
set.** A glob-bearing edit is expanded into N ordinary file-edits BEFORE validation runs — one per
matched file, each carrying the same op/find/until/replace/count — so the EXISTING whole-plan
atomicity (one edit's wrong count refuses everything, nothing written) makes per-file strictness fall
out for free, with no separate code path to keep in sync. Rejected: an aggregate count summed across
the matched set. That would let a file with zero matches hide behind a file with two, which is exactly
the silent-wrong `count` exists to prevent — the whole reason a "how many, total" number is weaker than
"how many, in EACH ONE" for a strictness tool. A glob matching zero files is, by the same logic, its
own refusal (the "silently doing nothing" failure class) rather than a silent no-op.

Asserted by `src/edit.zig`'s glob tests: `globMatch` for the `*`/`**` segment semantics, `globFiles`
for discovery + deterministic sort order, and — load-bearing — "count is enforced PER FILE" for the
per-file-not-aggregate ruling (one matched file with the wrong count refuses the whole plan even
though another matched file is exactly right) plus a zero-match-glob refusal test.

## Same-file chaining: N edits on one file fold sequentially, never re-read from disk

An adversarial review found the atomicity guarantee broken by the one case it never covered: two edits
targeting the SAME file. Validation read every edit's file independently from disk and checked `count`
against that read; a later, separate apply pass re-read each file again and applied. Two edits on
`a.txt` — `"foo"->"bar"` count:1, then `"bar"->"baz"` count:1 — both validated against the identical
untouched original (each seeing exactly one match), and then the apply pass's read of edit 2 saw edit
1's own output already on disk (`"bar bar"`) and rewrote BOTH occurrences. A plan that asserted a
single-site edit produced two, with the first write already landed — exactly the "silently rewriting
every occurrence" failure `count` exists to refuse, in the tool's own apply path. `--glob` made this
easy to hit by accident: two glob-edits with overlapping matched sets expand to duplicate `file`
entries with nothing to catch it.

**Fix shape, and why over the alternative:** the two candidates were (a) reject a plan whose expanded
edit list contains a duplicate `file`, or (b) fold every edit into a PER-FILE in-memory buffer,
chained in plan order, re-validating `count` against the CURRENT buffer before each fold. (a) is a
coarser guard that also forbids a legitimate, common shape: two edits that deliberately act on the
same file in sequence (insert a marker, then edit relative to it) is exactly the kind of plan an agent
should be able to write as one atomic unit rather than two separate `edt` invocations. (b) is strictly
more capable AND correctly subsumes the accidental-overlap case: two glob-edits that accidentally
cover the same file now validate the SECOND one against the FIRST one's actual output, so an
accidental double-edit either produces a well-defined chained result or — the far more likely outcome,
since the counts were asserted against the original, not the chained state — a clean whole-plan
refusal. Chose (b).

`validate` now owns both checking AND folding: it keeps a per-file buffer (first touch reads the file
from disk; every edit after the first for that file reads the PRECEDING edit's output), computes
`matchCount` against that buffer, and only calls `applyToBuf` — folding the result back into the
buffer — once that edit's count matches. Nothing is written to disk until every edit in the plan has
folded successfully; `apply` then writes each file's FINAL buffer exactly once (one write per FILE,
which is also what makes the duplicate-file case atomic rather than merely sequential-and-hoping the
second write doesn't race the first).

The validation-atomicity guarantee (`apply --help`'s "a plan wrong in its sixth edit never
half-applies its first five") is airtight even across same-file/glob-overlap edits. It remains, as
before, an I/O guarantee's boundary: a disk write failing partway through the final per-file write
pass (out of space, permissions) can still leave some files written and others not — there is no
cross-file filesystem transaction underneath it. `apply --help` says this explicitly instead of
implying an unconditional guarantee.

Asserted by two same-file tests in `src/edit.zig`: a plan with a same-file/glob-overlap that asserts
the ORIGINAL (unchained) count refuses whole with the file byte-identical afterward (proving `matches`
was computed against edit 1's OWN output, not a fresh disk read), and the same two edits with a
correctly-chained count succeed and produce the correctly-folded content — proving the fix makes
chaining a supported feature, not merely a non-crash.

## `--glob` exclusions: generic build/VCS defaults, project-specific entries as config (01M2GMJN0)

`globFiles` prunes a fixed set of directories PRUNING (not post-hoc filtering, via
`Io.Dir.walkSelectively`, so the walk never descends into an excluded directory at all): a leading-`**`
pattern (`**/*.md`, `**/*.zig`) is natural to type — `**` is advertised as crossing directory
boundaries — and without an exclude list it would walk (and make writable, via a glob-edit's `count`
assertion matching identically in each) a VCS internal, a build-cache tree, or (in a repo like Enix's
own, running under a multi-agent fan-out harness) a live agent's own full-checkout worktree sitting
inside the tree it is editing.

**GENERIC vs. PROJECT-SPECIFIC is a real seam, not a style choice.** `default_excluded_dirs`
(`.git`, `.zig-cache`, `zig-out`) is true of essentially every Zig repo using this tool and is built
in. Anything shaped by the CALLING project — an agent harness's own worktree/scratch directories, a
language-specific build tree this tool has no opinion about, a `node_modules`-style dependency
cache — is not this tool's business to hardcode, because a fixed list either misses a caller's actual
hazard (this tool has never heard of the caller's harness) or accretes entries forever as new callers
show up. That decision was explicitly deferred to this extraction by the pre-extraction doc (moved
from Enix's own `docs/design/process/enixedit.md`), which had already isolated the exclude set as one
named constant for exactly this reason.

**The mechanism: `.workbench.json`'s unified `edt.exclude` key** (docs/server.md "Config"). Originally
(pre-extraction, and through this tool's own first extraction pass) a dedicated per-repo
`.edt-exclude.json`, read only from the directory a `--glob` call ran against; **hard-cut-over to the
one per-project `.workbench.json` (Enix 01M2JMMNH, built with 01M2HQBYF part 2) — a lone
`.edt-exclude.json` with no `.workbench.json` present is no longer read at all, by the CLI or the MCP
`edt_*` tools.** The cutover, not a coexisting fallback, because `.edt-exclude.json` read only at the
invocation directory was already broken two ways a fallback would have perpetuated: a project keeping
two config files means two discovery rules to align and two places an agent must know to look, and a
glob run from a subdirectory (`.claude/` itself, say) read no config at all and so walked the very
`worktrees/` directory the entry exists to prune.

**Discovery**: walk up from the call's own root — the directory a `--glob` call runs against, or a
single `--file`'s own directory when the call names exactly one target — to the first enclosing work
tree's top level (`config.zig`'s `findWorkTreeTop`; never above it, never from a bare process cwd
untethered to the call), and read `.workbench.json` there (`config.loadProjectConfig`). An **anchored**
(`/`-bearing) entry is anchored at that discovered tree top and **rebased** onto the call's own root
when the root is a subdirectory of it (`config.rebaseExcludesForRoot`; `.claude/worktrees` at the tree
top becomes `worktrees` for a call rooted at `.claude/`), and drops entirely if the rebase would place
it outside the call's own root. A **bare** entry is untouched by rebasing — see "Matching semantics"
below. `edit.zig` itself does no discovery or config-file parsing at all: it only takes the caller's
already-resolved `extra_excludes` list, the same module boundary the pre-extraction design drew for
`.edt-exclude.json` — only the caller doing the discovery changed.

Shape: `{"edt": {"exclude": ["<pattern>", ...]}}`, where each pattern uses the exact bare-vs-slash
matching rule `isExcludedDir` already applies to the built-in defaults (a bare name like `zig-out` is
depth-independent; a `/`-bearing entry like `.claude/worktrees` is root-anchored, mirroring
`.gitignore`'s own anchoring rule). An absent `.workbench.json` (or one present with no `edt.exclude`
key) is not an error — it means "no project-specific excludes beyond the built-in defaults", which is
both the correct behaviour for a repo that has never configured this tool and the only value that keeps
the built-in default set's own tests meaningful in isolation. A malformed config (present but not valid
JSON, an unknown key, or a value of the wrong shape) IS a hard error naming the file and the exact
dotted key (`config.zig`'s `ConfigProblem`): a config that exists but cannot be read must never be
silently treated as "no excludes", which would be exactly the silent-wrong-answer failure class this
whole tool exists to refuse elsewhere.

**Enix's own project-specific entries — `.claude/worktrees`, `.claude/tmp-agent`,
`.claude/gate-preserved`** — moved out of this tool's built-in defaults at the original extraction, into
Enix's own `.edt-exclude.json` at its repo root, and now into Enix's own `.workbench.json` `edt.exclude`
in this cutover's same commit (01M2HQBYF part 2), so Enix's own glob-edit behaviour is unchanged
end-to-end. `--file` still reaches any individual path inside an excluded directory directly if a
caller genuinely needs to; there is still no opt-out flag for the excluded set itself, matching the
pre-extraction ruling that a permissive escape hatch on a strictness tool is exactly the kind of
addition to avoid absent a demonstrated need.

Asserted in `src/edit.zig`: `globFiles`/`isExcludedDir` tests proving the two-direction property
directly — the SAME fixture directory (`.claude/worktrees`, `.claude/tmp-agent`,
`.claude/gate-preserved` planted inside it) is fully walkable with no `extra_excludes` supplied, and
fully pruned once the Enix-shaped entries are supplied as `extra_excludes` — plus an `isExcludedDir`
test proving an extra entry obeys the exact same bare-vs-slash anchoring rule as a built-in one. The
config-file half (absent/present/malformed `.workbench.json`, and the anchor-rebase rule) is asserted
in `src/config.zig`'s own `loadProjectConfig`/`rebaseExcludesForRoot` tests; the cutover itself — a
`.workbench.json` exclude honoured, a LONE `.edt-exclude.json` silently ignored, a malformed
`.workbench.json` refused naming the file and key, and anchoring correctly rebased for a subdirectory
call — is asserted end-to-end in `src/main.zig` (the CLI's own `loadExtraExcludesOutcome`/
`resolveCallRoot` tests) and `src/edt_tools.zig` (the MCP seam's own tests).

### Matching semantics: `.gitignore`'s own anchoring rule

The built-in list, and any project config on top of it, is matched the way `.gitignore` matches. A
**bare name** (`.git`, `.zig-cache`, `zig-out`) is **unanchored — it excludes that directory at ANY
depth**; an entry **containing a `/`** is **anchored to the repo root**, exactly as a slash-bearing
`.gitignore` pattern is. Matching is always segment-aligned, never substring, so `zig-out-old` and
`my-zig-out` are ordinary walkable source directories.

Depth-independence for the bare names is the load-bearing half: a repo containing a sub-project with
its own build outputs (Enix's `annex/prism`, historically) needs its NESTED `zig-out`/`.zig-cache`
pruned too, not just a root-level one — a root-anchored-only matcher would leave those discoverable,
and therefore writable, by a `**` glob-edit, which is worse than the root-level case because such a
write silently rewrites generated artifacts and can corrupt a build tool's content-addressed cache
state.

Asserted in both directions, since a one-sided proof here is satisfiable by `return true`: nested
lookalike directories (`annex/prism/zig-out-old`, `annex/prism/.zig-cache-notes`) are NOT excluded
alongside genuinely-nested excluded ones (`annex/prism/zig-out`, `annex/prism/.zig-cache`,
`annex/prism/.git`) that ARE.

## Not built, and why

A stateful line-machine op (arbitrary multi-step scripted edits with local state carried between
steps) was considered and rejected: of the corpus cases that looked like they might need one, all but
a handful were conflict resolution (now the dedicated `conflict` verb) or a `replace_between` region
rewrite. Forcing the residual few into a general state-machine plan format would cost more surface
area and more ways to be ambiguous than it would save over just writing (and reviewing) a short,
one-off script for those specific rare cases.

## Relationship to other tooling

A harness's own native single-site file-edit tool remains the first choice; this is the escape hatch
for what it cannot express. In the Enix monorepo this extracted from, `.claude/hooks/
shell-edit-advisor.sh` is the push half — a `PreToolUse(Bash)` advisory that names the right instrument
at the moment a shell edit is about to run, since a doc is only reached by someone who already thought
to look. See that repo's `docs/design/process/edt.md` for the Enix-side adoption rules.
