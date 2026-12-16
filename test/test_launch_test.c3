module kodap;

import std::io::path;
import std::os::process;
import std::collections::object;

fn Object* DapTest.stop_or_terminated(&self)
{
    foreach (i, event : self.events)
    {
        String name = event.get_string("event")!!;
        if (name != "stopped" && name != "terminated") continue;
        self.events.remove_at(i);
        return event;
    }
    while (true)
    {
        Object* event = self.receive();
        assert(event.get_string("type")!! == "event");
        String name = event.get_string("event")!!;
        if (name == "stopped" || name == "terminated") return event;
        self.events.push(event);
    }
}

fn void kotlin_junit_debug_method_and_file() @test
{
    String root = (String)path::tcwd()!!;
    String directory = string::tformat("%s/examples/kotlin", root);
    String source = string::tformat("%s/test/Test.kt", directory);
    for (int file = 0; file < 2; file++)
    {
        DapTest test;
        test.input.tinit(); test.events.tinit();
        test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
            SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
        defer test_destroy(&test.adapter);
        test.request("initialize", obj());
        Object* launch = obj(); launch.set("cwd", directory); launch.set("nob", "./nob");
        launch.set("module", "sample"); launch.set("test", true);
        Object* selectors = arr();
        selectors.push(file ? "--select-class" : "--select-method");
        selectors.push(file ? "sample.PersonTest" : "sample.PersonTest#personRetainsNameAndAge");
        launch.set("testSelectors", selectors);
        test.request("launch", launch);
        Object* points = test.points(source, {10, 18});
        uint first = points.get_at(0).get_uint("id")!!;
        uint second = points.get_at(1).get_uint("id")!!;
        test.request("configurationDone", obj());
        bool seen_first, seen_second;
        while (true)
        {
            Object* event = test.stop_or_terminated();
            if (event.get_string("event")!! == "terminated") break;
            Object* body = event.get("body")!!;
            uint id = body.get("hitBreakpointIds")!!.get_uint_at(0)!!;
            if (id == first) { assert(!seen_first); seen_first = true; }
            else { assert(file && id == second && !seen_second); seen_second = true; }
            Object* frame = test.stack_page(body.get_int("threadId")!!).get("stackFrames")!!.get_at(0);
            assert(frame.get("source")!!.get_string("path")!! == source);
            Object* locals = test.children(test.local_reference(frame.get_int("id")!!));
            String name = id == first ? "person" : "original";
            Object* person = named_variable(locals, name);
            assert(person != null);
            Object* fields = test.children(person.get_int("variablesReference")!!);
            assert(named_variable(fields, "name").get_string("value")!! == "\"Robin\"");
            test.request("continue", obj());
        }
        assert(seen_first && (file ? seen_second : !seen_second));
        assert(test.adapter.join()!! == 0);
    }
}

fn void junit_launch_rejects_missing_or_broad_selectors() @test
{
    String root = (String)path::tcwd()!!;
    DapTest test;
    test.input.tinit(); test.events.tinit();
    test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
        SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
    defer test_destroy(&test.adapter);
    test.request("initialize", obj());
    Object* launch = obj(); launch.set("nob", "./nob"); launch.set("module", "sample"); launch.set("test", true);
    launch.set("cwd", string::tformat("%s/examples/kotlin", root));
    Object* selectors = arr(); launch.set("testSelectors", selectors);
    test.request("launch", launch, false);
    selectors.push("--scan-class-path"); selectors.push(".");
    test.request("launch", launch, false);
    selectors = arr(); selectors.push("--select-class"); selectors.push("sample.PersonTest");
    launch.set("testSelectors", selectors);
    Object* broad = arr(); broad.push("--scan-class-path"); launch.set("args", broad);
    test.request("launch", launch, false);
    launch.set("args", arr());
    launch.set("test", false);
    test.request("launch", launch, false);
}
