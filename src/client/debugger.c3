module kodap;

import std::io;
import std::time::clock;
import std::collections::list;

struct Binding
{
    ulong class_id;
    ulong method_id;
    ulong code_index;
    uint request_id;
}

struct Breakpoint
{
    uint id;
    String source_path;
    String class_name;
    int line;
    uint prepare_request;
    List{Binding} bindings;
    bool reported_verified;
    String message;
}

struct Debugger
{
    Client client;
    List{Breakpoint} breakpoints;
    uint next_breakpoint_id;
    List{uint} hit_breakpoints;
    bool stopped_step;
    uint step_request;
    bool quiet;
    ulong stopped_thread;
}

fn uint? Client.event_request(&self, char kind, char policy, char[] modifiers)
{
    Bytes body;
    body.tinit();
    body.put(kind, 1);
    body.put(policy, 1);
    body.put(1, 4);
    body.push_all(modifiers);
    char[] reply = self.request(15, 1, body.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    return (uint)cursor.number(4)!;
}

fn void Debugger.init(&self)
{
    self.breakpoints.init(mem);
    self.hit_breakpoints.init(mem);
}

fn void Debugger.free(&self)
{
    foreach (point : self.breakpoints) point.bindings.free();
    self.breakpoints.free();
    self.hit_breakpoints.free();
}

fn Breakpoint* Debugger.find_breakpoint(&self, String source, int line)
{
    foreach (i, point : self.breakpoints)
        if (point.source_path == source && point.line == line) return self.breakpoints.get_ref(i);
    return null;
}

fn void? Debugger.remove_breakpoint(&self, sz index)
{
    Breakpoint* point = self.breakpoints.get_ref(index);
    while (!point.bindings.is_empty())
    {
        self.client.clear_event(2, point.bindings[0].request_id)!;
        point.bindings.remove_at(0);
    }
    if (point.prepare_request) self.client.clear_event(8, point.prepare_request)!;
    point.bindings.free();
    self.breakpoints.remove_at(index);
}

// DAP replaces one source's set, never another source's breakpoints. Keep IDs
// and JVM requests for unchanged lines, including still-pending classes.
fn void? Debugger.retain_source(&self, String source, int[] lines)
{
    for (sz i = self.breakpoints.len() - 1; i >= 0; i--)
    {
        Breakpoint point = self.breakpoints[i];
        if (point.source_path != source) continue;
        bool retain;
        foreach (line : lines) if (line == point.line) retain = true;
        if (!retain) self.remove_breakpoint(i)!;
    }
}

fn void? Debugger.configure(&self, String name, int line)
{
    self.add_breakpoint("", name, line)!;
}

fn Breakpoint*? Debugger.add_breakpoint(&self, String source, String name, int line, String message = "")
{
    if (Breakpoint* existing = self.find_breakpoint(source, line)) return existing;
    Breakpoint point = { .id = ++self.next_breakpoint_id, .source_path = source,
        .class_name = name, .line = line, .message = message };
    point.bindings.init(mem);
    self.breakpoints.push(point);
    Breakpoint* added = self.breakpoints.get_ref(self.breakpoints.len() - 1);
    if (name == "") return added; // Valid logical point without an executable location.
    self.install_breakpoint(added)!;
    return added;
}

fn void? Debugger.install_breakpoint(&self, Breakpoint* point)
{
    String name = point.class_name;
    int line = point.line;

    // Subscribe before querying loaded classes. Suspension keeps newly prepared
    // classes from executing until their breakpoint requests are acknowledged.
    Bytes modifier;
    modifier.tinit();
    modifier.put(5, 1); // ClassMatch
    modifier.put_text(name);
    point.prepare_request = self.client.event_request(8, 2, modifier.array_view())!;

    Bytes query;
    query.tinit();
    query.put_text(string::tformat("L%s;", name.treplace(".", "/")));
    char[] reply = self.client.request(1, 2, query.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    int count = (int)cursor.number(4)!;
    if (count < 0) return INVALID_PACKET~;
    for (int i = 0; i < count; i++)
    {
        char tag = (char)cursor.number(1)!;
        ulong class_id = cursor.number(self.client.reference_size)!;
        uint status = (uint)cursor.number(4)!;
        if (status & 2) self.bind_class(point, tag, class_id)!;
    }
    if (!self.quiet && point.bindings.is_empty()) io::printfn("PENDING %s:%s", name, line);
}

fn void? Debugger.bind_class(&self, Breakpoint* point, char tag, ulong class_id)
{
    Bytes query;
    query.tinit();
    query.put(class_id, self.client.reference_size);
    char[] methods = self.client.request(2, 5, query.array_view())!;
    defer free(methods);
    Cursor cursor = { .bytes = methods };
    int count = (int)cursor.number(4)!;
    if (count < 0) return INVALID_PACKET~;
    for (int i = 0; i < count; i++)
    {
        ulong method_id = cursor.number(self.client.method_size)!;
        String name = cursor.text()!;
        String signature = cursor.text()!;
        uint flags = (uint)cursor.number(4)!;
        if (flags & (0x100 | 0x400)) continue; // native or abstract
        Bytes location;
        location.tinit();
        location.put(class_id, self.client.reference_size);
        location.put(method_id, self.client.method_size);
        // Absent line information is normal for generated methods. Request
        // errors are handled below without abandoning the class preparation.
        char[]? lines = self.client.request(6, 1, location.array_view(), expected_error: 101, second_expected_error: 511);
        if (catch err = lines)
        {
            if (err == JDWP_ERROR && (self.client.last_error == 101 || self.client.last_error == 511)) continue;
            return err~;
        }
        defer free(lines);
        Cursor table = { .bytes = lines };
        table.number(8)!; // start
        table.number(8)!; // end
        int entries = (int)table.number(4)!;
        if (entries < 0) return INVALID_PACKET~;
        for (int j = 0; j < entries; j++)
        {
            ulong code_index = table.number(8)!;
            int line = (int)table.number(4)!;
            if (line != point.line) continue;
            Binding binding = { .class_id = class_id, .method_id = method_id, .code_index = code_index };
            bool exists;
            foreach (bound : point.bindings)
            {
                if (bound.class_id == class_id && bound.method_id == method_id && bound.code_index == code_index) exists = true;
            }
            if (exists) continue;
            Bytes modifier;
            modifier.tinit();
            modifier.put(7, 1); // LocationOnly
            modifier.put(tag, 1);
            modifier.put(class_id, self.client.reference_size);
            modifier.put(method_id, self.client.method_size);
            modifier.put(code_index, 8);
            binding.request_id = self.client.event_request(2, 2, modifier.array_view())!;
            point.bindings.push(binding);
            if (!self.quiet) io::printfn("BOUND %s:%s %s%s", point.class_name, line, name, signature);
        }
    }
}

// Returns true at a breakpoint. Startup and preparation events are resumed only
// after all events in their composite packet have been processed.
fn bool? Debugger.handle(&self, Packet packet)
{
    if (packet.reply || packet.command_set != 64 || packet.command != 100) return INVALID_PACKET~;
    Cursor cursor = { .bytes = packet.body };
    char policy = (char)cursor.number(1)!;
    int count = (int)cursor.number(4)!;
    if (policy > 2 || count < 0) return INVALID_PACKET~;
    bool hit;
    self.hit_breakpoints.clear();
    self.stopped_step = false;
    ulong event_thread;
    for (int i = 0; i < count; i++)
    {
        char kind = (char)cursor.number(1)!;
        uint request = (uint)cursor.number(4)!;
        switch (kind)
        {
            case 90: // VMStart
                event_thread = cursor.number(self.client.object_size)!;
            case 8: // ClassPrepare
                event_thread = cursor.number(self.client.object_size)!;
                char tag = (char)cursor.number(1)!;
                ulong class_id = cursor.number(self.client.reference_size)!;
                String signature = cursor.text()!;
                uint status = (uint)cursor.number(4)!;
                if (status & 2)
                {
                    foreach (index, point : self.breakpoints)
                        if (point.prepare_request && request == point.prepare_request) self.bind_class(self.breakpoints.get_ref(index), tag, class_id)!;
                }
            case 1: // SingleStep
            case 2: // Breakpoint
                event_thread = cursor.number(self.client.object_size)!;
                cursor.number(1)!;
                cursor.number(self.client.reference_size)!;
                cursor.number(self.client.method_size)!;
                cursor.number(8)!;
                bool active = kind == 1 && self.step_request && request == self.step_request;
                if (active) self.stopped_step = true;
                if (kind == 2)
                {
                    foreach (point : self.breakpoints)
                    {
                        foreach (bound : point.bindings)
                        {
                            if (bound.request_id != request) continue;
                            active = true;
                            if (!self.hit_breakpoints.contains(point.id)) self.hit_breakpoints.push(point.id);
                            if (!self.quiet) io::printfn("HIT %s:%s", point.class_name, point.line);
                        }
                    }
                }
                if (active)
                {
                    if (!hit) self.stopped_thread = event_thread;
                    hit = true;
                }
            case 99: return DISCONNECTED~;
            default: return UNSUPPORTED_EVENT~;
        }
    }
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    if (!hit)
    {
        if (policy == 2) self.client.resume()!;
        if (policy == 1)
        {
            Bytes thread;
            thread.tinit();
            thread.put(event_thread, self.client.object_size);
            char[] reply = self.client.request(11, 3, thread.array_view())!;
            free(reply);
        }
    }
    return hit;
}

fn bool? Debugger.run(&self)
{
    while (true)
    {
        Packet packet;
        if (!self.client.events.is_empty()) { packet = self.client.events.pop_first()!; }
        else { packet = self.client.next_event()!; }
        defer free(packet.body);
        if (self.handle(packet)!) return true;
    }
}
