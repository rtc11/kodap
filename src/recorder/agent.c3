module kodap::recorder;

import libc;

const MAX_METHODS = 16384;
const MAX_FRAMES = 32;
const MAX_LOCALS = 128;
const MAX_EVENT_BYTES = 65536;
const MAX_TRACE_BYTES = 16 * 1024 * 1024;
const MAX_METADATA_BYTES = 16 * 1024 * 1024;

struct MethodInfo
{
    MethodInfo* next;
    void* id;
    bool included;
    char* class_name;
    char* name;
    char* descriptor;
    char* source;
    LineEntry* lines;
    int line_count;
    int line_error;
    LocalEntry* locals;
    int local_count;
    int local_error;
}

RecordingOptions options;
libc::CFile trace;
void* monitor;
bool active;
bool finished;
ulong event_count;
usz trace_bytes;
MethodInfo*[4096] methods;
usz method_count;
usz metadata_bytes;
int included_depth;
void* last_method;
long last_location = -1;
int last_line = -1;

// Only the initial JVM thread receives execution events. VMDeath can run on a
// different thread, so it shares the same JVMTI raw monitor as the recorder.
fn bool lock()
{
    MonitorFn call = (MonitorFn)tooling.functions[32];
    return call(tooling, monitor) == 0;
}

fn void unlock()
{
    MonitorFn call = (MonitorFn)tooling.functions[33];
    (void)call(tooling, monitor);
}

fn void finish(char* reason, int error = 0)
{
    if (finished || !trace) return;
    active = false;
    finished = true;
    (void)libc::fprintf(trace, "{\"kind\":\"end\",\"events\":%llu,\"reason\":\"%s\",\"error\":%d}\n",
        (CULongLong)event_count, reason, error);
    if (libc::fflush(trace) != 0 || libc::ferror(trace))
    {
        (void)libc::fprintf(libc::stderr(), "kodap recorder: recording output failed\n");
    }
    control_end(reason);
    MonitorFn wake = (MonitorFn)tooling.functions[36]; // RawMonitorNotifyAll
    (void)wake(tooling, monitor);
}

fn bool charge_metadata(usz bytes)
{
    if (bytes > MAX_METADATA_BYTES - metadata_bytes) { finish("metadata_limit"); return false; }
    metadata_bytes += bytes;
    return true;
}

fn bool metadata_text(char* text)
{
    if (!text) return true;
    usz length = libc::strlen((ZString)text);
    if (length > 4096) { finish("metadata_limit"); return false; }
    return charge_metadata(length + 1);
}

fn MethodInfo* method_info(NativeEnv* jni, void* id)
{
    usz bucket = ((uptr)id >> 3) % methods.len;
    for (MethodInfo* info = methods[bucket]; info; info = info.next)
    {
        if (info.id == id) return info;
    }
    if (method_count >= MAX_METHODS) { finish("metadata_limit"); return null; }
    if (!charge_metadata(MethodInfo::size)) return null;
    MethodInfo* info = (MethodInfo*)libc::calloc(1, MethodInfo::size);
    if (!info) { finish("allocation_failed"); return null; }
    info.id = id;
    info.next = methods[bucket];
    methods[bucket] = info;
    method_count++;

    MethodClassFn declaring = (MethodClassFn)tooling.functions[64];
    ClassSignatureFn signature = (ClassSignatureFn)tooling.functions[47];
    MethodNameFn name = (MethodNameFn)tooling.functions[63];
    SourceNameFn source = (SourceNameFn)tooling.functions[49];
    void* klass;
    int error = declaring(tooling, id, &klass);
    if (error) { finish("jvmti_error", error); return null; }
    defer delete_local(jni, klass);
    error = signature(tooling, klass, &info.class_name, null);
    if (error) { finish("jvmti_error", error); return null; }
    if (!metadata_text(info.class_name)) return null;
    info.included = info.class_name[0] == 'L'
        && libc::strncmp(info.class_name + 1, options.include, options.include_length) == 0;
    // Keep a negative lookup cache, but don't gather locals for excluded code.
    error = name(tooling, id, &info.name, &info.descriptor, null);
    if (error) { finish("jvmti_error", error); return null; }
    error = source(tooling, klass, &info.source);
    if (error && error != 101) { finish("jvmti_error", error); return null; }
    if (!metadata_text(info.name) || !metadata_text(info.descriptor) || !metadata_text(info.source))
    { return null; }
    LineTableFn lines = (LineTableFn)tooling.functions[69];
    info.line_error = lines(tooling, id, &info.line_count, &info.lines);
    if (info.line_error && info.line_error != 101 && info.line_error != 104)
    { finish("jvmti_error", info.line_error); return null; }
    if (!charge_metadata((usz)info.line_count * LineEntry::size)) return null;
    if (info.included)
    {
        LocalTableFn locals = (LocalTableFn)tooling.functions[71];
        info.local_error = locals(tooling, id, &info.local_count, &info.locals);
        if (info.local_error && info.local_error != 101 && info.local_error != 104)
        { finish("jvmti_error", info.local_error); return null; }
        if (!charge_metadata((usz)info.local_count * LocalEntry::size)) return null;
        for (int i = 0; i < info.local_count; i++)
        {
            if (!metadata_text(info.locals[i].name) || !metadata_text(info.locals[i].signature)
                || !metadata_text(info.locals[i].generic)) return null;
        }
    }
    return info;
}

