# Native recorder control protocol, version 1

The native C3 agent has an optional private control channel for direct JVM
launches. This completes the pause/resume feasibility slice; it is **not** DAP
history navigation, JVM replay, a public attach server, or build-tool integration.

## Transport and launch

The launcher creates an `AF_UNIX` / `SOCK_STREAM` socket pair. It:

1. Sets close-on-exec on its own endpoint.
2. Allows the agent endpoint to be inherited by the directly launched JVM.
3. Passes that endpoint's numeric descriptor as `controlFd`.
4. Closes its copy of the agent endpoint immediately after spawning.

The agent verifies that the descriptor is an already-connected Unix stream,
rejecting files, pipes, TCP sockets, and datagrams. It sets close-on-exec and
nonblocking mode on its endpoint. There is no listener, network port, socket
pathname, shared secret, or filesystem rendezvous. Possession of the inherited
endpoint is the capability to control this session. The launcher must manage
inheritance carefully and must not leak the endpoint to unrelated processes.

Example agent options (descriptor chosen by the launcher, not a fixed `3`):

```text
output=/private/path/new-trace.jsonl,include=example/,controlFd=3,pauseOnStart=true,controlTimeoutMs=30000
```

| Option | Default | Meaning |
| --- | --- | --- |
| `controlFd` | Disabled | Inherited connected Unix-stream descriptor, greater than 2 |
| `pauseOnStart` | `true` | Pause at first included recorded position |
| `controlTimeoutMs` | `30000` | Paused lease; 250–300,000 ms |

The last two options require `controlFd`. Duplicate, malformed, or unsupported
values fail startup. An invalid descriptor is rejected before creating a trace.
Without `controlFd`, recording behavior is unchanged.

This inherited-descriptor transport is for direct child JVMs. A JVM launched by
an already-running Gradle daemon cannot inherit this descriptor from Kodap;
build-tool integration needs a separate private rendezvous/broker transport.

## Framing

Commands are ASCII lines, at most **64 bytes before LF**:

```text
1 status\n
2 step\n
3 continue\n
4 pause\n
5 detach\n
```

The grammar is a strictly increasing positive decimal request ID (1–2,147,483,647),
one space, command, LF. IDs do not wrap and are not reused. Partial and coalesced
commands are supported. Requests are processed in stream order, with bounded
work at each recorded position. There is no arbitrary expression or method-call
execution in this protocol.

Responses and notifications are bounded JSON Lines. Replies carry request IDs;
notifications have no ID. `sequence` is the latest committed trace `step`
sequence, not a live JDWP object/frame ID.

At VM initialization:

```json
{"kind":"ready","version":1,"scope":"initial-thread"}
```

When paused:

```json
{"kind":"stopped","sequence":1,"reason":"entry"}
```

Reply example:

```json
{"kind":"reply","id":1,"success":true,"state":"paused","sequence":1,"error":null}
```

Terminal notification, when the channel remains writable:

```json
{"kind":"end","sequence":47,"reason":"vm_exit"}
```

## Commands

| Command | Behavior |
| --- | --- |
| `status` | Report state and sequence; renew a paused lease |
| `pause` | Request cooperative pause at a recorded position; already-paused is a no-op |
| `continue` | Release a paused initial thread and keep recording |
| `step` | Release a paused initial thread; pause at next recorded position |
| `detach` | Stop recording, release the initial thread, close channel; do not kill application |

`continue` / `step` when not paused return `success:false`. Unknown commands also
return an error without executing application code. A successful resume/step
reply reports `state:"running"`; a later `stopped` notification confirms the
next stop. Reasons are `entry`, `step`, or `pause`.

Only the **initial JVM thread** is controlled. Other application threads are not
suspended. These pauses are not coherent multithreaded heap snapshots. A position
can have missing source information (for example Kotlin's generated main bridge),
so `step` means next recorded position, not necessarily another visible line.

Commands are polled at included recorded positions. `pause` is cooperative: it
cannot interrupt a blocked native call or arbitrary excluded code. A queued pause
is acknowledged when the recorder can process it, then confirmed by `stopped`.

## Leases, failures, and shutdown

**Disconnect, control I/O failure, malformed/oversized requests, or lease expiry
stop recording and release the paused thread. The application can then continue
performing external effects.** This fail-open policy avoids leaving an orphaned
application blocked forever inside a tooling callback.

Valid complete requests renew a paused lease. Incomplete fragments do not. A
controller doing long inspection must send `status` periodically. Running
execution has no idle lease: unresponsive native/excluded code may not process
commands until another included position is reached.

The trace footer records terminal reasons such as `controller_detached`,
`control_disconnect`, `control_timeout`, `control_protocol_error`, or
`control_io_error`. A failed channel cannot reliably deliver an `end` notification;
the trace's committed footer is the explanation where writing succeeds.
Trace budget exhaustion also releases control and sends an end notification.

The paused loop uses JVMTI `RawMonitorWait` to release/reacquire the recorder lock
on a 10 ms tick. Some HotSpot shutdown paths wait for outstanding event callbacks
before delivering `VMDeath`. If another thread calls `System.exit` while paused,
the controller must remain responsive and be able to resume/detach; it must not
wait exclusively for an end notification. The finite paused lease also bounds
an unattended callback wait. This is a cooperative prototype, not full VM-wide
debugger suspension.

The recorder target disables C3's automatic backtrace signal handlers. The JVM
owns signals such as `SIGSEGV`; replacing them can break normal JVM execution.
Socket-local `SO_NOSIGPIPE` (macOS) or `MSG_NOSIGNAL` (Linux) prevents broken-channel
writes from killing the process without changing global signal dispositions.

## Validation

```sh
c3c build
c3c test --test-filter recorder
```

`test/recorder_control_test.c3` is a C3 launcher/controller using real socket pairs
and real Kotlin JVMs with `-Xcheck:jni`. It checks initial pause, stable trace
while paused, fragmented/coalesced requests, live steps, queued pause, state
errors, detach, capture limits, EOF, paused lease, malformed/oversized requests,
descriptor validation, and responsive detach during worker-triggered shutdown.
Subprocess and control reads have deadlines. Tests reject JVM signal/JNI warnings.
