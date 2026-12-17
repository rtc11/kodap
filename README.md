# kodap

A dependency-free C3 JVM debugger prototype, intended as a foundation for Kotlin
debugging. It speaks JDWP directly, without JDI or LLDB. An initial stdio DAP
adapter supports nvim-dap, nob/Gradle JVM builds, and JVM launch/attach.

**Start here:** [Kotlin sample and Neovim setup](examples/kotlin/README.md).

The Neovim integration detects the nearest build and owning module/task from
the current Kotlin file. Nob's `launch-info` incrementally compiles and resolves
the JDK, entrypoint, runtime classpath and source roots. Kodap launches compiled
classes directly with `java -cp ...`; debugging does not package a release jar.
Compiled `SourceFile`/line tables resolve breakpoints, including Kotlin
objects and `@file:JvmName` facades. No hardcoded main class or source path is
needed. See [Neovim setup](examples/neovim/README.md).

The application shortcut starts directly instead of choosing between application
and test configurations. It continues a paused session, guards running sessions,
remembers ambiguous application targets, and supports project-local `.kodap.json`
profiles. For nob projects, `dt` debugs an annotated method under the cursor and
`dT` debugs the current Kotlin test file, using explicit JUnit selectors rather
than an application or suite fallback. Gradle JVM builds use the same commands;
see [Gradle integration](integrations/gradle/README.md) for task/JDK profiles.

The original `~/code/kotlin/nob2.kt/nob` and bundled launcher both include the
`launch-info` command. Projects with older copied nob launchers must update those
copies before using this debug launch path. Manual prebuilt-jar launch/attach
still works. Cold launches still bootstrap/compile as needed; warm launches
skip unchanged compilation, but still pay nob and JVM startup overhead.

## Build and run

Tested with C3 0.8.7 pre-release and OpenJDK 27 on Apple Silicon macOS.

```sh
c3c build
```

Start the application JVM suspended, with debug information available:

```sh
java -agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:5005 -cp path/to/classes example.Main
```

Attach with a JVM binary class name and a source line number:

```sh
./out/kodap 127.0.0.1 5005 example.Main 12
```

For Kotlin top-level functions, the class is often `example.MainKt`. Quote names
containing `$`, such as `'example.Main$Nested'`. This CLI accepts exactly one
class/line breakpoint. It prints `PENDING`, `BOUND`, and `HIT` as appropriate,
then detaches at the first hit. Detaching removes requests and resumes the target.
A missing breakpoint produces a nonzero exit when the VM exits.

With Gradle, enable debugging on the **application/test JVM**, not just the
Gradle daemon. Use the actual debug port printed by that task. For reliable
startup breakpoints, the target must wait for the debugger (`suspend=y`). Attaching
to an already running VM cannot recover execution that has already happened.

JDWP permits control over the target process. Keep the listener bound to
loopback; do not expose it to untrusted networks.

## Implementation

`project.json` now builds `src/client/`. The original REPL and command/event
implementations in `src/main.c3` and `src/jdwp/` remain as historical reference,
but are not compiled. They still use older C3 syntax. This keeps the original
work intact while replacing the transport and lifecycle together, rather than
carrying unsafe shared reply maps into the new client.

The active client provides:

- Full handshake validation and length-delimited TCP reads, including fragmented
  headers/payloads and multiple packets arriving together.
- Complete writes, packet size checks, bounded decoding, negotiated JVM ID widths,
  and monotonically increasing request IDs.
- A single socket owner that queues events while waiting for command replies,
  without shared-map races or busy-wait loops.
- Ten-second connection/reply/packet-read deadlines. Idle event waiting has no
  timeout.
- Class-prepare subscription before loaded-class lookup, pending breakpoints,
  suspension during class preparation, line-table resolution, and deduplication
  by class ID, method ID, and bytecode location.

This is a narrow correctness baseline, not a finished debugger. `out/kodap --dap`
supports initialize, nob/Gradle/prebuilt-jar launch, attach, multiple source breakpoints,
named threads, full paged call stacks, stepping, continue, and shutdown. DAP
breakpoint sets are independent per file; unchanged lines retain their IDs and
pending JVM requests. Stops report the logical IDs that caused them.
Read-only local scopes and lazy object/array expansion are supported; expression
evaluation, Kotlin SMAP/inline mapping, coroutines,
conditional/hit-count/log breakpoints, class unloading/redefinition,
and additional event kinds are not implemented. Line matching is exact and uses
JVM line tables directly. Unsupported requests fail explicitly.

Stack frames have real class/method names and stable IDs while paused. Resuming
invalidates those IDs. Source indexing includes caller files without breakpoints;
native frames, missing source and missing line information are labelled without
inventing a local jump target. Nob/Gradle metadata supplies source roots;
custom launch/attach configurations can provide a `sourceRoots` array. Ambiguous
or unreadable local sources are not guessed. Gradle runs the actual selected
JavaExec/Test task with target-only JDWP; nob launches resolved classes directly.
See [ROADMAP.md](ROADMAP.md) for remaining work.

## Variable inspection

The dap-ui scopes pane shows live JVM locals for the selected frame. Expand an
object to read its instance fields, including inherited fields. Primitives,
strings, nulls and arrays are supported. Values/handles refresh on every stop;
references from before a resume are rejected rather than reused.

Inspection never invokes application getters, `toString`, or expression code.
Computed properties without backing fields are not evaluated. Types/fields are
currently JVM-level, not a Kotlin-specific property or collection presentation.
Missing local-variable debug information, native frames and unreadable JVM slots
are explicitly labelled. A valid frame with no live locals can still be empty.

