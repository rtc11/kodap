module kodap;

import libc;
import std::io, std::io::path, std::net, std::time, std::time::clock;
import std::os::process;
import std::encoding::json;
import std::collections::object, std::collections::list;

excuse INVALID_LAUNCH_INFO;

struct NobLaunch
{
    String java;
    String main_class;
    String class_path;
    String working_directory;
    List{String} class_directories;
    List{String} source_roots;
    List{String} arguments;
}

fn NobLaunch? read_nob_launch(Object* info, String module_name)
{
    if (!info.is_map() || info.get_int("version")! != 1 || info.get_string("module")! != module_name) return INVALID_LAUNCH_INFO~;
    NobLaunch launch;
    launch.java = info.get_string("java")!;
    launch.main_class = info.get_string("mainClass")!;
    launch.working_directory = info.get_string("workingDirectory")!;
    if (launch.java == "" || launch.main_class == "" || launch.working_directory == "") return INVALID_LAUNCH_INFO~;
    Object* paths = info.get("classPath")!;
    if (!paths.is_array() || paths.len() == 0) return INVALID_LAUNCH_INFO~;
    Bytes classpath;
    classpath.tinit();
    for (sz i = 0; i < paths.len(); i++)
    {
        String path = paths.get_string_at(i)!;
        if (path == "") return INVALID_LAUNCH_INFO~;
        if (i) classpath.push(':');
        classpath.push_all((char[])path);
    }
    launch.class_path = (String)classpath.array_view();
    Object* directories = info.get("classDirectories")!;
    Object* roots = info.get("sourceRoots")!;
    if (!directories.is_array() || !roots.is_array()) return INVALID_LAUNCH_INFO~;
    launch.class_directories.tinit(); launch.source_roots.tinit();
    launch.arguments.tinit();
    if (info.has_key("arguments"))
    {
        Object* arguments = info.get("arguments")!;
        if (!arguments.is_array()) return INVALID_LAUNCH_INFO~;
        for (sz i = 0; i < arguments.len(); i++) launch.arguments.push(arguments.get_string_at(i)!);
    }
    for (sz i = 0; i < directories.len(); i++)
    {
        String path = directories.get_string_at(i)!;
        if (path == "") return INVALID_LAUNCH_INFO~;
        launch.class_directories.push(path);
    }
    for (sz i = 0; i < roots.len(); i++)
    {
        String path = roots.get_string_at(i)!;
        if (path == "") return INVALID_LAUNCH_INFO~;
        launch.source_roots.push(path);
    }
    return launch;
}

fn NobLaunch? Dap.prepare_nob(&self, String executable, String module_name, bool test = false)
{
    self.output("Checking Kotlin compilation with nob (no jar packaging)...\n", "console")!;
    String command = test ? "test-launch-info" : "launch-info";
    Process build = process::spawn({executable, command, module_name},
        SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!;
    defer
    {
        if (build.is_running() ?? false) (void)build.terminate();
        (void)build.join();
        (void)build.destroy();
    }
    Clock started = clock::now();
    while (true)
    {
        Duration remaining = 300 * time::SEC - started.mark().to_duration();
        if (remaining <= time::DURATION_ZERO) return REQUEST_TIMEOUT~;
        Poll[1] polls = {{ .socket = (NativeSocket)libc::fileno(build.stdout_file), .events = PollSubscribe.ANY_READ }};
        if (net::poll(&polls, remaining)! == 0) return REQUEST_TIMEOUT~;
        char[8192] buffer;
        sz n = libc::read(libc::fileno(build.stdout_file), &buffer, buffer.len);
        if (n < 0) return BUILD_FAILED~;
        if (n == 0) break;
        self.output((String)buffer[:n], "console")!;
    }
    if (build.join()! != 0)
    {
        self.output(string::tformat("nob %s failed; see build output above. Update older copied launchers if this command is missing.\n", command), "stderr")!;
        return BUILD_FAILED~;
    }
    String filename = test ? string::tformat(".nob/launch/test/%s.json", module_name) : string::tformat(".nob/launch/%s.json", module_name);
    String text = (String)file::load_temp(filename)!;
    Object* metadata = text.tparse_json(json::JsonFlavor.JSON)!;
    NobLaunch launch = read_nob_launch(metadata, module_name)!;
    if (test && (metadata.get_string("kind")! != "test" || launch.main_class != "org.junit.platform.console.ConsoleLauncher"
        || launch.arguments.is_empty() || launch.arguments[0] != "execute")) return INVALID_LAUNCH_INFO~;
    if (launch.working_directory != (String)path::tcwd()!) return INVALID_LAUNCH_INFO~;
    return launch;
}
