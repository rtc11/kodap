module kodap;

import libc;
import std::io, std::io::path;
import std::os::process;
import std::encoding::json;
import std::collections::object;

fn Object* history_test_header()
{
    return `{"kind":"header","format":"kodap-native-trace","version":1,"scope":"initial-thread","capture":"primitive-locals","include":"example/","maxEvents":10000,"maxBytes":16777216,"maxFrames":32,"maxLocals":128}`.tparse_json(json::JsonFlavor.JSON)!!;
}

fn Object* history_test_position(int sequence)
{
    Object* position = `{"kind":"step","sequence":1,"thread":1,"totalFrames":2,"frames":[{"class":"Lexample/MainKt;","method":"run","descriptor":"()V","source":"Main.kt","location":0,"line":5,"lineError":0,"localsError":0,"included":true,"localsTruncated":false,"locals":[{"name":"total","type":"I","slot":0,"value":"1"},{"name":"large","type":"J","slot":1,"value":"9007199254740993"},{"name":"fractional","type":"D","slot":3,"value":"-0"},{"name":"person","type":"Lexample/Person;","slot":5,"unavailable":"reference capture not implemented"}]},{"class":"Lexample/Caller;","method":"call","descriptor":"()V","source":null,"location":-1,"line":-1,"lineError":104,"localsError":104,"included":false,"localsTruncated":false,"locals":[]}]}`.tparse_json(json::JsonFlavor.JSON)!!;
    position.set("sequence", sequence);
    Object* frame = position.get("frames")!!.get_at(0);
    frame.set("line", sequence == 2 ? 8 : 5);
    frame.get("locals")!!.get_at(0).set("value", string::tformat("%s", sequence));
    return position;
}

fn String history_test_data(Object*[] positions, bool footer = true, Object* header = null)
{
    if (!header) header = history_test_header();
    Bytes bytes;
    bytes.tinit();
    bytes.push_all((char[])json::marshal(tmem, header)); bytes.push('\n');
    foreach (position : positions)
    {
        bytes.push_all((char[])json::marshal(tmem, position)); bytes.push('\n');
    }
    if (footer)
    {
        Object* end = obj();
        end.set("kind", "end"); end.set("events", positions.len);
        end.set("reason", "vm_exit"); end.set("error", 0);
        bytes.push_all((char[])json::marshal(tmem, end)); bytes.push('\n');
    }
    return (String)bytes.array_view();
}

fn void history_test_rejected(String text, bool allow_incomplete = false)
{
    History history;
    defer history.close();
    bool failed;
    if (catch history.load(text, allow_incomplete)) failed = true;
    assert(failed && !history.open && history.positions.len() == 0, "Invalid recording was accepted or retained partial state");
}

fn void history_owned_snapshots_and_cursor_handles() @test
{
    History history;
    defer history.close();
    @pool()
    {
        history.load(history_test_data({history_test_position(1), history_test_position(2), history_test_position(3)}))!!;
    };
    // The parser's source and temporary DOM are gone. All strings/values must
    // remain valid independently of both that pool and any live JVM.
    assert(history.current()!!.sequence == 3 && history.has_footer && !history.recovered);
    int frame = history.make_handle(0, FRAME)!!;
    int locals = history.locals_reference(frame)!!;
    assert(history.make_handle(0, FRAME)!! == frame && history.locals_reference(frame)!! == locals);
    RecordedFrame* recorded = history.resolve(locals, LOCALS)!!;
    assert(recorded.locals[0].value == "3" && recorded.locals[1].value == "9007199254740993");
    assert(recorded.locals[2].value == "-0" && !recorded.locals[3].available);
    assert(history.current()!!.frames[1].line == -1 && history.current()!!.frames[1].source == "");
    Object* view = history.snapshot()!!;
    view.get("frames")!!.get_at(0).get("locals")!!.get_at(0).set("value", "changed presentation");
    assert(history.resolve(locals, LOCALS)!!.locals[0].value == "3");
    bool already_open;
    if (catch err = history.load("not a recording")) already_open = err == HISTORY_ALREADY_OPEN;
    assert(already_open && history.resolve(frame, FRAME)!!.locals[0].value == "3");
    history.seek(3)!!;
    assert(history.resolve(frame, FRAME)!!.method == "run");
    history.step(-1)!!;
    assert(history.current()!!.sequence == 2);
    bool stale;
    if (catch history.resolve(frame, FRAME)) stale = true;
    assert(stale);
    stale = false;
    if (catch history.resolve(locals, LOCALS)) stale = true;
    assert(stale);
    int next = history.make_handle(0, FRAME)!!;
    assert(next > locals && history.resolve(next, FRAME)!!.locals[0].value == "2");
    history.step(1)!!;
    assert(history.current()!!.frames[0].locals[0].value == "3");
    bool boundary;
    int stable = history.make_handle(0, FRAME)!!;
    if (catch history.step(1)) boundary = true;
    assert(boundary && history.resolve(stable, FRAME)!!.locals[0].value == "3");
    history.close();
    history.load(history_test_data({history_test_position(1)}))!!;
    assert(history.make_handle(0, FRAME)!! > stable, "Reopened recordings reused stale IDs");
}

