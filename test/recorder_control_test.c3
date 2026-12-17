module kodap;

import libc;
import std::io, std::net, std::thread, std::time, std::time::clock;
import std::os::process;
import std::encoding::json;
import std::collections::object, std::collections::list;

struct RecorderControlTest
{
    Process vm;
    TcpSocket socket;
    bool connected;
    String filename;
}

fn void RecorderControlTest.send(&self, String text)
{
    Client writer = { .socket = self.socket };
    writer.write_all((char[])text)!!;
}

fn Object* RecorderControlTest.receive(&self)
{
    Bytes bytes;
    bytes.tinit();
    Clock started = clock::now();
    while (true)
    {
        Duration remaining = 10 * time::SEC - started.to_now().to_duration();
        assert(remaining > time::DURATION_ZERO, "Recorder control message timed out");
        Poll[1] polls = {{ .socket = self.socket.sock, .events = PollSubscribe.ANY_READ }};
        assert(net::poll(&polls, remaining)!! > 0, "Recorder control message timed out");
        char[1] byte;
        assert(self.socket.read(&byte)!! == 1, "Recorder control disconnected before expected message");
        if (byte[0] == '\n') return ((String)bytes.array_view()).tparse_json(json::JsonFlavor.JSON)!!;
        bytes.push(byte[0]);
        assert(bytes.len() < 512, "Oversized recorder control response");
    }
}

