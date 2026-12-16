module kodap;
import libc;

import std::io, std::io::path, std::os::process, std::os::posix;
import std::os::env;
import std::collections::object;

fn void DapTest.start_gradle(&self, String task, bool test = false, String[] selectors = {})
{
    String root = (String)path::tcwd()!!;
    self.input.tinit(); self.events.tinit();
    self.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
        SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
    self.request("initialize", obj());
    Object* launch = obj();
    launch.set("cwd", string::tformat("%s/test/fixtures/gradle", root));
    launch.set("gradle", "./gradlew"); launch.set("gradleTask", task);
    launch.set("gradleInit", string::tformat("%s/integrations/gradle/kodap.gradle", root));
    if (test)
    {
        launch.set("test", true);
        Object* selected = arr(); foreach (selector : selectors) selected.push(selector);
        launch.set("testSelectors", selected);
    }
    else { Object* args = arr(); args.push("argument with spaces"); launch.set("args", args); }
    self.request("launch", launch);
}

fn int gradle_fixture_pid(String name)
{
    String text = (String)file::load_temp(string::tformat("test/fixtures/gradle/app/build/kodap-%s.pid", name))!!;
    return text.trim().to_int()!!;
}

fn void gradle_application_and_dependency_breakpoints() @test
{
    String root = (String)path::tcwd()!!;
    String main = string::tformat("%s/test/fixtures/gradle/app/src/main/kotlin/Main.kt", root);
    String library = string::tformat("%s/test/fixtures/gradle/lib/src/main/kotlin/Library.kt", root);
    DapTest test;
    test.start_gradle(":app:run");
    defer test_destroy(&test.adapter);
    int main_line = fixture_line(main, "APP_BREAK");
    int lib_line = fixture_line(library, "LIB_BREAK");
    test.points(main, {main_line}); test.points(library, {lib_line});
    test.request("configurationDone", obj());
    for (int i = 0; i < 2; i++)
    {
        int thread = test.wait_event("stopped").get_int("threadId")!!;
        Object* frame = test.stack_page(thread).get("stackFrames")!!.get_at(0);
        assert(frame.get("source")!!.get_string("path")!! == (i ? library : main));
        Object* locals = test.children(test.local_reference(frame.get_int("id")!!));
        Object* person = named_variable(locals, "person"); assert(person != null);
        assert(named_variable(test.children(person.get_int("variablesReference")!!), "name").get_string("value")!! == "\"Robin\"");
        test.request("continue", obj());
    }
    test.wait_event("terminated");
    assert(test.wait_event("exited").get_int("exitCode")!! == 0);
    Bytes output;
    output.tinit();
    foreach (event : test.events)
    {
        if (event.get_string("event")!! == "output") output.push_all((char[])event.get("body")!!.get_string("output")!!);
    }
    assert(test_contains((String)output.array_view(), "task settings preserved: argument with spaces"), "Gradle JVM options/explicit application arguments were lost");
    assert(test.adapter.join()!! == 0);
    assert(posix::kill((Pid_t)gradle_fixture_pid("app"), 0) != 0, "Gradle application survived normal shutdown");
}

fn void gradle_method_and_file_test_selection() @test
{
    String root = (String)path::tcwd()!!;
    String source = string::tformat("%s/test/fixtures/gradle/app/src/test/kotlin/PersonTest.kt", root);
    int first = fixture_line(source, "TEST_FIRST");
    int second = fixture_line(source, "TEST_SECOND");
    for (int mode = 0; mode < 3; mode++)
    {
        DapTest test;
        if (mode == 2) { test.start_gradle(":app:test", true, {"--select-class", "gradlefixture.PersonTest"}); }
        else { test.start_gradle(":app:test", true, {"--select-method", mode ? "gradlefixture.PersonTest#second with spaces" : "gradlefixture.PersonTest#first"}); }
        defer test_destroy(&test.adapter);
        test.points(source, {first, second}); test.request("configurationDone", obj());
        bool seen_first, seen_second;
        while (true)
        {
            Object* event = test.stop_or_terminated();
            if (event.get_string("event")!! == "terminated") break;
            Object* frame = test.stack_page(event.get("body")!!.get_int("threadId")!!).get("stackFrames")!!.get_at(0);
            int line = frame.get_int("line")!!;
            if (line == first) { assert(mode != 1 && !seen_first); seen_first = true; }
            else { assert(line == second && mode != 0 && !seen_second); seen_second = true; }
            assert(frame.get("source")!!.get_string("path")!! == source);
            assert(named_variable(test.children(test.local_reference(frame.get_int("id")!!)), "person") != null);
            test.request("continue", obj());
        }
        assert((mode == 1 || seen_first) && (mode == 0 || seen_second));
        assert(test.wait_event("exited").get_int("exitCode")!! == 0);
        assert(test.adapter.join()!! == 0);
        assert(posix::kill((Pid_t)gradle_fixture_pid("test"), 0) != 0, "Gradle test worker survived shutdown");
    }
}

fn void gradle_termination_stops_target_jvm() @test
{
    String root = (String)path::tcwd()!!;
    String source = string::tformat("%s/test/fixtures/gradle/app/src/main/kotlin/Main.kt", root);
    DapTest test; test.start_gradle(":app:run");
    defer test_destroy(&test.adapter);
    test.points(source, {fixture_line(source, "APP_BREAK")}); test.request("configurationDone", obj());
    test.wait_event("stopped");
    int pid = gradle_fixture_pid("app"); assert(posix::kill((Pid_t)pid, 0) == 0);
    test.request("terminate", obj()); test.wait_event("terminated");
    assert(test.adapter.join()!! == 0);
    assert(posix::kill((Pid_t)pid, 0) != 0, "Terminating the Gradle client left its target JVM alive");
}

fn void gradle_java_home_is_spawn_local() @test
{
    String before = env::tget_var("JAVA_HOME") ?? "";
    Dap adapter;
    adapter.gradle_java_home = "/kodap/child-only-jdk";
    Process child = adapter.spawn_gradle({"/usr/bin/env"})!!;
    defer test_destroy(&child);
    String output = test_capture(&child);
    assert(child.join()!! == 0);
    assert(test_contains(output, "JAVA_HOME=/kodap/child-only-jdk"));
    assert((env::tget_var("JAVA_HOME") ?? "") == before);
}

fn void gradle_rejects_non_jvm_task() @test
{
    String root = (String)path::tcwd()!!;
    DapTest test;
    test.input.tinit(); test.events.tinit();
    test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
        SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
    defer test_destroy(&test.adapter);
    test.request("initialize", obj());
    Object* launch = obj(); launch.set("cwd", string::tformat("%s/test/fixtures/gradle", root));
    launch.set("gradle", "./gradlew"); launch.set("gradleTask", ":app:classes");
    launch.set("gradleInit", string::tformat("%s/integrations/gradle/kodap.gradle", root));
    test.request("launch", launch, false);
    test.request("disconnect", obj()); test.wait_event("terminated");
    assert(test.adapter.join()!! == 0);
}
