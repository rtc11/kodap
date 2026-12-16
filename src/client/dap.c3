module kodap;

import libc;
import std::io, std::io::path, std::net, std::time, std::time::clock;
import std::os::process;
import std::encoding::json;
import std::collections::object, std::collections::list;

excuse { INVALID_DAP, BUILD_FAILED, LAUNCH_FAILED }

// POSIX stdio transport. Only DAP messages are written to stdout.
struct Dap
{
    Debugger debugger;
    Bytes input;
    Process child;
    bool owns_child;
    bool active;
    bool configured;
    bool stopped;
    bool done;
    bool child_output;
    bool detach_child;
    uint sequence;
    List{ulong} threads;
    String class_name;
    String source_path;
    List{CompiledClass} class_index;
    List{SourceDocument} sources;
    List{FrameHandle} frames;
    List{StackClass} stack_classes;
    int next_frame_id;
    List{VariableReference} variable_references;
    int next_variable_reference;
    List{LocalTable} local_tables;
    List{InspectType} inspect_types;
    bool gradle_session;
    String gradle_executable;
    String gradle_init;
    String gradle_task;
    String gradle_java_home;
    String gradle_metadata;
    String gradle_selection;
    List{String} gradle_directories;
    List{String} gradle_roots;
}

fn Object* obj() => object::new_obj(tmem);
fn Object* arr() => object::new_array(tmem);

fn Object* breakpoint_object(Breakpoint* point)
{
    Object* result = obj();
    result.set("id", point.id);
    result.set("line", point.line);
    result.set("verified", !point.bindings.is_empty());
    Object* source = obj();
    source.set("path", point.source_path);
    result.set("source", source);
    if (point.message != "") { result.set("message", point.message); }
    else if (point.bindings.is_empty()) { result.set("message", "Pending JVM class preparation"); }
    return result;
}

struct DesiredBreakpoint
{
    int line;
    String class_name;
    String message;
}

fn Object*? Dap.set_breakpoints(&self, Object* args)
{
    if (!self.active) return INVALID_DAP~;
    Object* source = args.get("source")!;
    String filename = source.get_string("path")!;
    String source_path = (String)filename.to_absolute_path(tmem)!;
    Object* requested = args.get("breakpoints")!;
    if (!requested.is_array()) return INVALID_DAP~;
    List{DesiredBreakpoint} desired;
    desired.tinit();
    List{int} lines;
    lines.tinit();
    // Validate the entire request before mutating JVM requests. Unsupported
    // conditions must not silently clear previously installed breakpoints.
    for (sz i = 0; i < requested.len(); i++)
    {
        Object* point = requested.get_at(i);
        if (!point.is_map()) return INVALID_DAP~;
        int line = point.get_int("line")!;
        if (line < 1 || point.has_key("condition") || point.has_key("hitCondition") || point.has_key("logMessage")) return INVALID_DAP~;
        DesiredBreakpoint entry = { .line = line };
        if (!self.class_index.is_empty())
        {
            String? resolved = class_for_line(&self.class_index, source_path, line);
            if (catch err = resolved) { entry.message = string::tformat("Cannot resolve this source line: %s", err); }
            else { entry.class_name = resolved; }
        }
        else if (self.source_path == "" || self.source_path == source_path) { entry.class_name = self.class_name; }
        if (entry.class_name == "" && entry.message == "") entry.message = "No compiled JVM location for this source line. Choose an executable line.";
        desired.push(entry);
        lines.push(line);
    }
    register_source(&self.sources, source_path);
    self.debugger.retain_source(source_path, lines.array_view())!;
    Object* results = arr();
    foreach (entry : desired)
    {
        Breakpoint* point = self.debugger.add_breakpoint(source_path, entry.class_name, entry.line, entry.message)!;
        point.reported_verified = !point.bindings.is_empty();
        results.push(breakpoint_object(point));
    }
    Object* body = obj();
    body.set("breakpoints", results);
    return body;
}

