module kodap;

import libc;
import std::io, std::io::path, std::net, std::time, std::time::clock;
import std::os::process, std::os::posix, std::os::env;
import std::encoding::json;
import std::collections::object, std::collections::list;

fn Process? Dap.spawn_gradle(&self, String[] command)
{
    String? old = env::tget_var("JAVA_HOME");
    bool existed;
    String saved;
    if (try old) { existed = true; saved = old; }
    if (self.gradle_java_home != "" && !env::set_var("JAVA_HOME", self.gradle_java_home)) return LAUNCH_FAILED~;
    defer if (self.gradle_java_home != "")
    {
        if (existed) { (void)env::set_var("JAVA_HOME", saved); }
        else { (void)libc::unsetenv("JAVA_HOME"); }
    }
    return process::spawn(command, SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT);
}

fn List{String} Dap.gradle_command(&self, String mode, bool test)
{
    List{String} command;
    command.tinit();
    command.push_all({self.gradle_executable, "--console=plain", "--no-configuration-cache", "--no-parallel",
        "--init-script", self.gradle_init, mode == "export" ? "_kodapExport" : self.gradle_task,
        string::tformat("-PkodapMode=%s", mode), string::tformat("-PkodapKind=%s", test ? "test" : "application"),
        string::tformat("-PkodapTarget=%s", self.gradle_task), string::tformat("-PkodapOutput=%s", self.gradle_metadata),
        string::tformat("-PkodapSelection=%s", self.gradle_selection)});
    return command;
}

fn void? Dap.prepare_gradle(&self, Object* args, bool test, String[] selectors)
{
    self.gradle_executable = args.get_string("gradle")!;
    self.gradle_init = args.get_string("gradleInit")!;
    self.gradle_task = args.get_string("gradleTask")!;
    if (!self.gradle_task.starts_with(":")) return INVALID_DAP~;
    if (args.has_key("gradleJavaHome")) self.gradle_java_home = (String)args.get_string("gradleJavaHome")!.to_absolute_path(tmem)!;
    foreach (selector : selectors) if (test_contains_wildcard(selector)) return INVALID_DAP~;
    String directory = string::tformat("%s/.gradle/kodap", (String)path::tcwd()!);
    path::mkdir((Path)directory, recursive: true)!;
    self.gradle_metadata = string::tformat("%s/launch-%s.json", directory, posix::getpid());
    self.gradle_selection = string::tformat("%s/selection-%s.json", directory, posix::getpid());
    Object* selection = obj();
    Object* selected = arr(); foreach (selector : selectors) selected.push(selector);
    selection.set("selectors", selected);
    if (args.has_key("args"))
    {
        Object* values = args.get("args")!;
        if (!values.is_array()) return INVALID_DAP~;
        for (sz i = 0; i < values.len(); i++) values.get_string_at(i)!;
        selection.set("arguments", values);
    }
    if (args.has_key("vmArgs"))
    {
        Object* values = args.get("vmArgs")!;
        if (!values.is_array()) return INVALID_DAP~;
        for (sz i = 0; i < values.len(); i++) values.get_string_at(i)!;
        selection.set("vmArgs", values);
    }
    String text = json::marshal(tmem, selection);
    {
        File selection_file = file::open(self.gradle_selection, "w")!;
        defer (void)selection_file.close();
        selection_file.chmod(FilePermission.USER_READ | FilePermission.USER_WRITE)!;
        if (selection_file.write((char[])text)! != text.len) return BUILD_FAILED~;
    }
    self.output(string::tformat("Preparing Gradle target %s...\n", self.gradle_task), "console")!;
    List{String} command = self.gradle_command("export", test);
    Process build = self.spawn_gradle(command.array_view())!;
    defer
    {
        if (build.is_running() ?? false) (void)build.terminate();
        (void)build.join(); (void)build.destroy();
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
    if (build.join()! != 0) return BUILD_FAILED~;
    String payload = (String)file::load_temp(self.gradle_metadata)!;
    Object* info = payload.tparse_json(json::JsonFlavor.JSON)!;
    if (info.get_int("version")! != 1 || info.get_string("task")! != self.gradle_task
        || info.get_string("kind")! != (test ? "test" : "application")) return INVALID_LAUNCH_INFO~;
    Object* directories = info.get("classDirectories")!;
    Object* roots = info.get("sourceRoots")!;
    if (!directories.is_array() || !roots.is_array()) return INVALID_LAUNCH_INFO~;
    self.gradle_directories.tinit(); self.gradle_roots.tinit();
    for (sz i = 0; i < directories.len(); i++) self.gradle_directories.push(directories.get_string_at(i)!);
    for (sz i = 0; i < roots.len(); i++) self.gradle_roots.push(roots.get_string_at(i)!);
    (void)file::delete(self.gradle_metadata);
}

fn bool test_contains_wildcard(String value)
{
    if (try value.index_of("*")) return true;
    return false;
}

fn void Dap.stop_gradle(&self)
{
    if (self.active && self.debugger.client.connected)
    {
        char[4] code;
        char[]? reply = self.debugger.client.request(1, 10, &code);
        if (try reply) free(reply);
        self.active = false;
    }
    if (self.child.is_running() ?? false) (void)self.child.terminate();
}

fn int? Dap.finish_gradle(&self)
{
    Clock started = clock::now();
    while (self.child_output)
    {
        Duration remaining = 60 * time::SEC - started.mark().to_duration();
        if (remaining <= time::DURATION_ZERO) return REQUEST_TIMEOUT~;
        Poll[1] polls = {{ .socket = (NativeSocket)libc::fileno(self.child.stdout_file), .events = PollSubscribe.ANY_READ }};
        if (net::poll(&polls, remaining)! == 0) return REQUEST_TIMEOUT~;
        char[8192] buffer;
        sz n = libc::read(libc::fileno(self.child.stdout_file), &buffer, buffer.len);
        if (n <= 0) { self.child_output = false; }
        else { self.output((String)buffer[:n])!; }
    }
    return self.child.join();
}

fn void Dap.cleanup_gradle(&self)
{
    if (self.gradle_selection != "") (void)file::delete(self.gradle_selection);
    if (self.gradle_metadata != "") (void)file::delete(self.gradle_metadata);
}