fn void history_location_search_is_exclusive_and_read_only() @test
{
    History history;
    defer history.close();
    history.load(history_test_data({history_test_position(1), history_test_position(2), history_test_position(3)}))!!;
    HistoryLocation[1] targets = {{ .class_name = "Lexample/MainKt;", .line = 5 }};
    history.find(&targets, -1)!!;
    assert(history.current()!!.sequence == 1);
    history.find(&targets, 1)!!;
    assert(history.current()!!.sequence == 3);
    targets[0].class_name = "Lother/MainKt;";
    int handle = history.make_handle(0, FRAME)!!;
    bool missing;
    if (catch history.find(&targets, -1)) missing = true;
    assert(missing && history.current()!!.sequence == 3);
    assert(history.resolve(handle, FRAME)!!.locals[0].value == "3");
    bool wrong_kind;
    if (catch history.resolve(handle, LOCALS)) wrong_kind = true;
    assert(wrong_kind);
}

fn void history_requires_explicit_prefix_recovery() @test
{
    String prefix = history_test_data({history_test_position(1)}, footer: false);
    history_test_rejected(prefix);
    History history;
    defer history.close();
    history.load(string::tformat("%s{\"kind\":\"step\",", prefix), allow_incomplete: true)!!;
    assert(history.recovered && !history.has_footer && history.positions.len() == 1);
    assert(history.current()!!.frames[0].locals[0].value == "1");
    history.close();
    // Fully newline-terminated corruption is not an uncommitted tail.
    history_test_rejected(string::tformat("%s{bad}\n", prefix), allow_incomplete: true);
    String sealed = history_test_data({history_test_position(1)});
    history_test_rejected(string::tformat("%sjunk", sealed), allow_incomplete: true);
    history_test_rejected(string::tformat("%s%s", sealed, sealed), allow_incomplete: true);
    history_test_rejected("", allow_incomplete: true);
}

fn void history_validates_schema_numbers_and_descriptors() @test
{
    Object* header = history_test_header(); header.set("version", 2);
    history_test_rejected(history_test_data({}, header: header));
    header = history_test_header(); header.set("maxFrames", 1000000);
    history_test_rejected(history_test_data({}, header: header));
    header = history_test_header(); header.set("version", (long)4294967297);
    history_test_rejected(history_test_data({}, header: header));
    header = history_test_header(); header.set("version", 1.5);
    history_test_rejected(history_test_data({}, header: header));
    history_test_rejected(history_test_data({}).treplace("\"version\":1", "\"version\":1.0"));
    header = history_test_header(); header.set("version", "1");
    history_test_rejected(history_test_data({}, header: header));
    Object* skipped = history_test_position(2);
    history_test_rejected(history_test_data({skipped}));
    Object* wrong_thread = history_test_position(1); wrong_thread.set("thread", 2);
    history_test_rejected(history_test_data({wrong_thread}));
    Object* bad = history_test_position(1);
    Object* frame = bad.get("frames")!!.get_at(0); frame.set("descriptor", "(V)V");
    history_test_rejected(history_test_data({bad}));
    bad = history_test_position(1);
    bad.set("totalFrames", 0);
    history_test_rejected(history_test_data({bad}));
    bad = history_test_position(1);
    frame = bad.get("frames")!!.get_at(0);
    Object* local = frame.get("locals")!!.get_at(0); local.set("value", "2147483648");
    history_test_rejected(history_test_data({bad}));
    bad = history_test_position(1);
    local = bad.get("frames")!!.get_at(0).get("locals")!!.get_at(0);
    local.set("unavailable", "also has a value");
    history_test_rejected(history_test_data({bad}));
    bad = history_test_position(1);
    bad.get("frames")!!.get_at(0).get("locals")!!.get_at(0).set("slot", (long)4294967296);
    history_test_rejected(history_test_data({bad}));
    history_test_rejected(history_test_data({history_test_position(1)}).treplace("\"location\":0", "\"location\":18446744073709551616"));
    bad = history_test_position(1);
    bad.get("frames")!!.get_at(0).set("included", false);
    history_test_rejected(history_test_data({bad}));
    String data = history_test_data({history_test_position(1)});
    history_test_rejected(data.treplace("\"events\":1", "\"events\":2"));
    history_test_rejected(data.treplace("\"events\":1", "\"events\":4294967297"));
    assert(history_descriptor("([Ljava/lang/String;I)J"));
    assert(!history_descriptor("()[V") && !history_descriptor("()Vjunk") && !history_descriptor("(L;)V"));
}