// Returns null until a complete Content-Length frame is buffered.
fn Object*? take_dap(Bytes* input)
{
    String data = (String)input.array_view();
    sz? boundary = data.index_of("\r\n\r\n");
    if (catch boundary)
    {
        if (data.len > 8192) return INVALID_DAP~;
        return null;
    }
    if (boundary > 8192) return INVALID_DAP~;
    sz length = -1;
    foreach (header : data[:boundary].tsplit("\r\n"))
    {
        String[] parts = header.tsplit(":", 2);
        if (parts.len == 2 && parts[0].to_lower_tcopy() == "content-length")
        {
            if (length != -1) return INVALID_DAP~;
            length = parts[1].trim().to_int()!;
        }
    }
    if (length < 0 || length > MAX_PACKET) return INVALID_DAP~;
    sz end = boundary + 4 + length;
    if (data.len < end) return null;
    String payload = data[boundary + 4: length];
    Object* request = payload.tparse_json(json::JsonFlavor.JSON)!;
    if (!request.is_map()) return INVALID_DAP~;
    mem::move(input.entries, input.entries + end, input.size - end);
    input.size -= end;
    return request;
}

fn void? stdout_write(String value)
{
    sz offset;
    while (offset < value.len)
    {
        sz n = libc::write(1, value.ptr + offset, (usz)(value.len - offset));
        if (n <= 0) return DISCONNECTED~;
        offset += n;
    }
}

fn void? Dap.send(&self, Object* message)
{
    message.set("seq", ++self.sequence);
    String payload = json::marshal(tmem, message);
    stdout_write(string::tformat("Content-Length: %s\r\n\r\n%s", payload.len, payload))!;
}

fn void? Dap.event(&self, String name, Object* body)
{
    Object* message = obj();
    message.set("type", "event");
    message.set("event", name);
    message.set("body", body);
    self.send(message)!;
}

fn void? Dap.respond(&self, Object* request, Object* body, String error = "")
{
    Object* message = obj();
    message.set("type", "response");
    message.set("request_seq", request.get_int("seq")!);
    message.set("command", request.get_string("command")!);
    message.set("success", error == "");
    if (error != "") message.set("message", error);
    message.set("body", body);
    self.send(message)!;
}

fn void? Dap.output(&self, String text, String category = "stdout")
{
    Object* body = obj();
    body.set("category", category);
    body.set("output", text);
    self.event("output", body)!;
}

