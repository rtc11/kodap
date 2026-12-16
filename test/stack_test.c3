module kodap;

import std::io, std::io::path;
import std::os::process;
import std::collections::object, std::collections::list;

fn int fixture_line(String filename, String marker)
{
    String text = (String)file::load_temp(filename)!!;
    foreach (i, line : text.tsplit("\n")) if (test_contains(line, marker)) return (int)i + 1;
    unreachable("Fixture marker not found");
}

fn void stack_frame_handles_are_stop_scoped() @test
{
    Dap adapter;
    adapter.frames.init(mem);
    defer adapter.frames.free();
    bool failed;
    if (catch adapter.frame_id(7, 42)) failed = true;
    assert(failed);
    adapter.stopped = true;
    int first = adapter.frame_id(7, 42)!!;
    assert(adapter.frame_id(7, 42)!! == first);
    int other_thread = adapter.frame_id(8, 42)!!;
    assert(other_thread != first);
    assert(adapter.frame_handle(first).jvm_id == 42);
    adapter.frames.clear();
    assert(adapter.frame_handle(first) == null);
    assert(adapter.frame_id(7, 42)!! > other_thread);
    adapter.stopped = false;
    assert(adapter.frame_handle(other_thread) == null);
}

fn void stack_line_table_lookup_and_validation() @test
{
    Bytes bytes;
    bytes.tinit();
    bytes.put(0, 8); bytes.put(20, 8); bytes.put(3, 4);
    bytes.put(10, 8); bytes.put(30, 4);
    bytes.put(2, 8); bytes.put(20, 4);
    bytes.put(15, 8); bytes.put(0, 4); // Valid unknown-line marker.
    StackMethod method;
    parse_stack_lines(&method, bytes.array_view())!!;
    assert(method.lines_loaded);
    assert(stack_line(&method, 0) == 0);
    assert(stack_line(&method, 5) == 20);
    assert(stack_line(&method, 10) == 30);
    assert(stack_line(&method, 19) == 0);
    for (sz length = 0; length < bytes.len(); length++)
    {
        bool failed;
        if (catch parse_stack_lines(&method, bytes.array_view()[:length])) failed = true;
        assert(failed);
    }
    bytes.clear(); bytes.put(0, 8); bytes.put(0, 8); bytes.put(0, 4);
    parse_stack_lines(&method, bytes.array_view())!!;
    assert(method.lines.is_empty() && stack_line(&method, 0) == 0);
}

fn void source_index_finds_callers_without_breakpoints() @test
{
    List{SourceDocument} sources;
    sources.tinit();
    String root = string::tformat("%s/test/fixtures/stack", (String)path::tcwd()!!);
    collect_sources(&sources, root);
    assert(sources.len() == 3);
    String caller = string::tformat("%s/Caller.kt", root);
    assert(local_source(&sources, "stackfixture/CallerKt", "Caller.kt") == caller);
    assert(local_source(&sources, "other/CallerKt", "Caller.kt") == "");
    SourceDocument duplicate = { .path = string::tformat("%s/Leaf.kt", root),
        .filename = "Caller.kt", .package_name = "stackfixture" };
    sources.push(duplicate);
    assert(local_source(&sources, "stackfixture/CallerKt", "Caller.kt") == "");
    assert(local_source(&sources, "java/lang/Thread", "Thread.java") == "");
    List{SourceDocument} single_file;
    single_file.tinit();
    collect_sources(&single_file, string::tformat("%s/Leaf.kt", root));
    assert(single_file.len() == 1);
}

fn void stack_frames_label_missing_debug_information() @test
{
    Dap adapter;
    adapter.frames.init(mem); adapter.stack_classes.init(mem); adapter.sources.init(mem);
    defer adapter.frames.free(); defer adapter.stack_classes.free(); defer adapter.sources.free();
    adapter.stopped = true;
    StackClass info = { .id = 9, .name = "example/NoDebug" };
    info.methods.tinit();
    StackMethod no_lines = { .id = 42, .display = "noLines()V", .lines_loaded = true };
    no_lines.lines.tinit();
    info.methods.push(no_lines);
    StackMethod native = { .id = 43, .display = "nativeCall()V", .flags = 0x100 };
    native.lines.tinit();
    info.methods.push(native);
    StackMethod no_source = { .id = 44, .display = "noSource()V", .lines_loaded = true };
    no_source.lines.tinit(); no_source.lines.push({0, 12});
    info.methods.push(no_source);
    adapter.stack_classes.push(info);
    Object* frame = adapter.stack_frame(7, 1, 9, 42, 0)!!;
    assert(test_contains(frame.get_string("name")!!, "[line unavailable]"));
    assert(frame.get_int("line")!! == 0 && !frame.has_key("source"));
    frame = adapter.stack_frame(7, 2, 9, 43, ulong::max)!!;
    assert(test_contains(frame.get_string("name")!!, "[native]"));
    assert(frame.get_int("line")!! == 0 && !frame.has_key("source"));
    frame = adapter.stack_frame(7, 3, 9, 44, 0)!!;
    assert(test_contains(frame.get_string("name")!!, "[source unavailable]"));
    assert(frame.get_int("line")!! == 12 && !frame.has_key("source"));
}

fn Object* DapTest.stack_page(&self, int thread, int start = 0, int levels = 0)
{
    Object* args = obj();
    args.set("threadId", thread);
    args.set("startFrame", start);
    args.set("levels", levels);
    return self.request("stackTrace", args);
}

