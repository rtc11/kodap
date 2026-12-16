module kodap;

import std::io::path;
import std::os::process;
import std::collections::object;

fn void breakpoint_model_ids_and_file_ownership() @test
{
    Debugger debugger;
    debugger.init();
    defer debugger.free();
    uint first = debugger.add_breakpoint("/one.kt", "", 7)!!.id;
    uint second = debugger.add_breakpoint("/one.kt", "", 9)!!.id;
    uint other = debugger.add_breakpoint("/two.kt", "", 5)!!.id;
    assert(first != second && second != other && first != other);
    assert(debugger.add_breakpoint("/one.kt", "", 7)!!.id == first);
    assert(debugger.breakpoints.len() == 3);
    int[1] retained = {7};
    debugger.retain_source("/one.kt", &retained)!!;
    assert(debugger.find_breakpoint("/one.kt", 9) == null);
    assert(debugger.find_breakpoint("/one.kt", 7).id == first);
    assert(debugger.find_breakpoint("/two.kt", 5).id == other);
    uint replacement = debugger.add_breakpoint("/one.kt", "", 9)!!.id;
    assert(replacement > other);
    debugger.retain_source("/one.kt", {})!!;
    assert(debugger.breakpoints.len() == 1 && debugger.breakpoints[0].id == other);
}

fn void breakpoint_model_ignores_removed_events() @test
{
    Debugger debugger;
    debugger.init();
    defer debugger.free();
    Bytes body;
    body.tinit();
    body.put(0, 1); body.put(2, 4); // No suspension; two stale events.
    body.put(8, 1); body.put(40, 4); body.put(7, 8); body.put(1, 1);
    body.put(42, 8); body.put_text("LExample;"); body.put(3, 4);
    body.put(2, 1); body.put(41, 4); body.put(7, 8); body.put(1, 1);
    body.put(42, 8); body.put(43, 8); body.put(5, 8);
    debugger.client.object_size = 8;
    debugger.client.reference_size = 8;
    debugger.client.method_size = 8;
    Packet packet = { .command_set = 64, .command = 100, .body = body.array_view() };
    assert(!debugger.handle(packet)!!);
    assert(debugger.hit_breakpoints.is_empty());
}

fn void breakpoint_model_deduplicates_stop_ids() @test
{
    Debugger debugger;
    debugger.init();
    defer debugger.free();
    Breakpoint* point = debugger.add_breakpoint("/one.kt", "", 7)!!;
    uint id = point.id;
    point.bindings.push({ .request_id = 41 });
    point.bindings.push({ .request_id = 42 });
    debugger.client.object_size = 8;
    debugger.client.reference_size = 8;
    debugger.client.method_size = 8;
    Bytes body;
    body.tinit();
    body.put(2, 1); body.put(2, 4);
    for (uint request = 41; request <= 42; request++)
    {
        body.put(2, 1); body.put(request, 4); body.put(7, 8); body.put(1, 1);
        body.put(42, 8); body.put(43, 8); body.put(5, 8);
    }
    Packet packet = { .command_set = 64, .command = 100, .body = body.array_view() };
    debugger.quiet = true;
    assert(debugger.handle(packet)!!);
    assert(debugger.hit_breakpoints.len() == 1 && debugger.hit_breakpoints[0] == id);
    assert(debugger.stopped_thread == 7);
}

fn Object* DapTest.points(&self, String source_path, int[] lines)
{
    Object* args = obj();
    Object* source = obj();
    source.set("path", source_path);
    args.set("source", source);
    Object* points = arr();
    foreach (line : lines)
    {
        Object* point = obj();
        point.set("line", line);
        points.push(point);
    }
    args.set("breakpoints", points);
    return self.request("setBreakpoints", args).get("breakpoints")!!;
}

