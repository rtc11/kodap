module kodap::recorder;

import libc;
import std::core::env, std::net::os, std::time::clock;

// An inherited, already-connected AF_UNIX stream is a capability: no listening
// address, public port, filesystem rendezvous, token file, or extra JVM thread.
// The launcher must close its copy of the child's endpoint after spawning.
struct RecordingControl
{
    int fd;
    bool paused;
    bool start_pending;
    bool pause_pending;
    bool step_pending;
    uint last_id;
    long deadline_ms;
    char[1024] input;
    usz input_length;
}

RecordingControl control = { .fd = -1 };

fn long control_now_ms() => (long)clock::now() / 1000000;

fn void control_close()
{
    if (control.fd >= 0) (void)libc::close(control.fd);
    control.fd = -1;
    control.paused = false;
}

fn bool control_open()
{
    if (options.control_fd < 0) return true;
    int fd = options.control_fd;
    int descriptor_flags = libc::fcntl(fd, 1); // F_GETFD
    int flags = libc::fcntl(fd, libc::F_GETFL);
    int type;
    os::Socklen_t type_size = int::size;
    char[128] peer;
    os::Socklen_t peer_size = peer.len;
    if (descriptor_flags < 0 || flags < 0
        || os::getsockopt((os::NativeSocket)fd, os::SOL_SOCKET, os::SO_TYPE, &type, &type_size) != 0
        || type != 1 || type_size != int::size
        || os::getpeername((os::NativeSocket)fd, (os::SockAddrPtr)&peer, &peer_size) != 0 || peer_size < 2)
    { return false; }
    uint family = env::DARWIN ? peer[1] : (uint)peer[0] | (uint)peer[1] << 8;
    if (family != 1) return false; // AF_UNIX, not a TCP or datagram control port.
    if (libc::fcntl(fd, 2, descriptor_flags | 1) < 0 // F_SETFD / FD_CLOEXEC
        || libc::fcntl(fd, 4, flags | os::O_NONBLOCK) < 0) return false;
    $if env::DARWIN:
        int enabled = 1;
        if (os::setsockopt((os::NativeSocket)fd, os::SOL_SOCKET, os::SO_NOSIGPIPE, &enabled, int::size) != 0) return false;
    $endif
    control.fd = fd;
    control.start_pending = options.pause_on_start;
    return true;
}

fn bool control_write(char[] bytes)
{
    if (control.fd < 0) return false;
    sz offset;
    int interruptions;
    while (offset < bytes.len)
    {
        int flags;
        $if env::LINUX: flags = os::MSG_NOSIGNAL; $endif
        sz count = libc::send(control.fd, bytes.ptr + offset, (usz)(bytes.len - offset), flags);
        if (count < 0 && libc::errno() == EINTR && interruptions++ < 16) continue;
        if (count <= 0) return false;
        offset += count;
    }
    return true;
}

// Must not recurse into finish() on an end-notification write failure.
fn void control_end(char* reason)
{
    if (control.fd < 0) return;
    char[256] message;
    int size = libc::snprintf(&message, message.len,
        "{\"kind\":\"end\",\"sequence\":%llu,\"reason\":\"%s\"}\n", (CULongLong)event_count, reason);
    if (size > 0 && size < message.len) (void)control_write(message[:size]);
    control_close();
}

fn void control_failure(char* reason)
{
    control_close();
    (void)libc::fprintf(libc::stderr(), "kodap recorder: control channel failed (%s); recording stopped and application released\n", reason);
    finish(reason);
}

fn bool control_send(char[] bytes)
{
    if (control_write(bytes)) return true;
    control_failure("control_io_error");
    return false;
}

fn void control_ready()
{
    if (control.fd >= 0)
    {
        (void)control_send((char[])"{\"kind\":\"ready\",\"version\":1,\"scope\":\"initial-thread\"}\n");
    }
}

fn void control_reply(uint id, bool success = true, char* error = "null")
{
    char[256] message;
    int size = libc::snprintf(&message, message.len,
        "{\"kind\":\"reply\",\"id\":%u,\"success\":%s,\"state\":\"%s\",\"sequence\":%llu,\"error\":%s}\n",
        id, success ? "true" : "false", control.paused ? "paused" : "running", (CULongLong)event_count, error);
    if (size < 0 || size >= message.len) { control_failure("control_protocol_error"); return; }
    (void)control_send(message[:size]);
}

