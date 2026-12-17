module kodap;

import libc;
import std::core::env, std::io, std::io::path;
import std::os::process, std::os::posix;
import std::encoding::json;
import std::collections::object, std::collections::list;

bool recorder_test_built;
uint recorder_test_sequence;

fn String recorder_test_library()
{
    String root = (String)path::tcwd()!!;
    if (!recorder_test_built)
    {
        Process build = process::spawn({"c3c", "build", "recorder"},
            SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
        defer test_destroy(&build);
        String output = test_capture(&build);
        assert(build.join()!! == 0, "Native C3 recorder build failed: %s", output);
        Process compile = process::spawn({"kotlinc", "test/fixtures/recording/Recording.kt", "-include-runtime",
            "-d", "out/recording-fixture.jar"}, SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
        defer test_destroy(&compile);
        output = test_capture(&compile);
        assert(compile.join()!! == 0, "Kotlin recording fixture failed: %s", output);
        recorder_test_built = true;
    }
    return string::tformat("%s/out/kodap-recorder.%s", root, env::DARWIN ? "dylib" : "so");
}

fn String recorder_test_path()
{
    return string::tformat("%s/out/recording-%s-%s.jsonl", (String)path::tcwd()!!,
        posix::getpid(), ++recorder_test_sequence);
}

fn String recorder_test_run(String options, bool success = true)
{
    Process vm = process::spawn({"java", "-Xcheck:jni", string::tformat("-agentpath:%s=%s", recorder_test_library(), options),
        "-jar", "out/recording-fixture.jar"}, SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
    defer test_destroy(&vm);
    String output = test_capture(&vm);
    assert((vm.join()!! == 0) == success, "Unexpected recorder exit: %s", output);
    if (success) assert(output.trim() == "RECORDED 11 10", "Recorder changed application behavior or JVM signal handlers: %s", output);
    return output;
}

fn List{Object*} recorder_test_records(String filename)
{
    String text = (String)file::load_temp(filename)!!;
    assert(text.ends_with("\n"), "Recording ended inside a record");
    List{Object*} records;
    records.tinit();
    foreach (line : text.tsplit("\n"))
    {
        if (line == "") continue;
        records.push(line.tparse_json(json::JsonFlavor.JSON)!!);
    }
    assert(records.len() >= 2);
    assert(records[0].get_string("kind")!! == "header");
    Object* end = records[records.len() - 1];
    assert(end.get_string("kind")!! == "end");
    assert(end.get_int("events")!! == records.len() - 2);
    for (sz i = 1; i < records.len() - 1; i++)
    {
        assert(records[i].get_string("kind")!! == "step");
        assert(records[i].get_int("sequence")!! == i);
        assert(records[i].get_int("thread")!! == 1);
    }
    return records;
}

fn void recorder_native_kotlin_history() @test
{
    String filename = recorder_test_path();
    defer (void)file::delete(filename);
    recorder_test_run(string::tformat("output=%s,include=recording/", filename));
    List{Object*} records = recorder_test_records(filename);
    assert(records.len() > 20, "Expected execution positions without any breakpoints");
    Object* header = records[0];
    assert(header.get_string("format")!! == "kodap-native-trace" && header.get_int("version")!! == 1);
    assert(header.get_string("scope")!! == "initial-thread");
    assert(records[records.len() - 1].get_string("reason")!! == "vm_exit");

    int[4] totals = {5, 6, 8, 11};
    sz total_count;
    int previous = -1;
    bool wide_integer;
    bool negative_zero;
    bool unicode;
    bool reference;
    bool recursive;
    bool caller;
    bool missing_lines;
    int same_line_steps;
    for (sz i = 1; i < records.len() - 1; i++)
    {
        Object* frames = records[i].get("frames")!!;
        assert(frames.len() > 0);
        Object* top = frames.get_at(0);
        assert(top.get_string("class")!! == "Lrecording/RecordingKt;");
        assert(top.get_string("source")!! == "Recording.kt");
        if (top.get_int("line")!! < 1)
        {
            assert(top.get_int("lineError")!! == 101, "Missing line information must be explicit");
            missing_lines = true; // Kotlin's synthetic main(String[]) bridge.
        }
        if (top.get_string("method")!! == "accumulate")
        {
            Object* total = named_variable(top.get("locals")!!, "total");
            if (total)
            {
                int value = total.get_string("value")!!.to_int()!!;
                if (value != previous)
                {
                    assert(total_count < totals.len && value == totals[total_count], "Incorrect earlier local state");
                    total_count++;
                    previous = value;
                }
            }
        }
        if (top.get_string("method")!! == "sameLine") same_line_steps++;
        int recursion_count;
        for (sz j = 0; j < frames.len(); j++)
        {
            Object* frame = frames.get_at(j);
            if (frame.get_string("method")!! == "recurse") recursion_count++;
            Object* locals = frame.get("locals")!!;
            for (sz k = 0; k < locals.len(); k++)
            {
                Object* local = locals.get_at(k);
                String name = local.get_string("name")!!;
                if (name == "large") wide_integer = local.get_string("value")!! == "9007199254740993";
                if (name == "fractional") negative_zero = local.get_string("value")!! == "-0";
                if (name == "café") unicode = local.get_string("value")!! == "5";
                if (name == "args") reference = local.get_string("unavailable")!! == "reference capture not implemented";
                if (j > 0 && name == "depth")
                {
                    String value = local.get_string("value")!!;
                    caller = value == "1" || value == "2";
                }
            }
        }
        if (recursion_count >= 3) recursive = true;
    }
    assert(total_count == totals.len, "Loop history was not captured");
    assert(same_line_steps >= 3, "Single-line loop iterations were collapsed away");
    assert(wide_integer && negative_zero && unicode, "Primitive/Unicode values were corrupted");
    assert(reference, "Uncaptured references must be explicit");
    assert(recursive && caller, "Full caller frames and recursive invocations were not captured");
    assert(missing_lines, "Expected explicit missing metadata for Kotlin's generated main bridge");
}

fn void recorder_limits_and_scope_are_explicit() @test
{
    String limited = recorder_test_path();
    defer (void)file::delete(limited);
    recorder_test_run(string::tformat("output=%s,include=recording/,maxEvents=2", limited));
    List{Object*} records = recorder_test_records(limited);
    assert(records.len() == 4);
    assert(records[3].get_string("reason")!! == "event_limit");

    String excluded = recorder_test_path();
    defer (void)file::delete(excluded);
    recorder_test_run(string::tformat("output=%s,include=notrecorded/", excluded));
    records = recorder_test_records(excluded);
    assert(records.len() == 2 && records[1].get_string("reason")!! == "vm_exit");

    String bounded = recorder_test_path();
    defer (void)file::delete(bounded);
    recorder_test_run(string::tformat("output=%s,include=recording/,maxBytes=4096", bounded));
    records = recorder_test_records(bounded);
    assert(records[records.len() - 1].get_string("reason")!! == "byte_limit");
    assert(file::load_temp(bounded)!!.len <= 4096, "Recording exceeded its byte budget");
    libc::Stat info;
    assert(libc::stat(bounded.zstr_tcopy(), &info) == 0);
    assert((info.st_mode & 0o077) == 0, "Recording exposed private application values");
}

fn void recorder_rejects_bad_options_and_existing_output() @test
{
    String filename = recorder_test_path();
    defer (void)file::delete(filename);
    String[20] invalid = {
        "", "include=recording/", string::tformat("output=%s", filename),
        string::tformat("output=%s,include=/", filename),
        string::tformat("output=%s,include=recording/,maxEvents=0", filename),
        string::tformat("output=%s,include=recording/,maxEvents=1000001", filename),
        string::tformat("output=%s,include=recording/,maxEvents=-1", filename),
        string::tformat("output=%s,include=recording/,include=other/", filename),
        string::tformat("output=%s,include=recording/,unknown=1", filename),
        string::tformat("output=%s,include=recording/,maxBytes=1023", filename),
        string::tformat("output=%s,include=recording/,maxBytes=16777217", filename),
        string::tformat("output=%s,include=recording/,maxEvents=99999999999999999999999", filename),
        string::tformat("output=%s,include=recording/,maxBytes=4096,maxBytes=4096", filename),
        string::tformat("output=%s,include=recording/,controlFd=2", filename),
        string::tformat("output=%s,include=recording/,controlFd=-1", filename),
        string::tformat("output=%s,include=recording/,pauseOnStart=true", filename),
        string::tformat("output=%s,include=recording/,controlTimeoutMs=250", filename),
        string::tformat("output=%s,include=recording/,controlFd=3,pauseOnStart=yes", filename),
        string::tformat("output=%s,include=recording/,controlFd=3,controlTimeoutMs=249", filename),
        string::tformat("output=%s,include=recording/,controlFd=3,controlFd=3", filename),
    };
    foreach (options : invalid)
    {
        String output = recorder_test_run(options, success: false);
        assert(test_contains(output, "kodap recorder: expected"));
        assert(!file::exists(filename), "Invalid options must not create output files");
    }
    String bad_socket = recorder_test_run(string::tformat("output=%s,include=recording/,controlFd=999999", filename), success: false);
    assert(test_contains(bad_socket, "invalid inherited control socket"));
    assert(!file::exists(filename), "Invalid control sockets must not create output files");
    file::save(filename, (char[])"USER DATA\n")!!;
    String output = recorder_test_run(string::tformat("output=%s,include=recording/", filename), success: false);
    assert(test_contains(output, "cannot create new recording file"));
    assert((String)file::load_temp(filename)!! == "USER DATA\n", "Existing output was overwritten");

    String link = recorder_test_path();
    assert(posix::symlink(filename.zstr_tcopy(), link.zstr_tcopy()) == 0);
    defer (void)file::delete(link);
    recorder_test_run(string::tformat("output=%s,include=recording/", link), success: false);
    assert((String)file::load_temp(filename)!! == "USER DATA\n", "A recording followed an output symlink");
}
