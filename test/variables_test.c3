module kodap;

import std::io, std::io::path;
import std::os::process;
import std::collections::object, std::collections::list;

fn Object* named_variable(Object* variables, String name)
{
    for (sz i = 0; i < variables.len(); i++)
    {
        Object* variable = variables.get_at(i);
        if (variable.get_string("name")!! == name) return variable;
    }
    return null;
}

fn Object* DapTest.children(&self, int reference, int start = 0, int count = 0, String filter = "")
{
    Object* args = obj();
    args.set("variablesReference", reference);
    args.set("start", start); args.set("count", count);
    if (filter != "") args.set("filter", filter);
    return self.request("variables", args).get("variables")!!;
}

fn int DapTest.local_reference(&self, int frame)
{
    Object* args = obj(); args.set("frameId", frame);
    Object* scopes = self.request("scopes", args).get("scopes")!!;
    assert(scopes.len() == 1 && scopes.get_at(0).get_string("name")!! == "Locals");
    return scopes.get_at(0).get_int("variablesReference")!!;
}

fn void variable_value_decoding() @test
{
    char[24] bytes = {'B', 0xfc, 'S', 0xfb, 0x2e, 'I', 0xff, 0xff, 0xff, 0xff,
        'Z', 1, 'F', 0xbf, 0xa0, 0, 0, 's', 0, 0, 0, 42, 'C', 0};
    Cursor cursor = { .bytes = &bytes };
    assert(primitive_value(read_jvm_value(&cursor, 4)!!)!! == "-4");
    assert(primitive_value(read_jvm_value(&cursor, 4)!!)!! == "-1234");
    assert(primitive_value(read_jvm_value(&cursor, 4)!!)!! == "-1");
    assert(primitive_value(read_jvm_value(&cursor, 4)!!)!! == "true");
    assert(primitive_value(read_jvm_value(&cursor, 4)!!)!! == "-1.25");
    JvmValue reference = read_jvm_value(&cursor, 4)!!;
    assert(reference.tag == 's' && reference.bits == 42);
    bool failed;
    if (catch read_jvm_value(&cursor, 4)) failed = true;
    assert(failed, "Truncated char must fail");
    assert(jvm_type("[[Ljava/lang/String;")!! == "java.lang.String[][]");
    assert(jvm_type("I")!! == "int");
}

fn void variable_local_ranges_and_truncation() @test
{
    Bytes bytes;
    bytes.tinit(); bytes.put(0, 4); bytes.put(1, 4);
    bytes.put(5, 8); bytes.put_text("person"); bytes.put_text("Lsample/Person;");
    bytes.put(10, 4); bytes.put(2, 4);
    List{LocalVariable} slots = parse_local_table(bytes.array_view())!!;
    assert(slots.len() == 1 && slots[0].slot == 2);
    LocalVariable local = slots[0];
    assert(!local_is_live(&local, 4) && local_is_live(&local, 5));
    assert(local_is_live(&local, 14) && !local_is_live(&local, 15));
    for (sz i = 0; i < bytes.len(); i++)
    {
        bool failed;
        if (catch parse_local_table(bytes.array_view()[:i])) failed = true;
        assert(failed);
    }
}

fn void variable_handles_are_stop_scoped() @test
{
    Dap adapter;
    adapter.variable_references.init(mem);
    defer adapter.variable_references.free();
    bool failed;
    if (catch adapter.variable_reference(OBJECT, object_id: 42)) failed = true;
    assert(failed);
    adapter.stopped = true;
    int id = adapter.variable_reference(OBJECT, object_id: 42)!!;
    assert(adapter.variable_reference(OBJECT, object_id: 42)!! == id);
    int array = adapter.variable_reference(ARRAY, object_id: 43, length: 205)!!;
    assert(array != id);
    assert(adapter.variable_reference(ARRAY, object_id: 43, offset: 100, length: 205)!! != array);
    adapter.variable_references.clear();
    assert(adapter.variable_handle(id) == null);
    assert(adapter.variable_reference(OBJECT, object_id: 42)!! > array);
    adapter.stopped = false;
    assert(adapter.variable_handle(id) == null);
}

fn void unavailable_locals_are_explicit() @test
{
    Dap adapter;
    adapter.frames.init(mem); adapter.local_tables.init(mem);
    defer adapter.frames.free(); defer adapter.local_tables.free();
    adapter.stopped = true;
    adapter.frames.push({ .id = 1, .thread = 7, .jvm_id = 42, .class_id = 9, .method_id = 10, .native = true });
    Object* variables = adapter.local_variables(1, 0, 0)!!;
    assert(variables.len() == 1 && test_contains(variables.get_at(0).get_string("value")!!, "Native"));
    adapter.frames.get_ref(0).native = false;
    LocalTable table = { .class_id = 9, .method_id = 10 };
    table.slots.tinit(); adapter.local_tables.push(table);
    variables = adapter.local_variables(1, 0, 0)!!;
    assert(variables.len() == 1 && test_contains(variables.get_at(0).get_string("value")!!, "No local-variable"));
}

