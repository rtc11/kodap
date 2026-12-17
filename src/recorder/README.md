# Native recorder: feasibility slice

This is the first slice of Kodap's C3 time-travel backend, not yet a DAP
time-travel debugger. It records source positions, stack frames, and primitive
locals from a real JVM **without installing any debugger breakpoints**.

All recorder code and JNI/JVMTI bindings are C3. No Java agent, ASM, modified JVM,
JDI, or JDWP connection is required. A private inherited-socket channel supports
cooperative pause/resume and live stepping of the initial JVM thread; see
[control protocol and limitations](CONTROL.md). The existing JDWP debugger is
unchanged.

## Build and try

From the repository root:

```sh
c3c build recorder
kotlinc test/fixtures/recording/Recording.kt -include-runtime -d out/recording-fixture.jar
java "-agentpath:$PWD/out/kodap-recorder.dylib=output=$PWD/out/example-trace.jsonl,include=recording/,maxEvents=10000" \
  -jar out/recording-fixture.jar
```

On Linux the library extension is `.so`. Native Linux support is not yet
validated. The current supported ABI is little-endian 64-bit macOS/Linux; other
targets fail at compile time. macOS/JDK combinations are checked with real JVM
runs, not just ABI compilation.

The recorder target uses `/usr/bin/ld` directly. This avoids the current C3/LLVM
20 bundled Mach-O linker's inability to read newer macOS SDK TAPI files; C3's
dynamic-library path currently ignores `linker: cc`.

Automatic C3 backtrace signal handlers are disabled for the recorder target;
the JVM must retain ownership of its signal handlers.

The output file **must not exist**. Its initial permissions are `0600`; the
recorder refuses to overwrite an existing file or follow an existing symlink.
Recordings contain application data. Do not commit or share them casually.

Options:

| Option | Meaning |
| --- | --- |
| `output` | Required new output file; commas in paths are unsupported |
| `include` | Required JVM package prefix, e.g. `com/example/`; ends in `/` |
| `maxEvents` | Optional limit, 1–1,000,000; default 10,000 |
| `maxBytes` | Optional limit, 1,024–16,777,216; default 16 MiB |
| `controlFd` | Optional inherited connected Unix-stream descriptor, greater than 2 |
| `pauseOnStart` | Controlled sessions only; `true` (default) or `false` |
| `controlTimeoutMs` | Controlled sessions only; paused lease, 250–300,000 ms, default 30,000 |

Unknown, duplicate, malformed, or missing options fail JVM startup explicitly.
Start another JVM without `-agentpath` for normal execution.

## What is captured

- Only the initial JVM thread, explicitly declared in the trace header.
- Entry into included methods, source-line transitions, and backward bytecode
  branches (so single-line loops are not collapsed away).
- Before-execution bytecode locations: a line's assignment normally becomes
  visible at the next recorded position where that local is in scope.
- Up to 32 stack frames, including callers, with JVM class/method/signature,
  source name, bytecode location, and available line information.
- Up to 128 in-scope locals per included frame. Primitives have JVM descriptors
  and string-encoded values, preserving 64-bit integers, negative zero, and
  nonfinite floating-point values without JSON numeric conversion.
- References explicitly marked unavailable; no getters or application methods
  are invoked to render values.
- Explicit missing debug information, including Kotlin's generated main bridge.
- Correctly escaped JNI modified UTF-8 metadata, including Unicode identifiers.

JVMTI method-entry/exit callbacks discover included calls. Instruction stepping
is enabled on the initial thread only while an included call is active. Events
inside excluded code do not become recorded positions or captured locals, but
the callback/stepping overhead still exists. Excluded frames can appear in stacks.

This is intentionally an expensive correctness prototype. Do not enable it for
production or assume low overhead from package filters. Custom class loading,
class unloading/redefinition, concurrent application-state capture, Kotlin
inline/SMAP mappings, and coroutine reconstruction are not supported.

## Trace format and limits

The experimental, versioned JSON Lines format contains:

1. `header`: format/version, capture scope, package prefix, limits.
2. `step`: increasing sequence number and captured frame/local state.
3. `end`: committed event count, terminal reason, and optional JVM error code.

Each event is staged in a bounded 64 KiB memory buffer before being written.
The trace is capped at 16 MiB including reserved footer space. Cached metadata
has a separate 16 MiB accounting limit and 16,384-method limit (a JVM metadata
query can temporarily allocate its result before it is charged). If a budget
is exhausted, recording ends explicitly; the
application continues. An `event_limit` or other limit is not a successful
whole-execution recording. Output errors are reported on stderr. A missing
footer means the recording is incomplete (e.g. process crash).

Every committed event is flushed. This supports inspecting a committed prefix
after a crash, but is not a power-loss durability guarantee. No reader should
assume untrusted/truncated traces are valid merely because they contain JSON.

## Tests and next slices

The C3 [historical-state reader](../client/HISTORY.md) can now inspect recorded
primitive state after target exit with `out/kodap --history <file> [sequence]`.
It also provides owned cursor navigation and position-scoped handles for the
future DAP frontend. It does not resume the JVM or evaluate application code.

```sh
c3c build
c3c test
```

`test/recorder_test.c3` builds the agent and Kotlin fixture, then checks real JVM
recordings: changing locals in loops, caller/recursive frames, large integers,
negative zero, Unicode identifiers, unavailable references, missing metadata,
event limits, package scope, invalid options, and output overwrite protection.
All subprocesses have deadlines.

`test/recorder_control_test.c3` adds real private socket-pair sessions: cooperative
pause/live-step/resume, heartbeats, fragmentation, malformed requests, descriptor
checks, disconnect/timeouts, and responsive detach during shutdown. JVM runs use
`-Xcheck:jni` and reject JNI or signal-handler warnings.

Still to implement:

- Recording-mode breakpoints; private pause/resume/live-step control is implemented.
- Frame activation identities, source/class fingerprints, and indexed/delta history.
- DAP backward/forward stepping, previous breakpoint hits, reverse continue.
- Historical objects/arrays and expression evaluation.
- Build-tool launch integration, post-exit inspection, and performance work.

Do not advertise DAP `supportsStepBack` until both `stepBack` and
`reverseContinue` are implemented and tested.
