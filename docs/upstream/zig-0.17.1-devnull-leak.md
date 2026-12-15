# Zig 0.17.1 `Io.Threaded`: `.ignore` leaks a non-CLOEXEC `/dev/null` to every later child

Not searched upstream yet; search Codeberg for `getDevNullFd`, `null_file`, `StdIo.ignore` before filing.

Suggested title: `std.process.spawn: StdIo.ignore opens /dev/null without O_CLOEXEC and caches it, leaking it into every later child`

Description. `Threaded.getDevNullFd` (`lib/std/Io/Threaded.zig`, ~15587) opens `/dev/null` with `.{ .ACCMODE = .RDWR }` and no `CLOEXEC`, then stores it in `t.null_file` until `Threaded.deinit`. Each spawn with an `.ignore` stream `dup2`s that fd onto 0-2 in the child (`:15520` fork path, `:17573` posix_spawn path), and the original fd stays open in the child because nothing closes it. After the first `.ignore` spawn, every later child of the process, whatever its stdio options, inherits one extra read-write `/dev/null` fd.

Repro (Linux):

```zig
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var a = try std.process.spawn(io, .{ .argv = &.{"true"}, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    _ = try a.wait(io);
    // Any later child, even one with inherited stdio, lists the stray fd:
    var b = try std.process.spawn(io, .{ .argv = &.{ "sh", "-c", "ls -l /proc/self/fd" } });
    _ = try b.wait(io);
}
```

Expected: the second child lists 0, 1, 2 and the `ls` directory fd. Observed: an additional `/dev/null` fd (3 or higher) opened read-write. Run it from a clean shell: a parent that itself holds an inheritable fd (`flock(1)` keeps its lock fd open for the command it runs) adds that fd to both listings, which is why this tree's own test (`platform.zig`, "spawn: an .ignore child sees exactly fds 0-2 plus what this process inherited") expects 0-2 plus the test process's own non-CLOEXEC fds.

Fix: open with `.CLOEXEC = true`. The `dup2` onto 0-2 clears the flag on the copy, so the child still gets its null stdio, and only 0-2 survive `exec`. (The `.file` stdio path can serve as a workaround today: open `/dev/null` yourself with `O_CLOEXEC` and pass it.) On Windows `getNulDevice` opens the NUL device with `Attributes.INHERIT = true`; with `bInheritHandles = TRUE` (see #30727) the same handle reaches later children.

Zig version: 0.17.1.