fn void kotlin_read_only_variables_objects_and_arrays() @test
{
    String root = (String)path::tcwd()!!;
    String fixture = string::tformat("%s/test/fixtures/variables/Variables.kt", root);
    String jar = string::tformat("%s/out/variables-fixture.jar", root);
    assert(process::run({"kotlinc", fixture, "-include-runtime", "-d", jar}, SpawnOptions.INHERIT_ENV,
        out: process::bind(2), err: process::bind(2))!! == 0);
    DapTest test;
    test.input.tinit(); test.events.tinit();
    test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
        SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
    defer test_destroy(&test.adapter);
    test.request("initialize", obj());
    Object* launch = obj(); launch.set("jar", jar); launch.set("mainClass", "variablefixture.VariablesKt");
    launch.set("sourcePath", fixture); Object* roots = arr(); roots.push(fixture); launch.set("sourceRoots", roots);
    test.request("launch", launch);
    int before = fixture_line(fixture, "INSPECTION_BREAK");
    int after = fixture_line(fixture, "INSPECTION_AFTER");
    test.points(fixture, {before, after});
    test.request("configurationDone", obj());
    int thread = test.wait_event("stopped").get_int("threadId")!!;
    Object* frame = test.stack_page(thread).get("stackFrames")!!.get_at(0);
    int reference = test.local_reference(frame.get_int("id")!!);
    assert(test.local_reference(frame.get_int("id")!!) == reference);
    Object* locals = test.children(reference);
    assert(named_variable(locals, "nothing").get_string("value")!! == "null");
    assert(named_variable(locals, "flag").get_string("value")!! == "true");
    assert(named_variable(locals, "byteValue").get_string("value")!! == "-4");
    assert(named_variable(locals, "shortValue").get_string("value")!! == "-1234");
    assert(named_variable(locals, "intValue").get_string("value")!! == "-12345");
    assert(named_variable(locals, "longValue").get_string("value")!! == "-9223372036854");
    assert(named_variable(locals, "floatValue").get_string("value")!! == "-1.25");
    assert(named_variable(locals, "doubleValue").get_string("value")!! == "2.5");
    assert(named_variable(locals, "charValue").get_string("value")!! == "'\\u03a9'");
    assert(named_variable(locals, "text").get_string("value")!! == "\"Robin 🌍\\n\"");
    assert(named_variable(locals, "longText").get_string("value")!!.ends_with("<truncated>"));
    assert(named_variable(locals, "longText").get_string("value")!!.len < 4200);
    int person = named_variable(locals, "person").get_int("variablesReference")!!;
    assert(person > 0);
    Object* fields = test.children(person);
    assert(named_variable(fields, "name").get_string("value")!! == "\"Robin\"");
    assert(named_variable(fields, "age").get_string("value")!! == "30");
    assert(named_variable(fields, "inherited").get_string("value")!! == "7");
    assert(named_variable(fields, "computed") == null);
    assert(named_variable(fields, "self").get_int("variablesReference")!! == person);
    assert(test.children(person, filter: "indexed").len() == 0);
    assert(test.children(person, count: 1).len() == 1);
    int ints = named_variable(locals, "ints").get_int("variablesReference")!!;
    assert(named_variable(locals, "ints").get_int("indexedVariables")!! == 205);
    Object* first = test.children(ints);
    assert(first.len() == 101 && first.get_at(0).get_string("value")!! == "-1");
    assert(first.get_at(99).get_string("value")!! == "98");
    int more = first.get_at(100).get_int("variablesReference")!!;
    Object* next = test.children(more);
    assert(next.len() == 101 && next.get_at(0).get_string("name")!! == "[100]");
    Object* tail = test.children(next.get_at(100).get_int("variablesReference")!!);
    assert(tail.len() == 5 && tail.get_at(4).get_string("name")!! == "[204]");
    assert(test.children(ints, 100, 2).len() == 2);
    assert(test.children(ints, 300, 2).len() == 0);
    assert(test.children(ints, filter: "named").len() == 0);
    assert(named_variable(locals, "empty").get_int("variablesReference")!! == 0);
    Object* objects = test.children(named_variable(locals, "objects").get_int("variablesReference")!!);
    assert(objects.len() == 4);
    assert(objects.get_at(0).get_int("variablesReference")!! == person);
    assert(objects.get_at(1).get_string("value")!! == "\"Robin 🌍\\n\"");
    assert(objects.get_at(2).get_string("value")!! == "null");
    assert(objects.get_at(3).get_int("variablesReference")!! == ints);
    Object* invalid = obj(); invalid.set("variablesReference", ints); invalid.set("start", -1);
    test.request("variables", invalid, false);
    invalid.set("start", 0); invalid.set("count", 1001); test.request("variables", invalid, false);
    test.request("continue", obj());
    thread = test.wait_event("stopped").get_int("threadId")!!;
    frame = test.stack_page(thread).get("stackFrames")!!.get_at(0);
    assert(frame.get_int("line")!! == after, "Read-only inspection check failed in target JVM");
    invalid = obj(); invalid.set("variablesReference", reference); test.request("variables", invalid, false);
    invalid.set("variablesReference", person); test.request("variables", invalid, false);
    int refreshed = test.local_reference(frame.get_int("id")!!);
    assert(refreshed != reference);
    assert(named_variable(test.children(refreshed), "person").get_int("variablesReference")!! != person);
    test.request("continue", obj()); test.wait_event("terminated");
    assert(test.adapter.join()!! == 0);
}