fn void kotlin_full_stacks_paging_and_native_frames() @test
{
    String root = (String)path::tcwd()!!;
    String fixture = string::tformat("%s/test/fixtures/stack", root);
    String leaf = string::tformat("%s/Leaf.kt", fixture);
    String caller = string::tformat("%s/Caller.kt", fixture);
    String entry = string::tformat("%s/Entry.kt", fixture);
    String jar = string::tformat("%s/out/stack-fixture.jar", root);
    assert(process::run({"kotlinc", entry, caller, leaf, "-include-runtime", "-d", jar},
        SpawnOptions.INHERIT_ENV, out: process::bind(2), err: process::bind(2))!! == 0);
    DapTest test;
    test.input.tinit(); test.events.tinit();
    test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
        SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
    defer test_destroy(&test.adapter);
    assert(test.request("initialize", obj()).get_bool("supportsDelayedStackTraceLoading")!!);
    Object* launch = obj();
    launch.set("jar", jar); launch.set("mainClass", "stackfixture.LeafKt");
    launch.set("sourcePath", leaf);
    Object* roots = arr(); roots.push(fixture); launch.set("sourceRoots", roots);
    test.request("launch", launch);
    int stop_line = fixture_line(leaf, "STACK_BREAK");
    test.points(leaf, {stop_line});
    test.request("configurationDone", obj());
    int thread = test.wait_event("stopped").get_int("threadId")!!;
    Object* full = test.stack_page(thread);
    Object* frames = full.get("stackFrames")!!;
    int count = full.get_int("totalFrames")!!;
    assert(count >= 7 && frames.len() == count);
    assert(frames.get_at(0).get_int("line")!! == stop_line);
    assert(frames.get_at(0).get("source")!!.get_string("path")!! == leaf);
    int recursive;
    bool caller_found;
    bool entry_found;
    for (sz i = 0; i < frames.len(); i++)
    {
        Object* frame = frames.get_at(i);
        String name = frame.get_string("name")!!;
        assert(name.starts_with("stackfixture."));
        if (test_contains(name, "CallerKt.recursiveCall")) recursive++;
        if (frame.has_key("source"))
        {
            String source = frame.get("source")!!.get_string("path")!!;
            if (source == caller) caller_found = true;
            if (source == entry) entry_found = true;
        }
        for (sz j = 0; j < i; j++) assert(frame.get_int("id")!! != frames.get_at(j).get_int("id")!!);
    }
    assert(recursive == 3 && caller_found && entry_found);
    Object* page = test.stack_page(thread, 1, 2);
    assert(page.get_int("totalFrames")!! == count);
    Object* page_frames = page.get("stackFrames")!!;
    assert(page_frames.len() == 2);
    assert(page_frames.get_at(0).get_int("id")!! == frames.get_at(1).get_int("id")!!);
    assert(page_frames.get_at(1).get_int("id")!! == frames.get_at(2).get_int("id")!!);
    assert(test.stack_page(thread, 2).get("stackFrames")!!.len() == (sz)count - 2);
    assert(test.stack_page(thread, count + 1, 10).get("stackFrames")!!.len() == 0);
    Object* invalid = obj(); invalid.set("threadId", thread); invalid.set("startFrame", -1);
    test.request("stackTrace", invalid, false);
    invalid.set("startFrame", 0); invalid.set("levels", -1);
    test.request("stackTrace", invalid, false);

    Object* threads = test.request("threads", obj()).get("threads")!!;
    int sleeper;
    for (sz i = 0; i < threads.len(); i++)
    {
        Object* item = threads.get_at(i);
        if (item.get_string("name")!! == "kodap-stack-worker") sleeper = item.get_int("id")!!;
    }
    assert(sleeper != 0 && sleeper != thread);
    Object* sleeping_frames = test.stack_page(sleeper).get("stackFrames")!!;
    bool native;
    bool unavailable;
    bool mapped;
    for (sz i = 0; i < sleeping_frames.len(); i++)
    {
        Object* frame = sleeping_frames.get_at(i);
        String name = frame.get_string("name")!!;
        if (test_contains(name, "[native]"))
        {
            native = true;
            assert(frame.get_int("line")!! == 0 && !frame.has_key("source"));
        }
        if (test_contains(name, "[source unavailable]"))
        {
            unavailable = true;
            assert(!frame.has_key("source"));
        }
        if (frame.has_key("source") && frame.get("source")!!.get_string("path")!! == entry) mapped = true;
        for (sz j = 0; j < frames.len(); j++) assert(frame.get_int("id")!! != frames.get_at(j).get_int("id")!!);
    }
    assert(native && unavailable && mapped);
    int old_id = frames.get_at(0).get_int("id")!!;
    Object* scope_args = obj(); scope_args.set("frameId", old_id);
    assert(test.request("scopes", scope_args).get("scopes")!!.len() == 1);
    test.request("next", obj());
    test.wait_event("stopped");
    test.request("scopes", scope_args, false);
    Object* next = test.stack_page(thread).get("stackFrames")!!.get_at(0);
    assert(next.get_int("id")!! != old_id);
    assert(next.get_int("line")!! == fixture_line(leaf, "STACK_AFTER"));
    test.request("continue", obj());
    test.wait_event("terminated");
    assert(test.adapter.join()!! == 0);
}