fn int source_line(MethodInfo* method, long location)
{
    int result = -1;
    long closest = -1;
    for (int i = 0; i < method.line_count; i++)
    {
        LineEntry entry = method.lines[i];
        if (entry.location <= location && entry.location > closest)
        { result = entry.line; closest = entry.location; }
    }
    return result;
}

fn void write_locals(libc::CFile output, void* thread, int depth, MethodInfo* method, long location)
{
    bool comma;
    int count;
    (void)libc::fputc('[', output);
    for (int i = 0; i < method.local_count; i++)
    {
        LocalEntry local = method.locals[i];
        if (location < local.location || location - local.location >= local.length) continue;
        if (count++ == MAX_LOCALS) break;
        if (comma) (void)libc::fputc(',', output);
        comma = true;
        (void)libc::fputs("{\"name\":", output); json_text(output, local.name);
        (void)libc::fputs(",\"type\":", output); json_text(output, local.signature);
        (void)libc::fprintf(output, ",\"slot\":%d", local.slot);
        char[64] value;
        int error;
        switch (*local.signature)
        {
            case 'Z': case 'B': case 'C': case 'S': case 'I':
                LocalIntFn call = (LocalIntFn)tooling.functions[21];
                int integer;
                error = call(tooling, thread, depth, local.slot, &integer);
                (void)libc::snprintf(&value, value.len, "%d", integer);
            case 'J':
                LocalLongFn call = (LocalLongFn)tooling.functions[22];
                long integer;
                error = call(tooling, thread, depth, local.slot, &integer);
                (void)libc::snprintf(&value, value.len, "%lld", (CLongLong)integer);
            case 'F':
                LocalFloatFn call = (LocalFloatFn)tooling.functions[23];
                float real;
                error = call(tooling, thread, depth, local.slot, &real);
                (void)libc::snprintf(&value, value.len, "%.9g", (double)real);
            case 'D':
                LocalDoubleFn call = (LocalDoubleFn)tooling.functions[24];
                double real;
                error = call(tooling, thread, depth, local.slot, &real);
                (void)libc::snprintf(&value, value.len, "%.17g", real);
            default:
                (void)libc::fputs(",\"unavailable\":\"reference capture not implemented\"}", output);
                continue;
        }
        if (error) { (void)libc::fprintf(output, ",\"unavailable\":\"JVM local unavailable\",\"error\":%d}", error); }
        else
        {
            (void)libc::fputs(",\"value\":", output); json_text(output, &value);
            (void)libc::fputc('}', output);
        }
    }
    (void)libc::fputc(']', output);
    (void)libc::fprintf(output, ",\"localsTruncated\":%s", count > MAX_LOCALS ? "true" : "false");
}