fn void control_command(char[] line)
{
    // Wire grammar: strictly increasing positive decimal ID, one space,
    // command, LF. IDs prevent accidental duplicate execution on this stream.
    uint id;
    usz offset;
    while (offset < line.len && line[offset] >= '0' && line[offset] <= '9')
    {
        if (id > 214748364 || (id == 214748364 && line[offset] > '7'))
        { control_failure("control_protocol_error"); return; }
        id = id * 10 + line[offset++] - '0';
    }
    if (!id || id <= control.last_id || offset == 0 || offset >= line.len || line[offset++] != ' ')
    { control_failure("control_protocol_error"); return; }
    control.last_id = id;
    String command = (String)line[offset..];
    if (control.paused) control.deadline_ms = control_now_ms() + (long)options.control_timeout_ms;
    switch (command)
    {
        case "status": control_reply(id);
        case "pause":
            if (!control.paused) control.pause_pending = true;
            control_reply(id);
        case "continue":
        case "step":
            if (!control.paused) { control_reply(id, false, "\"target is not paused\""); return; }
            control.paused = false;
            control.step_pending = command == "step";
            control.pause_pending = false;
            control_reply(id);
        case "detach":
            control.paused = false;
            control_reply(id);
            if (active) finish("controller_detached");
        default: control_reply(id, false, "\"unknown command\"");
    }
}

fn void control_drain()
{
    // Work per execution position is bounded, even if a controller floods the
    // stream. Partial messages never block a running application thread.
    for (int attempt = 0; attempt < 16 && active && control.fd >= 0; attempt++)
    {
        sz newline = -1;
        for (usz i = 0; i < control.input_length; i++)
        {
            if (control.input[i] == '\n') { newline = (sz)i; break; }
        }
        if (newline >= 0)
        {
            if (newline > 64) { control_failure("control_protocol_error"); return; }
            char[64] line;
            (void)libc::memcpy(&line, &control.input, (usz)newline);
            control.input_length -= (usz)newline + 1;
            (void)libc::memmove(&control.input, &control.input[(usz)newline + 1], control.input_length);
            control_command(line[:newline]);
            continue;
        }
        if (control.input_length > 64) { control_failure("control_protocol_error"); return; }
        sz count = libc::recv(control.fd, &control.input[control.input_length], control.input.len - control.input_length, 0);
        if (count == 0) { control_failure("control_disconnect"); return; }
        if (count < 0)
        {
            libc::Errno error = libc::errno();
            if (error == EAGAIN || error == EWOULDBLOCK) return;
            if (error == EINTR) continue;
            control_failure("control_io_error");
            return;
        }
        control.input_length += (usz)count;
    }
}

fn void control_stop(char* reason)
{
    control.paused = true;
    control.start_pending = false;
    control.pause_pending = false;
    control.step_pending = false;
    control.deadline_ms = control_now_ms() + (long)options.control_timeout_ms;
    char[256] message;
    int size = libc::snprintf(&message, message.len,
        "{\"kind\":\"stopped\",\"sequence\":%llu,\"reason\":\"%s\"}\n", (CULongLong)event_count, reason);
    if (size < 0 || size >= message.len) { control_failure("control_protocol_error"); return; }
    (void)control_send(message[:size]);
}

fn void control_at_position()
{
    if (control.fd < 0) return;
    if (control.start_pending) { control_stop("entry"); }
    else if (control.step_pending) { control_stop("step"); }
    else if (control.pause_pending) { control_stop("pause"); }
    if (!active) return;
    if (!control.paused)
    {
        control_drain();
        if (active && control.pause_pending) control_stop("pause");
    }
    while (active && control.paused && control.fd >= 0)
    {
        control_drain();
        if (!active || !control.paused) return;
        long remaining = control.deadline_ms - control_now_ms();
        if (remaining <= 0) { control_failure("control_timeout"); return; }
        // Release/reacquire the recorder lock while idle. A 10 ms tick avoids
        // needing a Java/native control thread. Some JVM shutdown paths still
        // wait for outstanding event callbacks: resume/detach or the finite
        // paused lease releases this cooperative pause in that case.
        WaitMonitorFn wait = (WaitMonitorFn)tooling.functions[34];
        int error = wait(tooling, monitor, remaining < 10 ? remaining : 10);
        if (error) { finish("jvmti_error", error); return; }
    }
}
