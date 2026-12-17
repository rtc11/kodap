# Historical-state reader: owned snapshots and cursor navigation

Kodap can open the experimental native recorder's version-1 JSON Lines files
after the target JVM exits, or explicitly recover a committed prefix while the
target is paused. Reader, model, navigation, handles, and CLI are C3.

This slice is not yet a Neovim/DAP time-travel session. It provides the
historical-state foundation for that frontend without changing the existing
live JDWP debugger or advertising DAP `supportsStepBack` prematurely.

## Inspect a recording

```sh
c3c build
out/kodap --history out/example-trace.jsonl
out/kodap --history out/example-trace.jsonl 12
```

Without a sequence argument, inspection selects the latest captured position.
With an argument, it selects that 1-based position. Output is a JSON object:

- `positionCount`, selected `sequence`, and captured frames/locals.
- `scope: "initial-thread"`, package `include`, and `capture: "primitive-locals"`.
- `readOnly: true` and `sourcesVerified: false`.
- `hasFooter`, `recovered`, terminal `endReason`, and `endError`.
- Source names, bytecode locations, missing metadata, and truncation flags.
- Primitive values as strings, preserving large integers and negative zero.
- Explicit unavailable values, never a fallback to current JVM state.

No JVM, compiler, application classes, source files, getters, `toString`, or
expression code are loaded or executed by inspection. JSON presentation escapes
control characters in recorded text rather than writing them raw to a terminal.
Recordings and command output can contain private application data.

An empty but valid capture opens with `positionCount: 0`, `sequence: 0`, and no
frames. Selecting a nonexistent position fails rather than inventing state.

## Recovery is explicit

```sh
out/kodap --history out/interrupted-trace.jsonl --allow-incomplete
out/kodap --history out/interrupted-trace.jsonl 12 --allow-incomplete
```

Normally a valid committed footer is required. Recovery accepts a valid header
and contiguous, newline-terminated records, ignoring only an **unterminated final
record**. Output labels this with `recovered: true` and `hasFooter: false`.

It does not skip malformed committed records, wrong sequences, invalid UTF-8,
duplicate headers/footers, trailing data after a footer, unsupported formats, or
resource limits. A JSON footer without its terminating LF is also uncommitted.

`hasFooter: true` means a terminal record was validated, not that every possible
application event was captured. For example `event_limit`, `controller_detached`,
and `control_timeout` describe bounded recorded prefixes. Even `vm_exit` covers
only the recorder's stated package/thread scope.

## C3 model

`src/client/history.c3` owns typed positions, fixed-size frame/local arrays, and
copied metadata. Temporary per-record JSON DOMs are discarded after validation.
Strings and arrays retain their original allocator for cleanup. Closing or a
failed load releases partially built state; reopening requires closing first.

Primary operations:

```text
History.load / load_file         Validate and own recording; select latest position
History.current                 Inspect selected immutable snapshot
History.seek(sequence)           Select an existing 1-based position
History.step(-1 / +1)            Previous / next captured position
History.find(locations, dir)     Previous / next matching top-frame class and line
History.make_handle(..., FRAME)  Stable frame ID for this cursor position
History.locals_reference(id)    Locals-scope reference for that frame
History.resolve(id, kind)        Resolve only a current, correctly typed handle
History.snapshot                Fresh JSON presentation, not a mutable stored DOM
History.close                   Release recording; invalidate handles
```

Navigation never resumes the JVM, even when the file is a prefix of a still-live
recording. Continuing that JVM later does not change an already-loaded model.
There is no implicit refresh. This is separate from the native control channel's
live execution position and paused lease; a controller still needs heartbeats.

Moving to another position invalidates frame/scope handles. Re-selecting the same
position preserves them. IDs increase monotonically across close/reopen of the
same `History` object; stale references cannot accidentally become valid in a new
recording. IDs are not persisted identities or JVMTI/JDWP frame/object IDs.
Wrong handle kinds and exhausted ID space fail explicitly.

At a boundary, a failed move/search leaves cursor and handles unchanged. Search
is exclusive of the current position. It accepts JVM class signatures and lines,
not a basename-only guess at local source paths.

`find` is a building block for reverse continue using configured breakpoints.
It is **not** an actual breakpoint-hit log: that requires recorder markers that
have not yet been implemented. Frame activation IDs are also still needed for
correct step-over/out semantics; stack depth alone is not substituted for them.

## Validation and budgets

Treat recordings as untrusted input. The reader enforces:

- At most 16 MiB input, also respecting the header's smaller byte budget.
- Records smaller than 64 KiB, prechecked before JSON parsing.
- UTF-8 and at most 12 levels of JSON nesting.
- Supported version, capture kind, thread scope, header and footer ordering.
- Contiguous sequences and matching footer count; no silent gaps.
- At most 100,000 positions, 32 frames/position, and 128 locals/frame, further
  constrained by smaller declared limits.
- A separate 64 MiB conservative model-allocation accounting budget. Fixed arrays
  avoid allocating minimum-capacity lists for every frame/local scope. This is
  not a whole-process RSS limit: input buffers, temporary JSON DOMs, allocator
  bookkeeping, and transient reallocations also use bounded additional memory.
- Bounded metadata/value strings, JVM descriptors, primitive ranges, and explicit
  value-versus-unavailable representation.
- Strict integer JSON types and range checks before narrowing. General-purpose
  JSON integer getters coerce strings/floats and narrow int128, so they are not
  used directly for schema integers.

JSON object keys not used by this version are ignored, subject to the same
record/depth limits. No authenticity or source-content verification is implied.
Source/class fingerprints, class-loader identities, disk indexes, delta-based
reconstruction, and object graphs remain later work.

## Tests

```sh
c3c build
c3c test --test-filter history
```

`test/history_test.c3` checks ownership beyond parser-pool lifetime, immutable
presentation, backward/forward cursor movement, exact location search, stale and
wrong-kind handles, boundaries, recovery rules, malformed schemas, integer
narrowing attacks, UTF-8/Unicode/control characters, nesting and file budgets,
empty captures, and handle exhaustion.

Real JVM tests inspect a native recording after target exit with no JVM available
on the history CLI's PATH. A live-control test also verifies that historical
cursor movement leaves the target paused at its newer position and does not
append to its recording; resuming the target leaves the owned history unchanged.