fn void DapTest.expect_stop(&self, uint id, String path, int line)
{
    Object* stopped = self.wait_event("stopped");
    assert(stopped.get_string("reason")!! == "breakpoint");
    Object* ids = stopped.get("hitBreakpointIds")!!;
    assert(ids.len() == 1 && ids.get_uint_at(0)!! == id);
    Object* args = obj();
    args.set("threadId", stopped.get_int("threadId")!!);
    Object* frames = self.request("stackTrace", args).get("stackFrames")!!;
    assert(frames.len() >= 1 && frames.get_at(0).get_int("line")!! == line);
    assert(frames.get_at(0).get("source")!!.get_string("path")!! == path);
    bool verified;
    foreach (event : self.events)
    {
        if (event.get_string("event")!! != "breakpoint") continue;
        Object* point = event.get("body")!!.get("breakpoint")!!;
        if (point.get_uint("id")!! == id && point.get_bool("verified")!!) verified = true;
    }
    // Already-loaded classes are verified synchronously in setBreakpoints;
    // pending classes must also produce their own changed event.
    assert(verified, "Missing per-breakpoint verification event");
}

fn void kotlin_multiple_breakpoints_across_files() @test
{
    String root = (String)path::tcwd()!!;
    String directory = string::tformat("%s/examples/kotlin", root);
    String main = string::tformat("%s/src/Main.kt", directory);
    String support = string::tformat("%s/src/Support.kt", directory);
    for (int repeat = 0; repeat < 2; repeat++)
    {
        DapTest test;
        test.input.tinit();
        test.events.tinit();
        test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
            SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
        defer test_destroy(&test.adapter);
        test.request("initialize", obj());
        Object* launch = obj();
        launch.set("cwd", directory); launch.set("nob", "./nob"); launch.set("module", "sample");
        test.request("launch", launch);
        Object* main_points = test.points(main, {7, 9});
        uint entry = main_points.get_at(0).get_uint("id")!!;
        uint original_end = main_points.get_at(1).get_uint("id")!!;
        Object* support_points = test.points(support, {5});
        uint original_support = support_points.get_at(0).get_uint("id")!!;
        assert(!support_points.get_at(0).get_bool("verified")!!);
        assert(entry != original_end && original_end != original_support);
        test.request("configurationDone", obj());
        test.expect_stop(entry, main, 7);

        main_points = test.points(main, {7, 15, 7});
        assert(main_points.get_at(0).get_uint("id")!! == entry);
        uint worker = main_points.get_at(1).get_uint("id")!!;
        assert(main_points.get_at(2).get_uint("id")!! == entry);
        assert(test.points(support, {}).len() == 0);
        support_points = test.points(support, {3, 5, 5});
        assert(!support_points.get_at(0).get_bool("verified")!!);
        uint facade = support_points.get_at(1).get_uint("id")!!;
        assert(facade != original_support && support_points.get_at(2).get_uint("id")!! == facade);
        assert(test.points(support, {5}).get_at(0).get_uint("id")!! == facade);

        // A rejected request must not mutate the existing file's breakpoints.
        Object* invalid = obj(); Object* source = obj(); source.set("path", main);
        invalid.set("source", source);
        Object* condition = obj(); condition.set("line", 7); condition.set("condition", "false");
        Object* valid = obj(); valid.set("line", 9);
        Object* points = arr(); points.push(valid); points.push(condition); invalid.set("breakpoints", points);
        test.request("setBreakpoints", invalid, false);
        test.request("continue", obj());
        test.expect_stop(worker, main, 15);

        // Clearing Main.kt must not clear the pending Support.kt breakpoint.
        assert(test.points(main, {}).len() == 0);
        test.request("continue", obj());
        test.expect_stop(facade, support, 5);
        main_points = test.points(main, {9});
        uint end = main_points.get_at(0).get_uint("id")!!;
        assert(end != original_end && main_points.get_at(0).get_bool("verified")!!);
        assert(test.points(main, {9}).get_at(0).get_uint("id")!! == end);
        assert(test.points(support, {}).len() == 0);
        test.request("continue", obj());
        Object* stopped = test.wait_event("stopped");
        assert(stopped.get("hitBreakpointIds")!!.get_uint_at(0)!! == end);
        Object* args = obj(); args.set("threadId", stopped.get_int("threadId")!!);
        Object* frames = test.request("stackTrace", args).get("stackFrames")!!;
        assert(frames.get_at(0).get_int("line")!! == 9);
        assert(frames.get_at(0).get("source")!!.get_string("path")!! == main);
        test.points(main, {});
        test.request("continue", obj());
        test.wait_event("terminated");
        assert(test.adapter.join()!! == 0);
    }
}
