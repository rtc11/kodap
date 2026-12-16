module kodap;

import libc;
import std::io, std::io::path, std::net, std::time, std::time::clock;
import std::os::process;
import std::encoding::json;
import std::collections::object;
import std::collections::list;

fn void dap_framing() @test
{
    Bytes bytes;
    bytes.tinit();
    bytes.push_all((char[])"Content-Len");
    assert(take_dap(&bytes)!! == null);
    String payload = `{"seq":1,"type":"request","command":"initialize"}`;
    bytes.push_all((char[])string::tformat("gth: %s\r\n\r\n", payload.len));
    bytes.push_all((char[])payload[:7]);
    assert(take_dap(&bytes)!! == null);
    bytes.push_all((char[])payload[7..]);
    bytes.push_all((char[])string::tformat("Content-Length: %s\r\n\r\n%s", payload.len, payload));
    Object* first = take_dap(&bytes)!!;
    assert(first.get_string("command")!! == "initialize");
    assert(take_dap(&bytes)!! != null);
    assert(bytes.is_empty());
}

fn void dap_rejects_bad_length() @test
{
    Bytes bytes;
    bytes.tinit();
    bytes.push_all((char[])"Content-Length: -1\r\n\r\n");
    bool failed;
    if (catch take_dap(&bytes)) failed = true;
    assert(failed);
    bytes.clear();
    bytes.push_all((char[])"Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}");
    failed = false;
    if (catch take_dap(&bytes)) failed = true;
    assert(failed);
}

struct DapTest
{
    Process adapter;
    Bytes input;
    int sequence;
    List{Object*} events;
}

fn Object* DapTest.receive(&self)
{
    Clock started = clock::now();
    while (true)
    {
        Object* message = take_dap(&self.input)!!;
        if (message) return message;
        Duration left = 120 * time::SEC - started.mark().to_duration();
        assert(left > time::DURATION_ZERO, "DAP response timed out");
        Poll[1] polls = {{ .socket = (NativeSocket)libc::fileno(self.adapter.stdout_file), .events = PollSubscribe.ANY_READ }};
        assert(net::poll(&polls, left)!! > 0);
        char[8192] buffer;
        sz n = libc::read(libc::fileno(self.adapter.stdout_file), &buffer, buffer.len);
        assert(n > 0, "DAP adapter exited unexpectedly");
        self.input.push_all(buffer[:n]);
    }
}

fn Object* DapTest.request(&self, String command, Object* args, bool success = true)
{
    Object* request = obj();
    int id = ++self.sequence;
    request.set("seq", id);
    request.set("type", "request");
    request.set("command", command);
    request.set("arguments", args);
    String body = json::marshal(tmem, request);
    String frame = string::tformat("Content-Length: %s\r\n\r\n%s", body.len, body);
    sz offset;
    while (offset < frame.len) offset += self.adapter.write_stdin((char[])frame[offset..])!!;
    while (true)
    {
        Object* message = self.receive();
        if (message.get_string("type")!! != "response")
        {
            self.events.push(message);
            continue;
        }
        assert(message.get_int("request_seq")!! == id);
        assert(message.get_bool("success")!! == success, "Unexpected DAP request result");
        return message.get("body")!!;
    }
}

fn Object* DapTest.wait_event(&self, String name)
{
    foreach (i, message : self.events)
    {
        if (message.get_string("event")!! != name) continue;
        self.events.remove_at(i);
        return message.get("body")!!;
    }
    while (true)
    {
        Object* message = self.receive();
        if (message.get_string("type")!! == "event" && message.get_string("event")!! == name) return message.get("body")!!;
        self.events.push(message);
    }
}

// Requires a built out/kodap, kotlinc and java. Exercises the same launch path
// as the supplied nvim-dap configuration, including nob's cached build.
fn void kotlin_roundtrip(int line, String filename = "Main.kt")
{
    String root = (String)path::tcwd()!!;
    DapTest test;
    test.input.tinit();
    test.events.tinit();
    test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"}, SpawnOptions.INHERIT_ENV,
        err: process::INHERIT)!!;
    defer
    {
        if (test.adapter.is_running() ?? false) (void)test.adapter.terminate();
        (void)test.adapter.join();
        (void)test.adapter.destroy();
    }
    Object* capabilities = test.request("initialize", obj());
    assert(capabilities.get_bool("supportsConfigurationDoneRequest")!!);
    Object* launch = obj();
    String directory = string::tformat("%s/examples/kotlin", root);
    String source_path = string::tformat("%s/src/%s", directory, filename);
    launch.set("cwd", directory);
    launch.set("nob", "./nob");
    launch.set("module", "sample");
    test.request("launch", launch);
    Object* breakpoint = obj();
    breakpoint.set("line", line);
    Object* points = arr();
    points.push(breakpoint);
    Object* source = obj();
    source.set("path", source_path);
    Object* settings = obj();
    settings.set("source", source);
    settings.set("breakpoints", points);
    test.request("setBreakpoints", settings);
    test.request("configurationDone", obj());
    Object* stop = test.wait_event("stopped");
    assert(stop.get_string("reason")!! == "breakpoint");
    int thread = stop.get_int("threadId")!!;
    Object* threads = test.request("threads", obj());
    assert(threads.get("threads")!!.len() > 0);
    Object* stack_args = obj();
    stack_args.set("threadId", thread);
    Object* stack = test.request("stackTrace", stack_args);
    Object* frames = stack.get("stackFrames")!!;
    assert(frames.len() >= 1);
    assert(frames.get_at(0).get_int("line")!! == line);
    assert(frames.get_at(0).get("source")!!.get_string("path")!! == source_path);
    int inspected_object;
    if (filename == "Main.kt")
    {
        Object* locals = test.children(test.local_reference(frames.get_at(0).get_int("id")!!));
        Object* person = named_variable(locals, "person");
        assert(person != null && person.get_int("variablesReference")!! > 0);
        inspected_object = person.get_int("variablesReference")!!;
        Object* fields = test.children(person.get_int("variablesReference")!!);
        assert(named_variable(fields, "name").get_string("value")!! == "\"Robin\"");
        assert(named_variable(fields, "age").get_string("value")!! == "30");
        if (line == 15)
        {
            assert(named_variable(locals, "nextAge").get_string("value")!! == "31");
            Object* caller = test.children(test.local_reference(frames.get_at(1).get_int("id")!!));
            assert(named_variable(caller, "person").get_int("variablesReference")!! == inspected_object);
        }
    }
    test.request("next", stack_args);
    assert(test.wait_event("stopped").get_string("reason")!! == "step");
    if (inspected_object)
    {
        Object* stale = obj(); stale.set("variablesReference", inspected_object);
        test.request("variables", stale, false);
    }
    test.request("continue", stack_args);
    test.wait_event("terminated");
    assert(test.adapter.join()!! == 0);
}

fn void kotlin_nob_dap_roundtrip() @test => kotlin_roundtrip(7);

fn void kotlin_object_dap_roundtrip() @test => kotlin_roundtrip(15);

fn void kotlin_main_callsite_variables() @test => kotlin_roundtrip(8);

fn void kotlin_jvmname_dap_roundtrip() @test => kotlin_roundtrip(5, "Support.kt");
