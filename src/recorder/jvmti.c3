module kodap::recorder;

import std::core::env;

$assert uptr::size == 8 && int::size == 4 && long::size == 8;
$assert !env::BIG_ENDIAN && (env::DARWIN || env::LINUX);

// Small, deliberately explicit JNI/JVMTI C ABI binding. JVMTI function numbers
// are specified, one-based table positions (including reserved entries). JNI
// GetEnv is slot 6 of JavaVM's invocation table; these are not HotSpot internals.
// Initial supported targets are little-endian 64-bit macOS and Linux.
struct NativeEnv
{
    void** functions;
}

struct LineEntry
{
    long location;
    int line;
}

struct LocalEntry
{
    long location;
    int length;
    char* name;
    char* signature;
    char* generic;
    int slot;
}

struct StackEntry
{
    void* method;
    long location;
}

union JavaValue
{
    long integer;
    double real;
    void* object;
}

alias GetEnvFn = fn int(NativeEnv*, NativeEnv**, int);
alias SetEventsFn = fn int(NativeEnv*, int, int, void*, ...);
alias AddCapabilitiesFn = fn int(NativeEnv*, uint[4]*);
alias SetCallbacksFn = fn int(NativeEnv*, void*[39]*, int);
alias DeallocateFn = fn int(NativeEnv*, void*);
alias MethodClassFn = fn int(NativeEnv*, void*, void**);
alias ClassSignatureFn = fn int(NativeEnv*, void*, char**, char**);
alias SourceNameFn = fn int(NativeEnv*, void*, char**);
alias MethodNameFn = fn int(NativeEnv*, void*, char**, char**, char**);
alias LineTableFn = fn int(NativeEnv*, void*, int*, LineEntry**);
alias LocalTableFn = fn int(NativeEnv*, void*, int*, LocalEntry**);
alias StackTraceFn = fn int(NativeEnv*, void*, int, int, StackEntry*, int*);
alias FrameCountFn = fn int(NativeEnv*, void*, int*);
alias LocalIntFn = fn int(NativeEnv*, void*, int, int, int*);
alias LocalLongFn = fn int(NativeEnv*, void*, int, int, long*);
alias LocalFloatFn = fn int(NativeEnv*, void*, int, int, float*);
alias LocalDoubleFn = fn int(NativeEnv*, void*, int, int, double*);
alias DeleteRefFn = fn void(NativeEnv*, void*);
alias CreateMonitorFn = fn int(NativeEnv*, char*, void**);
alias MonitorFn = fn int(NativeEnv*, void*);
alias WaitMonitorFn = fn int(NativeEnv*, void*, long);

NativeEnv* tooling;

fn int notify(int event, bool enabled, void* thread = null)
{
    SetEventsFn call = (SetEventsFn)tooling.functions[1];
    return call(tooling, enabled ? 1 : 0, event, thread);
}

fn void deallocate(void* pointer)
{
    if (!pointer) return;
    DeallocateFn call = (DeallocateFn)tooling.functions[46];
    (void)call(tooling, pointer);
}

fn void delete_local(NativeEnv* jni, void* object)
{
    if (!object) return;
    DeleteRefFn call = (DeleteRefFn)jni.functions[23];
    call(jni, object);
}