fn void history_rejects_excessive_nesting_and_size() @test
{
    String header = string::tformat("%s\n", json::marshal(tmem, history_test_header()));
    history_test_rejected(string::tformat("%s{\"kind\":\"step\",\"x\":[[[[[[[[[[[[[[[[0]]]]]]]]]]]]]]]]}\n", header));
    Bytes oversized;
    oversized.tinit();
    oversized.push_all((char[])header);
    for (sz i = 0; i <= HISTORY_MAX_RECORD; i++) oversized.push(' ');
    history_test_rejected((String)oversized.array_view(), allow_incomplete: true);
    String filename = recorder_test_path();
    defer (void)file::delete(filename);
    file::save(filename, (char[])header)!!;
    assert(libc::truncate(filename.zstr_tcopy(), HISTORY_MAX_BYTES + 1) == 0);
    History history;
    defer history.close();
    bool limited;
    if (catch err = history.load_file(filename)) { limited = err == HISTORY_TOO_LARGE; }
    assert(limited && !history.open);
    history.charge(HISTORY_MAX_MEMORY)!!;
    limited = false;
    if (catch err = history.charge(1)) limited = err == HISTORY_TOO_LARGE;
    assert(limited, "Model allocations exceeded their accounting budget");
}

fn void history_empty_capture_and_handle_exhaustion() @test
{
    History history;
    defer history.close();
    history.load(history_test_data({}))!!;
    assert(history.open && history.has_footer && history.snapshot()!!.get_int("sequence")!! == 0);
    bool empty;
    if (catch history.step(-1)) empty = true;
    assert(empty);
    history.close();
    history.load(history_test_data({history_test_position(1)}))!!;
    history.next_handle = int::max;
    bool exhausted;
    if (catch err = history.make_handle(0, FRAME)) exhausted = err == HISTORY_HANDLE_LIMIT;
    assert(exhausted);
}

fn void history_unicode_and_terminal_control_characters() @test
{
    Object* position = history_test_position(1);
    Object* frame = position.get("frames")!!.get_at(0);
    frame.set("method", "quoted\"} [method]");
    frame.get("locals")!!.get_at(0).set("name", "café 🌍\u001b[2J\u007f\u009b31m");
    History history;
    defer history.close();
    history.load(history_test_data({position}))!!;
    assert(history.current()!!.frames[0].locals[0].name == "café 🌍\u001b[2J\u007f\u009b31m");
    String output = history_json(history.snapshot()!!);
    assert(!test_contains(output, "\u001b"), "Recorded metadata escaped into terminal control sequences");
    assert(!test_contains(output, "\u007f") && !test_contains(output, "\u009b"));
    Object* decoded = output.tparse_json(json::JsonFlavor.JSON)!!;
    assert(decoded.get("frames")!!.get_at(0).get_string("method")!! == "quoted\"} [method]");
    assert(decoded.get("frames")!!.get_at(0).get("locals")!!.get_at(0).get_string("name")!!
        == "café 🌍\u001b[2J\u007f\u009b31m");
    char[2] overlong = {0xc0, 0x80};
    assert(!history_utf8((String)&overlong));
    String invalid = history_test_data({history_test_position(1)}).treplace("Main.kt", (String)&overlong);
    history_test_rejected(invalid);
    String surrogate = history_test_data({history_test_position(1)}).treplace("Main.kt", "\\ud800");
    history_test_rejected(surrogate);
}