Default expansion pages contain up to 100 children plus a next-page entry;
explicit page requests support up to 1000 children. String previews are capped
at 4096 UTF-8 bytes and labelled when truncated. Editing, REPL/watch expression
evaluation and arbitrary method invocation are not supported.

## Experimental native recording

A separate C3 JVMTI agent can record Kotlin source positions, call stacks, and
primitive locals without breakpoints. This is the first time-travel feasibility
slice, not yet backward/forward DAP navigation or historical expression evaluation.
An optional private control channel supports cooperative pause/resume and live
stepping of the initial JVM thread. The normal JDWP debugger is unchanged.

See [native recorder build, limits, and next slices](src/recorder/README.md).

Captured primitive state can be inspected after the JVM exits:

```sh
out/kodap --history out/example-trace.jsonl 12
```

The C3 reader owns historical snapshots and supports cursor navigation internally;
this CLI prints the selected position as JSON. It does not resume a JVM or load
application code. See [history reader, recovery, handles, and limits](src/client/HISTORY.md).

## Tests

```sh
c3c build
c3c test
```

All tests use C3's native test framework; Python and Java source fixtures are not
required. Integration tests require `kotlinc` and `java` on PATH, and a built
`out/kodap`. The sample's snapshotted nob bootstraps itself on the first run.

- `test/dap_test.c3`: DAP framing and end-to-end Kotlin/nob launch, breakpoint,
  stack location, step, and continue for a top-level function, an object method,
  and a custom `@file:JvmName` facade, without explicit class/source launch options.
- `test/class_index_test.c3`: compiled source/line mapping, package matching, and
  rejection of truncated classfiles.
- `test/recorder_test.c3`: native C3 agent loading, breakpoint-free execution
  histories, recursive/caller locals, capture limits, Unicode/primitive fidelity,
  rejected options, and protection of existing output files.
- `test/recorder_control_test.c3`: real-JVM private control, pause/live-step/resume,
  fragmented requests, descriptor validation, disconnect/timeout recovery, and
  responsive detach during shutdown, with checked JNI and JVM signal checks.
- `test/history_test.c3`: owned historical snapshots, cursor movement and stale
  handles, strict bounded trace validation, explicit crash-prefix recovery,
  live/past isolation, and offline CLI inspection after target exit.
- `test/breakpoints_test.c3`: stable logical IDs, per-file replacement/clearing,
  duplicates, stale events, verification changes, rejected updates, and repeated
  multi-file JVM sessions with breakpoint edits while stopped.
- `test/stack_test.c3`: recursive/multi-file stacks, paging and total counts,
  stop-scoped frame IDs, stale-frame rejection, named threads and native frames,
  missing debug information, and source lookup without breakpoints.
- `test/nob_launch_test.c3`: launch metadata validation and repeated direct-classpath
  launches with explicit main, runtime/compile-only local modules, Kotlin stdlib,
  resources, spaces in paths/arguments, and unchanged classfile/jar timestamps.
- `test/variables_test.c3`: primitive decoding, local scope ranges, stale references,
  inherited fields, cycles, nulls, strings, array paging and side-effecting
  getter/`toString` fixtures that must remain unexecuted during inspection.
- `test/test_launch_test.c3`: real JUnit method versus file debug selection,
  breakpoints/locals in tests, and rejection of missing or classpath-wide selectors.
- `test/gradle_test.c3`: Gradle app/dependency breakpoints, exact method/file test
  selection, actual task settings, exit status, target process cleanup and JDK
  environment isolation. These require Gradle and a compatible JDK; the fixture
  helper reuses installed/cached Gradle 9.5 and an available JDK 21 on macOS.
- `test/wire_test.c3`: golden big-endian bytes and local mock-JVM tests for
  fragmented/coalesced packets, pending breakpoints, four-byte JVM IDs, invalid
  handshakes, truncated packets, invalid lengths/ID sizes, and unexpected reply IDs.
  Mock servers listen on ephemeral loopback ports; subprocess and read deadlines
  keep transport failures from hanging the suite.
- `test/kotlin_attach_test.c3`: compiles the Kotlin sample directly with `kotlinc`
  and repeats six short-lived JVM CLI attach runs, covering startup and late-loaded
  classes independently of nob and DAP. Generated jars stay under `out/`.

No compiled test fixtures are checked in.

With nvim-dap, nvim-dap-ui and nvim-nio already installed under Neovim's Lazy
directory, an optional real-client/UI regression test is available:

```sh
nvim --headless -u NONE -l test/neovim_test.lua
```

The intent/profile controller also has plugin-free Neovim tests:

```sh
nvim --headless -u NONE -l test/debug_intent_test.lua
```

Test-source discovery has a separate test (requires the Kotlin Tree-sitter parser):

```sh
nvim --headless -u NONE -l test/test_discovery_test.lua
```

Real Gradle shortcut/discovery coverage:

```sh
nvim --headless -u NONE -l test/gradle_neovim_test.lua
```

## Resources
- https://docs.oracle.com/en/java/javase/21/docs/specs/jdwp/jdwp-spec.html
- https://docs.oracle.com/en/java/javase/21/docs/specs/jdwp/jdwp-protocol.html
- https://learning.oreilly.com/library/view/the-java-r-virtual/9780133922745/ch04.html#ch04lev1sec1

