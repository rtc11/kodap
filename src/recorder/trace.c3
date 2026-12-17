module kodap::recorder;

import libc;

extern fn int open_file(char* path, int flags, ...) @cname("open");

fn bool open_trace(char* path)
{
    // O_EXCL both protects existing user files and refuses symlink targets.
    // Mode 0600 applies at creation, not in a racy chmod after writing secrets.
    int descriptor = open_file(path, libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL, (uint)0o600);
    if (descriptor < 0)
    {
        (void)libc::fprintf(libc::stderr(), "kodap recorder: cannot create new recording file\n");
        return false;
    }
    // POSIX F_SETFD / FD_CLOEXEC: application subprocesses must not inherit
    // this recording's file descriptor.
    if (libc::fcntl(descriptor, 2, 1) < 0) { (void)libc::close(descriptor); return false; }
    trace = libc::fdopen(descriptor, "w");
    if (!trace) { (void)libc::close(descriptor); return false; }
    (void)libc::fputs("{\"kind\":\"header\",\"format\":\"kodap-native-trace\",\"version\":1,\"scope\":\"initial-thread\",\"capture\":\"primitive-locals\",\"include\":", trace);
    json_text(trace, options.include);
    (void)libc::fprintf(trace, ",\"maxEvents\":%llu,\"maxBytes\":%llu,\"maxFrames\":%d,\"maxLocals\":%d}\n",
        (CULongLong)options.max_events, (CULongLong)options.max_bytes, MAX_FRAMES, MAX_LOCALS);
    if (libc::fflush(trace) != 0) return false;
    trace_bytes = (usz)libc::ftell(trace);
    return true;
}

// JVMTI strings use JNI modified UTF-8. Emitting UTF-16 escapes preserves its
// surrogate pairs and non-ASCII identifiers without producing invalid UTF-8
// JSON. Plain ASCII and JSON control characters are handled separately.
fn void json_text(libc::CFile output, char* text)
{
    if (!text) { (void)libc::fputs("null", output); return; }
    (void)libc::fputc('"', output);
    for (char* byte = text; *byte; byte++)
    {
        uint code = *byte;
        if (code == '"' || code == '\\')
        {
            (void)libc::fputc('\\', output);
            (void)libc::fputc((int)code, output);
        }
        else if (code < 32) { (void)libc::fprintf(output, "\\u%04x", code); }
        else if (code < 128) { (void)libc::fputc((int)code, output); }
        else
        {
            if ((code & 0xe0) == 0xc0 && byte[1])
            {
                code = (code & 0x1f) << 6 | (byte[1] & 0x3f);
                byte++;
            }
            else if ((code & 0xf0) == 0xe0 && byte[1] && byte[2])
            {
                code = (code & 0x0f) << 12 | (byte[1] & 0x3f) << 6 | (byte[2] & 0x3f);
                byte += 2;
            }
            else { code = 0xfffd; }
            (void)libc::fprintf(output, "\\u%04x", code);
        }
    }
    (void)libc::fputc('"', output);
}