fn void record_position(NativeEnv* jni, void* thread, MethodInfo* method, long location, bool force = false)
{
    int line = source_line(method, location);
    bool changed = force || last_method != method.id || line != last_line || location <= last_location;
    last_method = method.id;
    last_line = line;
    last_location = location;
    if (!changed) return;
    if (event_count == options.max_events) { finish("event_limit"); return; }

    StackTraceFn stack = (StackTraceFn)tooling.functions[103];
    FrameCountFn frames = (FrameCountFn)tooling.functions[15];
    StackEntry[MAX_FRAMES] entries;
    int count;
    int total;
    int error = stack(tooling, thread, 0, MAX_FRAMES, &entries[0], &count);
    if (!error) error = frames(tooling, thread, &total);
    if (error) { finish("jvmti_error", error); return; }

    // Stage each complete JSON record before committing it. A size limit cannot
    // leave half an event pretending to be a valid historical snapshot.
    char[MAX_EVENT_BYTES] buffer;
    libc::CFile output = libc::fmemopen(&buffer, buffer.len, "w");
    if (!output) { finish("allocation_failed"); return; }
    defer (void)libc::fclose(output);
    (void)libc::fprintf(output, "{\"kind\":\"step\",\"sequence\":%llu,\"thread\":1,\"totalFrames\":%d,\"frames\":[",
        (CULongLong)(event_count + 1), total);
    for (int i = 0; i < count; i++)
    {
        MethodInfo* info = method_info(jni, entries[i].method);
        if (!info || !active) return;
        if (i) (void)libc::fputc(',', output);
        (void)libc::fputs("{\"class\":", output); json_text(output, info.class_name);
        (void)libc::fputs(",\"method\":", output); json_text(output, info.name);
        (void)libc::fputs(",\"descriptor\":", output); json_text(output, info.descriptor);
        (void)libc::fputs(",\"source\":", output); json_text(output, info.source);
        (void)libc::fprintf(output, ",\"location\":%lld,\"line\":%d,\"lineError\":%d,\"localsError\":%d,\"locals\":",
            (CLongLong)entries[i].location, source_line(info, entries[i].location), info.line_error, info.local_error);
        write_locals(output, thread, i, info, entries[i].location);
        (void)libc::fprintf(output, ",\"included\":%s}", info.included ? "true" : "false");
    }
    (void)libc::fputs("]}\n", output);
    if (libc::fflush(output) != 0 || libc::ferror(output)) { finish("event_size_limit"); return; }
    libc::SeekIndex size = libc::ftell(output);
    if (size < 0 || (usz)size >= buffer.len) { finish("event_size_limit"); return; }
    // Reserve room for the terminal record within the advertised byte budget.
    if (trace_bytes + (usz)size + 256 > options.max_bytes) { finish("byte_limit"); return; }
    if (libc::fwrite(&buffer, 1, (usz)size, trace) != (usz)size || libc::fflush(trace) != 0)
    { finish("output_error"); return; }
    trace_bytes += (usz)size;
    event_count++;
    control_at_position();
}

fn void on_step(NativeEnv* env, NativeEnv* jni, void* thread, void* method, long location)
{
    if (!lock()) return;
    defer unlock();
    if (!active) { (void)notify(60, false, thread); return; }
    MethodInfo* info = method_info(jni, method);
    if (info && info.included && active) record_position(jni, thread, info, location);
}

fn void on_entry(NativeEnv* env, NativeEnv* jni, void* thread, void* method)
{
    if (!lock()) return;
    defer unlock();
    if (!active)
    {
        (void)notify(60, false, thread);
        (void)notify(65, false, thread);
        (void)notify(66, false, thread);
        return;
    }
    MethodInfo* info = method_info(jni, method);
    if (!info || !info.included || !active) return;
    included_depth++;
    StackTraceFn stack = (StackTraceFn)tooling.functions[103];
    StackEntry entry;
    int count;
    int error = stack(tooling, thread, 0, 1, &entry, &count);
    if (error || count != 1) { finish("jvmti_error", error); return; }
    // SingleStep precedes MethodEntry in the co-located event order. Record
    // entry explicitly, since enabling stepping here can miss its first opcode.
    record_position(jni, thread, info, entry.location, force: true);
    if (active && included_depth == 1)
    {
        error = notify(60, true, thread);
        if (error) finish("jvmti_error", error);
    }
}

fn void on_exit(NativeEnv* env, NativeEnv* jni, void* thread, void* method, char exceptional, JavaValue value)
{
    if (!lock()) return;
    defer unlock();
    if (!active) return;
    MethodInfo* info = method_info(jni, method);
    if (!info || !info.included) return;
    if (included_depth > 0) included_depth--;
    last_method = null;
    if (!included_depth)
    {
        int error = notify(60, false, thread);
        if (error) finish("jvmti_error", error);
    }
}