fn void RecorderControlTest.start(&self, String extra = "", String preload = "", String mode = "")
{
    // Build before creating inheritable descriptors: compiler/test subprocesses
    // must not accidentally inherit the agent's endpoint and prevent EOF.
    String library = recorder_test_library();
    self.filename = recorder_test_path();
    TcpSocketPair pair;
    pair.init()!!;
    self.socket = pair.send;
    self.connected = true;
    assert(libc::fcntl((int)pair.send.sock, 2, 1) == 0); // Client end: CLOEXEC.
    assert(libc::fcntl((int)pair.recv.sock, 2, 0) == 0); // Agent end: inherit once.
    if (preload != "") self.send(preload);
    String options = string::tformat("output=%s,include=recording/,controlFd=%s%s%s", self.filename,
        (int)pair.recv.sock, extra == "" ? "" : ",", extra);
    self.vm = process::spawn({"java", "-Xcheck:jni", string::tformat("-Dkodap.recording.mode=%s", mode),
        string::tformat("-agentpath:%s=%s", library, options), "-jar", "out/recording-fixture.jar"},
        SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
    pair.recv.close()!!;
    Object* ready = self.receive();
    assert(ready.get_string("kind")!! == "ready" && ready.get_int("version")!! == 1);
    assert(ready.get_string("scope")!! == "initial-thread");
}

fn Object* RecorderControlTest.stopped(&self, String reason)
{
    Object* message = self.receive();
    assert(message.get_string("kind")!! == "stopped");
    assert(message.get_string("reason")!! == reason);
    return message;
}

fn Object* RecorderControlTest.reply(&self, int id, bool success = true)
{
    Object* message = self.receive();
    assert(message.get_string("kind")!! == "reply" && message.get_int("id")!! == id);
    assert(message.get_bool("success")!! == success);
    return message;
}

fn void RecorderControlTest.ended(&self, String reason)
{
    Object* message = self.receive();
    assert(message.get_string("kind")!! == "end");
    assert(message.get_string("reason")!! == reason);
}

fn void RecorderControlTest.disconnect(&self)
{
    if (self.connected) self.socket.close()!!;
    self.connected = false;
}

fn void RecorderControlTest.complete(&self, String reason, String expected = "RECORDED 11 10")
{
    String output = test_capture(&self.vm);
    assert(self.vm.join()!! == 0, "Controlled JVM did not exit normally: %s", output);
    assert(test_contains(output, expected), "Controlled application did not finish: %s", output);
    assert(!test_contains(output, "Warning:") && !test_contains(output, "WARNING"),
        "Recorder interfered with JVM signal handlers/JNI: %s", output);
    List{Object*} records = recorder_test_records(self.filename);
    assert(records[records.len() - 1].get_string("reason")!! == reason);
}

fn void RecorderControlTest.close(&self)
{
    self.disconnect();
    test_destroy(&self.vm);
    if (self.filename != "") (void)file::delete(self.filename);
}

fn void recorder_control_pause_step_continue() @test
{
    RecorderControlTest test;
    defer test.close();
    test.start();
    int first = test.stopped("entry").get_int("sequence")!!;
    assert(first == 1);
    sz paused_size = file::load_temp(test.filename)!!.len;
    test.send("1 sta");
    thread::sleep(50 * time::MS)!!;
    assert(file::load_temp(test.filename)!!.len == paused_size, "Paused target kept recording/executing");
    test.send("tus\n");
    Object* status = test.reply(1);
    assert(status.get_string("state")!! == "paused" && status.get_int("sequence")!! == first);
    test.send("2 unsupported\n3 status\n");
    test.reply(2, false);
    assert(test.reply(3).get_int("sequence")!! == first);

    test.send("4 step\n");
    assert(test.reply(4).get_string("state")!! == "running");
    int second = test.stopped("step").get_int("sequence")!!;
    assert(second > first);
    test.send("5 continue\n6 pause\n");
    test.reply(5); test.reply(6);
    assert(test.stopped("pause").get_int("sequence")!! > second);
    test.send("7 continue\n");
    test.reply(7);
    test.ended("vm_exit");
    test.complete("vm_exit");
}

fn void recorder_control_detach_and_limit_release_target() @test
{
    RecorderControlTest detached;
    defer detached.close();
    detached.start(); detached.stopped("entry");
    detached.send("1 detach\n");
    detached.reply(1); detached.ended("controller_detached");
    detached.complete("controller_detached");

    RecorderControlTest limited;
    defer limited.close();
    limited.start("maxEvents=1"); limited.stopped("entry");
    limited.send("1 continue\n");
    limited.reply(1); limited.ended("event_limit");
    limited.complete("event_limit");
}

fn void recorder_control_disconnect_and_lease_timeout() @test
{
    RecorderControlTest disconnected;
    defer disconnected.close();
    disconnected.start(); disconnected.stopped("entry");
    disconnected.disconnect();
    disconnected.complete("control_disconnect");

    RecorderControlTest timeout;
    defer timeout.close();
    timeout.start("controlTimeoutMs=250"); timeout.stopped("entry");
    timeout.send("1 sta"); // Incomplete traffic does not renew a paused lease.
    timeout.complete("control_timeout");
}

fn void recorder_control_protocol_failures_release_target() @test
{
    String[3] commands = {"2147483648 status\n", "0 continue\n", "1 status\n1 continue\n"};
    foreach (command : commands)
    {
        RecorderControlTest test;
        defer test.close();
        test.start(); test.stopped("entry");
        test.send(command);
        test.complete("control_protocol_error");
    }
    RecorderControlTest oversized;
    defer oversized.close();
    oversized.start(); oversized.stopped("entry");
    oversized.send("1 xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n");
    oversized.complete("control_protocol_error");
}

fn void recorder_control_status_renews_paused_lease() @test
{
    RecorderControlTest test;
    defer test.close();
    test.start("controlTimeoutMs=1000");
    int sequence = test.stopped("entry").get_int("sequence")!!;
    for (int id = 1; id <= 2; id++)
    {
        thread::sleep(600 * time::MS)!!;
        test.send(string::tformat("%s status\n", id));
        Object* reply = test.reply(id);
        assert(reply.get_string("state")!! == "paused" && reply.get_int("sequence")!! == sequence);
    }
    test.send("3 pause\n");
    assert(test.reply(3).get_int("sequence")!! == sequence);
    test.send("4 detach\n");
    test.reply(4); test.ended("controller_detached");
    test.complete("controller_detached");
}

fn void recorder_control_running_pause_request() @test
{
    RecorderControlTest test;
    defer test.close();
    test.start("pauseOnStart=false", preload: "1 pause\n");
    assert(test.reply(1).get_string("state")!! == "running");
    test.stopped("pause");
    test.send("2 continue\n3 continue\n");
    test.reply(2); test.reply(3, false);
    test.ended("vm_exit");
    test.complete("vm_exit");
}

fn void recorder_control_rejects_non_private_descriptors() @test
{
    recorder_test_library();
    String filename = recorder_test_path();
    defer (void)file::delete(filename);
    TcpServerSocket listener = tcp::listen("127.0.0.1", 0, 1)!!;
    defer (void)listener.close();
    TcpSocket internet = tcp::connect("127.0.0.1", listener.local_port()!!, time::SEC)!!;
    defer (void)internet.close();
    assert(libc::fcntl((int)internet.sock, 2, 0) == 0);
    String output = recorder_test_run(string::tformat("output=%s,include=recording/,controlFd=%s",
        filename, (int)internet.sock), success: false);
    assert(test_contains(output, "invalid inherited control socket"));
    assert(!file::exists(filename));

    String existing = recorder_test_path();
    defer (void)file::delete(existing);
    File regular = file::open(existing, "w")!!;
    defer (void)regular.close();
    int descriptor = libc::fileno(regular.file);
    assert(libc::fcntl(descriptor, 2, 0) == 0);
    output = recorder_test_run(string::tformat("output=%s,include=recording/,controlFd=%s", filename, descriptor), success: false);
    assert(test_contains(output, "invalid inherited control socket"));
    assert(!file::exists(filename));
}

fn void recorder_control_can_release_target_during_shutdown() @test
{
    RecorderControlTest test;
    defer test.close();
    test.start("controlTimeoutMs=5000", mode: "shutdown");
    test.stopped("entry");
    int target = fixture_line("test/fixtures/recording/Recording.kt", "CONTROL_SHUTDOWN_WAIT");
    bool reached;
    for (int id = 1; id <= 100; id++)
    {
        test.send(string::tformat("%s step\n", id));
        test.reply(id); test.stopped("step");
        String text = (String)file::load_temp(test.filename)!!;
        String[] lines = text.trim().tsplit("\n");
        Object* position = lines[^1].tparse_json(json::JsonFlavor.JSON)!!;
        Object* frame = position.get("frames")!!.get_at(0);
        if (frame.get_int("line")!! == target) { reached = true; break; }
    }
    assert(reached, "Did not reach shutdown worker fixture pause");
    // HotSpot can wait for an outstanding JVMTI callback before delivering
    // VMDeath. The controller must remain responsive and be able to release
    // the callback, rather than waiting for an end event that cannot arrive.
    assert(test_jvm_banner(&test.vm) == "CONTROL SHUTDOWN");
    test.send("101 detach\n");
    test.reply(101); test.ended("controller_detached");
    test.complete("controller_detached", "");
}
