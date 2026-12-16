module kodap;

import std::io, std::io::path, std::time;
import std::os::process;
import std::encoding::json;
import std::collections::object;

fn Object* launch_metadata_fixture()
{
    String text = `{"version":1,"module":"app","java":"/jdk with spaces/bin/java",
        "mainClass":"example.Main","workingDirectory":"/project",
        "classPath":["/classes with spaces","/dep\"quoted.jar"],
        "classDirectories":["/classes with spaces"],"sourceRoots":["/src"]}`;
    return text.tparse_json()!!;
}

fn bool invalid_launch_metadata(Object* info)
{
    if (catch read_nob_launch(info, "app")) return true;
    return false;
}

fn void nob_launch_metadata_validation() @test
{
    Object* info = launch_metadata_fixture();
    NobLaunch launch = read_nob_launch(info, "app")!!;
    assert(launch.java == "/jdk with spaces/bin/java");
    assert(launch.class_path == "/classes with spaces:/dep\"quoted.jar");
    assert(launch.main_class == "example.Main");
    assert(launch.class_directories.len() == 1 && launch.source_roots.len() == 1);
    info.set("version", 2); assert(invalid_launch_metadata(info));
    info = launch_metadata_fixture(); info.set("module", "other"); assert(invalid_launch_metadata(info));
    info = launch_metadata_fixture(); info.set("java", ""); assert(invalid_launch_metadata(info));
    info = launch_metadata_fixture(); info.set("mainClass", ""); assert(invalid_launch_metadata(info));
    info = launch_metadata_fixture(); info.set("classPath", arr()); assert(invalid_launch_metadata(info));
    info = launch_metadata_fixture(); info.set("sourceRoots", "not an array"); assert(invalid_launch_metadata(info));
    info = launch_metadata_fixture(); Object* roots = arr(); roots.push("");
    info.set("sourceRoots", roots); assert(invalid_launch_metadata(info));
}

fn bool json_paths_contain(Object* paths, String suffix)
{
    for (sz i = 0; i < paths.len(); i++) if (paths.get_string_at(i)!!.ends_with(suffix)) return true;
    return false;
}

fn void nob_classpath_launch_skips_jars_and_warm_compilation() @test
{
    String root = (String)path::tcwd()!!;
    String fixture = string::tformat("%s/test/fixtures/launch path", root);
    String source = string::tformat("%s/app/Runner.kt", fixture);
    String fat = string::tformat("%s/.nob/out/app/app-fat.jar", fixture);
    bool had_jar = path::is_file((Path)fat);
    Time jar_modified;
    if (had_jar) jar_modified = file::last_modified(fat)!!;
    Time app_modified;
    Time lib_modified;
    String app_class = string::tformat("%s/.nob/out/app/main/launchfixture/Runner.class", fixture);
    String lib_class = string::tformat("%s/.nob/out/lib/main/launchfixture/LibraryKt.class", fixture);
    for (int repeat = 0; repeat < 2; repeat++)
    {
        DapTest test;
        test.input.tinit(); test.events.tinit();
        test.adapter = process::spawn({string::tformat("%s/out/kodap", root), "--dap"},
            SpawnOptions.INHERIT_ENV, err: process::INHERIT)!!;
        defer test_destroy(&test.adapter);
        test.request("initialize", obj());
        Object* launch = obj();
        launch.set("cwd", fixture);
        launch.set("nob", string::tformat("%s/examples/kotlin/nob", root));
        launch.set("module", "app");
        Object* args = arr(); args.push("argument with spaces"); launch.set("args", args);
        Object* vm_args = arr(); vm_args.push("-Dkodap.launch.test=vm value"); launch.set("vmArgs", vm_args);
        test.request("launch", launch);
        int line = fixture_line(source, "LAUNCH_BREAK");
        test.points(source, {line});
        test.request("configurationDone", obj());
        int thread = test.wait_event("stopped").get_int("threadId")!!;
        Object* frames = test.stack_page(thread).get("stackFrames")!!;
        assert(frames.get_at(0).get_int("line")!! == line);
        assert(test_contains(frames.get_at(0).get_string("name")!!, "launchfixture.Runner.main"));
        Bytes output;
        output.tinit();
        String expected = "CLASSPATH_OK|dependency present|resource present|argument with spaces|vm value";
        while (!test_contains((String)output.array_view(), expected))
        {
            Object* event = test.wait_event("output");
            output.push_all((char[])event.get_string("output")!!);
        }
        test.request("continue", obj());
        test.wait_event("terminated");
        assert(test.adapter.join()!! == 0);

        String metadata_path = string::tformat("%s/.nob/launch/app.json", fixture);
        String text = (String)file::load_temp(metadata_path)!!;
        Object* info = text.tparse_json()!!;
        assert(info.get_string("mainClass")!! == "launchfixture.Runner");
        assert(path::is_file((Path)info.get_string("java")!!));
        Object* classpath = info.get("classPath")!!;
        assert(json_paths_contain(classpath, "/app/main"));
        assert(json_paths_contain(classpath, "/lib/main"));
        assert(json_paths_contain(classpath, "/kotlin-stdlib.jar"));
        assert(!json_paths_contain(classpath, "/provided/main"));
        assert(json_paths_contain(info.get("sourceRoots")!!, "/lib"));
        assert(!json_paths_contain(info.get("sourceRoots")!!, "/provided"));
        assert(path::is_file((Path)fat) == had_jar);
        if (had_jar) assert(file::last_modified(fat)!! == jar_modified);
        if (repeat == 0)
        {
            app_modified = file::last_modified(app_class)!!;
            lib_modified = file::last_modified(lib_class)!!;
        }
        else
        {
            assert(file::last_modified(app_class)!! == app_modified, "Warm launch recompiled unchanged application");
            assert(file::last_modified(lib_class)!! == lib_modified, "Warm launch recompiled unchanged dependency");
        }
    }
}