fn void on_init(NativeEnv* env, NativeEnv* jni, void* thread)
{
    if (!lock()) return;
    defer unlock();
    if (!active) return;
    int error = notify(65, true, thread);
    if (!error) error = notify(66, true, thread);
    if (error) finish("jvmti_error", error);
    if (active) control_ready();
}

fn void on_death(NativeEnv* env, NativeEnv* jni)
{
    if (!lock()) return;
    defer unlock();
    finish("vm_exit");
}

fn void release_metadata()
{
    foreach (&head : methods)
    {
        while (*head)
        {
            MethodInfo* info = *head;
            *head = info.next;
            deallocate(info.class_name);
            deallocate(info.name);
            deallocate(info.descriptor);
            deallocate(info.source);
            deallocate(info.lines);
            for (int i = 0; i < info.local_count; i++)
            {
                deallocate(info.locals[i].name);
                deallocate(info.locals[i].signature);
                deallocate(info.locals[i].generic);
            }
            deallocate(info.locals);
            libc::free(info);
        }
    }
}

// C3 callbacks deliberately use libc/JVMTI allocation, not the C3 temporary
// allocator: these functions are entered on JVM-owned native threads.
fn int agent_on_load(NativeEnv* vm, char* text, void* reserved) @export("Agent_OnLoad")
{
    if (!options.parse(text))
    {
        (void)libc::fprintf(libc::stderr(), "kodap recorder: expected output=<new-file>,include=<package/>, optional maxEvents, maxBytes, controlFd, pauseOnStart, controlTimeoutMs\n");
        libc::free(options.storage);
        return -1;
    }
    GetEnvFn get_env = (GetEnvFn)vm.functions[6];
    int error = get_env(vm, &tooling, 0x30010200); // JVMTI 1.2
    if (error || !tooling)
    {
        (void)libc::fprintf(libc::stderr(), "kodap recorder: JVMTI 1.2 unavailable (%d)\n", error);
        return -1;
    }
    AddCapabilitiesFn capabilities = (AddCapabilitiesFn)tooling.functions[141];
    // JVMTI's 128-bit C capability bitfield on the supported little-endian ABIs.
    uint[4] requested;
    requested[0] = 1 << 11 | 1 << 12 | 1 << 14 | 1 << 16 | 1 << 24 | 1 << 25;
    error = capabilities(tooling, &requested);
    if (error)
    {
        (void)libc::fprintf(libc::stderr(), "kodap recorder: required JVMTI capabilities unavailable (%d)\n", error);
        return -1;
    }
    CreateMonitorFn create = (CreateMonitorFn)tooling.functions[30];
    error = create(tooling, "kodap recorder", &monitor);
    if (error)
    {
        (void)libc::fprintf(libc::stderr(), "kodap recorder: cannot create recorder monitor (%d)\n", error);
        return -1;
    }
    if (!control_open())
    {
        (void)libc::fprintf(libc::stderr(), "kodap recorder: invalid inherited control socket\n");
        return -1;
    }
    if (!open_trace(options.output)) { control_close(); return -1; }
    void*[39] callbacks;
    callbacks[0] = (void*)&on_init;
    callbacks[1] = (void*)&on_death;
    callbacks[10] = (void*)&on_step;
    callbacks[15] = (void*)&on_entry;
    callbacks[16] = (void*)&on_exit;
    SetCallbacksFn set_callbacks = (SetCallbacksFn)tooling.functions[121];
    error = set_callbacks(tooling, &callbacks, (int)(callbacks.len * uptr::size));
    active = true;
    if (!error) error = notify(50, true);
    if (!error) error = notify(51, true);
    if (error) { finish("jvmti_error", error); return -1; }
    return 0;
}

fn void agent_on_unload(NativeEnv* vm) @export("Agent_OnUnload")
{
    control_close();
    if (trace) { (void)libc::fclose(trace); trace = null; }
    release_metadata();
    if (monitor)
    {
        MonitorFn destroy = (MonitorFn)tooling.functions[31];
        (void)destroy(tooling, monitor);
    }
    libc::free(options.storage);
}