fn void history_live_cursor_does_not_resume_target() @test
{
    RecorderControlTest target;
    defer target.close();
    target.start(); target.stopped("entry");
    target.send("1 step\n");
    target.reply(1); target.stopped("step");
    History history;
    defer history.close();
    history.load_file(target.filename, allow_incomplete: true)!!;
    assert(history.positions.len() >= 2 && history.recovered && !history.has_footer);
    int captured = (int)history.positions.len();
    sz size = file::load_temp(target.filename)!!.len;
    history.seek(1)!!; history.step(1)!!; history.step(-1)!!;
    assert(history.current()!!.sequence == 1);
    target.send("2 status\n");
    Object* status = target.reply(2);
    assert(status.get_string("state")!! == "paused" && status.get_int("sequence")!! == captured);
    assert(file::load_temp(target.filename)!!.len == size, "Historical navigation executed the live JVM");
    target.send("3 continue\n");
    target.reply(3); target.ended("vm_exit"); target.complete("vm_exit");
    assert(history.positions.len() == captured && history.current()!!.sequence == 1,
        "Immutable historical view changed when the live JVM resumed");
}

fn void history_cli_requires_explicit_recovery() @test
{
    String filename = recorder_test_path();
    defer (void)file::delete(filename);
    file::save(filename, (char[])history_test_data({history_test_position(1)}, footer: false))!!;
    String binary = string::tformat("%s/out/kodap", (String)path::tcwd()!!);
    Process strict = process::spawn({binary, "--history", filename}, SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
    defer test_destroy(&strict);
    String output = test_capture(&strict);
    assert(strict.join()!! == 1 && test_contains(output, "INCOMPLETE_HISTORY"));
    Process recovered = process::spawn({binary, "--history", filename, "--allow-incomplete"},
        SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
    defer test_destroy(&recovered);
    output = test_capture(&recovered);
    assert(recovered.join()!! == 0);
    Object* view = output.tparse_json(json::JsonFlavor.JSON)!!;
    assert(view.get_bool("recovered")!! && !view.get_bool("hasFooter")!! && view.get_int("sequence")!! == 1);
}

fn void history_native_recording_and_offline_cli() @test
{
    String filename = recorder_test_path();
    defer (void)file::delete(filename);
    recorder_test_run(string::tformat("output=%s,include=recording/", filename));
    String original = (String)file::load_temp(filename)!!;
    History history;
    defer history.close();
    history.load_file(filename)!!;
    int line = fixture_line("test/fixtures/recording/Recording.kt", "return total");
    HistoryLocation[1] target = {{ .class_name = "Lrecording/RecordingKt;", .line = line }};
    history.find(&target, -1)!!;
    RecordedPosition* position = history.current()!!;
    RecordedFrame* frame = &position.frames[0];
    bool found;
    foreach (local : frame.locals) if (local.name == "total" && local.value == "11") found = true;
    assert(found, "Native recorded primitive could not be reconstructed after JVM exit");
    String root = (String)path::tcwd()!!;
    Process cli = process::spawn({string::tformat("%s/out/kodap", root), "--history", filename,
        string::tformat("%s", history.current()!!.sequence)}, SpawnOptions.STDERR_TO_STDOUT,
        environment: {"PATH=/nonexistent"})!!;
    defer test_destroy(&cli);
    String output = test_capture(&cli);
    assert(cli.join()!! == 0, "Offline history CLI failed: %s", output);
    Object* view = output.tparse_json(json::JsonFlavor.JSON)!!;
    assert(view.get_bool("readOnly")!! && view.get_bool("hasFooter")!!);
    assert(view.get_int("sequence")!! == history.current()!!.sequence);
    Object* total = named_variable(view.get("frames")!!.get_at(0).get("locals")!!, "total");
    assert(total.get_string("value")!! == "11");
    assert((String)file::load_temp(filename)!! == original, "Offline inspection modified the recording");
}