fn void? Dap.start(&self, Object* args, bool attach)
{
    if (self.active || self.owns_child) return INVALID_DAP~;
    bool gradle = args.has_key("gradle");
    if (gradle && (attach || args.has_key("nob"))) return INVALID_DAP~;
    bool test;
    if (args.has_key("test")) test = args.get_bool("test")!;
    List{String} test_selectors;
    test_selectors.tinit();
    if (test)
    {
        if (attach || (!args.has_key("nob") && !gradle)) return INVALID_DAP~;
        Object* selectors = args.get("testSelectors")!;
        if (!selectors.is_array() || selectors.len() == 0 || selectors.len() % 2 != 0) return INVALID_DAP~;
        for (sz i = 0; i < selectors.len(); i += 2)
        {
            String flag = selectors.get_string_at(i)!;
            String target = selectors.get_string_at(i + 1)!;
            if ((flag != "--select-method" && flag != "--select-class") || target == "" || target.starts_with("-")) return INVALID_DAP~;
            test_selectors.push(flag); test_selectors.push(target);
        }
        if (args.has_key("args") && args.get("args")!.len() != 0) return INVALID_DAP~;
    }
    else if (args.has_key("testSelectors")) { return INVALID_DAP~; }
    if (args.has_key("mainClass")) self.class_name = args.get_string("mainClass")!;
    if (args.has_key("breakpointClass")) self.class_name = args.get_string("breakpointClass")!;
    if (args.has_key("sourcePath")) self.source_path = args.get_string("sourcePath")!;
    self.debugger.quiet = true;
    if (args.has_key("cwd")) path::chdir(args.get_string("cwd")!)!;
    List{String} source_roots;
    source_roots.tinit();
    if (args.has_key("sourceRoots"))
    {
        Object* roots = args.get("sourceRoots")!;
        if (!roots.is_array()) return INVALID_DAP~;
        for (sz i = 0; i < roots.len(); i++) source_roots.push(roots.get_string_at(i)!);
    }
    else if (!attach || args.has_key("cwd")) { source_roots.push((String)path::tcwd()!); }
    if (self.source_path != "") self.source_path = (String)self.source_path.to_absolute_path(tmem)!;
    int port;
    String host = "127.0.0.1";
    if (attach)
    {
        port = args.get_int("port")!;
        if (args.has_key("host")) host = args.get_string("host")!;
    }
    else
    {
        if (gradle)
        {
            self.prepare_gradle(args, test, test_selectors.array_view())!;
            self.gradle_session = true;
            if (!args.has_key("sourceRoots")) source_roots.clear();
            source_roots.push_all(self.gradle_roots.array_view());
            List{String} command = self.gradle_command("debug", test);
            self.child = self.spawn_gradle(command.array_view())!;
        }
        else
        {
        String java = "java";
        if (args.has_key("java")) java = args.get_string("java")!;
        String jar;
        String classpath;
        String main_class;
        List{String} launcher_arguments;
        launcher_arguments.tinit();
        if (args.has_key("nob"))
        {
            String nob = args.get_string("nob")!;
            String module_name = args.get_string("module")!;
            NobLaunch launch = self.prepare_nob(nob, module_name, test)!;
            if (!args.has_key("java")) java = launch.java;
            classpath = launch.class_path;
            main_class = launch.main_class;
            launcher_arguments.push_all(launch.arguments.array_view());
            launcher_arguments.push_all(test_selectors.array_view());
            if (!args.has_key("sourceRoots")) source_roots.clear();
            foreach (root : launch.source_roots) source_roots.push(root);
            self.class_index.tinit();
            foreach (directory : launch.class_directories) index_classes(&self.class_index, directory)!;
            self.output(string::tformat("Launching %s from compiled classes.\n", main_class), "console")!;
        }
        else { jar = args.get_string("jar")!; }
        List{String} command;
        command.tinit();
        command.push_all({java, "-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:0"});
        if (args.has_key("vmArgs"))
        {
            Object* extra = args.get("vmArgs")!;
            if (!extra.is_array()) return INVALID_DAP~;
            for (sz i = 0; i < extra.len(); i++) command.push(extra.get_string_at(i)!);
        }
        if (classpath != "") { command.push_all({"-cp", classpath, main_class}); }
        else { command.push_all({"-jar", jar}); }
        command.push_all(launcher_arguments.array_view());
        if (args.has_key("args"))
        {
            Object* extra = args.get("args")!;
            if (!extra.is_array()) return INVALID_DAP~;
            for (sz i = 0; i < extra.len(); i++) command.push(extra.get_string_at(i)!);
        }
        self.child = process::spawn(command.array_view(), SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!;
        }
        self.owns_child = true;
        self.child_output = true;
        Bytes banner;
        banner.tinit();
        bool target_ready = !gradle;
        Clock started = clock::now();
        while (true)
        {
            Duration left = (gradle ? 300 : 30) * time::SEC - started.mark().to_duration();
            if (left <= time::DURATION_ZERO) return LAUNCH_FAILED~;
            Poll[1] polls = {{ .socket = (NativeSocket)libc::fileno(self.child.stdout_file), .events = PollSubscribe.ANY_READ }};
            if (net::poll(&polls, left)! == 0) return LAUNCH_FAILED~;
            char byte;
            if (libc::read(libc::fileno(self.child.stdout_file), &byte, 1) != 1) return LAUNCH_FAILED~;
            if (byte != '\n')
            {
                if (banner.len() > 8192) return LAUNCH_FAILED~;
                banner.push(byte);
                continue;
            }
            String line = (String)banner.array_view();
            if (gradle && line.trim() == string::tformat("KODAP_TARGET_START|%s", self.gradle_task))
            {
                target_ready = true;
                banner.clear();
                continue;
            }
            String prefix = "Listening for transport dt_socket at address: ";
            if (target_ready && line.starts_with(prefix))
            {
                port = line[prefix.len..].trim().to_int()!;
                break;
            }
            self.output(string::tformat("%s\n", line))!;
            banner.clear();
        }
    }
    if (port < 1 || port > 65535) return INVALID_DAP~;
    if (gradle)
    {
        self.class_index.tinit();
        foreach (directory : self.gradle_directories)
            if (path::is_dir((Path)directory)) index_classes(&self.class_index, directory)!;
        (void)file::delete(self.gradle_selection);
    }
    // Index after the build so generated sources are available. The launched
    // JVM is still suspended and has not run any application code.
    foreach (directory : source_roots) collect_sources(&self.sources, directory);
    if (self.source_path != "") register_source(&self.sources, self.source_path);
    self.debugger.client.connect(host, port)!;
    self.active = true;
}

fn int Dap.thread_id(&self, ulong thread)
{
    foreach (i, id : self.threads) if (id == thread) return (int)i + 1;
    self.threads.push(thread);
    return (int)self.threads.len();
}

fn Object*? Dap.thread_list(&self)
{
    char[] reply = self.debugger.client.request(1, 4)!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    int count = (int)cursor.number(4)!;
    if (count < 0) return INVALID_PACKET~;
    Object* list = arr();
    for (int i = 0; i < count; i++)
    {
        ulong thread = cursor.number(self.debugger.client.object_size)!;
        Object* entry = obj();
        entry.set("id", self.thread_id(thread));
        Bytes query;
        query.tinit();
        query.put(thread, self.debugger.client.object_size);
        char[] name = self.debugger.client.request(11, 1, query.array_view())!;
        defer free(name);
        Cursor text = { .bytes = name };
        entry.set("name", text.text()!);
        list.push(entry);
    }
    Object* body = obj();
    body.set("threads", list);
    return body;
}

fn void? Dap.dispatch(&self, Object* request)
{
    if (request.get_string("type")! != "request") return INVALID_DAP~;
    String command = request.get_string("command")!;
    Object* args = obj();
    if (request.has_key("arguments")) args = request.get("arguments")!;
    Object* body = obj();
    switch (command)
    {
        case "initialize":
            body.set("supportsConfigurationDoneRequest", true);
            body.set("supportsTerminateRequest", true);
            body.set("supportsSingleThreadExecutionRequests", false);
            body.set("supportsDelayedStackTraceLoading", true);
            self.respond(request, body)!;
        case "launch":
        case "attach":
            self.start(args, command == "attach")!;
            self.respond(request, body)!;
            self.event("initialized", obj())!;
        case "setBreakpoints":
            self.respond(request, self.set_breakpoints(args)!)!;
        case "setExceptionBreakpoints":
            self.respond(request, body)!; // No exception filters advertised.
        case "configurationDone":
            self.configured = true;
            self.respond(request, body)!;
        case "threads": self.respond(request, self.thread_list()!)!;
        case "stackTrace": self.respond(request, self.stack(args)!)!;
        case "scopes": self.respond(request, self.scopes(args)!)!;
        case "variables": self.respond(request, self.variables(args)!)!;
        case "continue":
        case "next":
        case "stepIn":
        case "stepOut":
            if (!self.stopped) return INVALID_DAP~;
            if (command != "continue")
            {
                Bytes modifier;
                modifier.tinit();
                modifier.put(10, 1); // Step
                modifier.put(self.debugger.stopped_thread, self.debugger.client.object_size);
                modifier.put(1, 4); // LINE
                modifier.put(command == "stepIn" ? 0 : command == "next" ? 1 : 2, 4);
                self.debugger.step_request = self.debugger.client.event_request(1, 2, modifier.array_view())!;
            }
            self.debugger.client.resume()!;
            self.stopped = false;
            self.frames.clear();
            self.variable_references.clear();
            body.set("allThreadsContinued", true);
            self.respond(request, body)!;
        case "disconnect":
        case "terminate":
            bool kill = command == "terminate" || self.owns_child;
            if (args.has_key("terminateDebuggee")) kill = args.get_bool("terminateDebuggee")!;
            if (self.gradle_session && !kill)
            {
                self.respond(request, body, "Leaving a Gradle-launched JVM running after detach is not supported; terminate it or keep the session open")!;
                return;
            }
            if (kill && self.owns_child)
            {
                if (self.gradle_session) { self.stop_gradle(); }
                else { (void)self.child.terminate(); }
            }
            else if (self.active)
            {
                char[]? reply = self.debugger.client.request(1, 6);
                if (try reply) free(reply);
            }
            self.detach_child = self.owns_child && !kill;
            self.respond(request, body)!;
            self.event("terminated", obj())!;
            self.done = true;
        default: self.respond(request, body, "Request not implemented by initial kodap adapter")!;
    }
}

fn void? Dap.vm_event(&self, Packet packet)
{
    defer free(packet.body);
    bool hit = self.debugger.handle(packet)!;
    foreach (i, point : self.debugger.breakpoints)
    {
        bool verified = !point.bindings.is_empty();
        if (point.reported_verified == verified) continue;
        self.debugger.breakpoints.get_ref(i).reported_verified = verified;
        Object* body = obj();
        body.set("reason", "changed");
        body.set("breakpoint", breakpoint_object(self.debugger.breakpoints.get_ref(i)));
        self.event("breakpoint", body)!;
    }
    if (hit)
    {
        Object* body = obj();
        body.set("reason", self.debugger.hit_breakpoints.is_empty() && self.debugger.stopped_step ? "step" : "breakpoint");
        if (self.debugger.step_request)
        {
            self.debugger.client.clear_event(1, self.debugger.step_request)!;
            self.debugger.step_request = 0;
        }
        self.stopped = true;
        self.frames.clear();
        self.variable_references.clear();
        body.set("threadId", self.thread_id(self.debugger.stopped_thread));
        body.set("allThreadsStopped", true);
        Object* ids = arr();
        foreach (id : self.debugger.hit_breakpoints) ids.push(id);
        body.set("hitBreakpointIds", ids);
        self.event("stopped", body)!;
    }
}

fn void? Dap.loop(&self)
{
    while (!self.done)
    {
        Object* request = take_dap(&self.input)!;
        if (request)
        {
            if (catch err = self.dispatch(request))
            {
                self.respond(request, obj(), string::tformat("%s", err))!;
            }
            continue;
        }
        if (self.active && self.configured && !self.debugger.client.events.is_empty())
        {
            self.vm_event(self.debugger.client.events.pop_first()!)!;
            continue;
        }
        Poll[3] polls = {
            { .socket = (NativeSocket)0, .events = PollSubscribe.ANY_READ },
            { .socket = (NativeSocket)-1, .events = PollSubscribe.ANY_READ },
            { .socket = (NativeSocket)-1, .events = PollSubscribe.ANY_READ }
        };
        if (self.active && self.configured) polls[1].socket = self.debugger.client.socket.sock;
        if (self.child_output) polls[2].socket = (NativeSocket)libc::fileno(self.child.stdout_file);
        net::poll(&polls, net::POLL_FOREVER)!;
        if (polls[0].revents)
        {
            char[8192] buffer;
            sz n = libc::read(0, &buffer, buffer.len);
            if (n <= 0) return;
            self.input.push_all(buffer[:n]);
            if (self.input.len() > MAX_PACKET + 8192) return INVALID_DAP~;
        }
        if (polls[1].revents) self.vm_event(self.debugger.client.receive(clock::now())!)!;
        if (polls[2].revents)
        {
            char[8192] buffer;
            sz n = libc::read(libc::fileno(self.child.stdout_file), &buffer, buffer.len);
            if (n <= 0) { self.child_output = false; }
            else { self.output((String)buffer[:n])!; }
        }
    }
}

fn int dap_main()
{
    Dap adapter;
    adapter.input.init(mem);
    adapter.threads.init(mem);
    adapter.sources.init(mem);
    adapter.frames.init(mem);
    adapter.stack_classes.init(mem);
    adapter.variable_references.init(mem);
    adapter.local_tables.init(mem);
    adapter.inspect_types.init(mem);
    adapter.debugger.init();
    defer adapter.input.free();
    defer adapter.threads.free();
    defer adapter.sources.free();
    defer adapter.frames.free();
    defer adapter.stack_classes.free();
    defer adapter.variable_references.free();
    defer adapter.local_tables.free();
    defer adapter.inspect_types.free();
    defer adapter.debugger.free();
    defer adapter.debugger.client.close();
    defer adapter.cleanup_gradle();
    defer if (adapter.owns_child)
    {
        if (!adapter.detach_child)
        {
            if (adapter.child.is_running() ?? false)
            {
                if (adapter.gradle_session) { adapter.stop_gradle(); }
                else { (void)adapter.child.terminate(); }
            }
            (void)adapter.child.join();
        }
        (void)adapter.child.destroy();
    }
    if (catch err = adapter.loop())
    {
        if (adapter.active)
        {
            if (adapter.gradle_session && err == DISCONNECTED)
            {
                int? code = adapter.finish_gradle();
                if (try code)
                {
                    Object* exited = obj(); exited.set("exitCode", code);
                    (void)adapter.event("exited", exited);
                }
            }
            (void)adapter.event("terminated", obj());
        }
        if (err != DISCONNECTED) io::eprintfn("kodap DAP ended: %s", err);
        return err == DISCONNECTED ? 0 : 1;
    }
    return 0;
}
