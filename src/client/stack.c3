module kodap;

import std::collections::list, std::collections::object;

struct FrameHandle
{
    int id;
    ulong thread;
    ulong jvm_id;
    ulong class_id;
    ulong method_id;
    ulong code_index;
    bool native;
}

struct StackLine
{
    ulong code_index;
    int line;
}

struct StackMethod
{
    ulong id;
    String display;
    uint flags;
    List{StackLine} lines;
    bool lines_loaded;
}

struct StackClass
{
    ulong id;
    String name;
    String source;
    List{StackMethod} methods;
}

fn int? Dap.frame_id(&self, ulong thread, ulong jvm_id)
{
    if (!self.stopped) return INVALID_DAP~;
    foreach (frame : self.frames)
        if (frame.thread == thread && frame.jvm_id == jvm_id) return frame.id;
    if (self.next_frame_id == int::max) return INVALID_DAP~;
    int id = ++self.next_frame_id;
    self.frames.push({ .id = id, .thread = thread, .jvm_id = jvm_id });
    return id;
}

fn FrameHandle* Dap.frame_handle(&self, int id)
{
    if (!self.stopped) return null;
    foreach (i, frame : self.frames) if (frame.id == id) return self.frames.get_ref(i);
    return null;
}

fn StackClass*? Dap.stack_class(&self, ulong class_id)
{
    foreach (i, info : self.stack_classes) if (info.id == class_id) return self.stack_classes.get_ref(i);
    StackClass info = { .id = class_id };
    info.methods.tinit();
    Bytes query;
    query.tinit();
    query.put(class_id, self.debugger.client.reference_size);
    char[] signature = self.debugger.client.request(2, 1, query.array_view())!;
    defer free(signature);
    Cursor cursor = { .bytes = signature };
    String name = cursor.text()!;
    if (!name.starts_with("L") || !name.ends_with(";")) return INVALID_PACKET~;
    info.name = name[1:name.len - 2].copy(tmem);

    char[] methods = self.debugger.client.request(2, 5, query.array_view())!;
    defer free(methods);
    cursor = { .bytes = methods };
    int count = (int)cursor.number(4)!;
    if (count < 0) return INVALID_PACKET~;
    for (int i = 0; i < count; i++)
    {
        StackMethod method;
        method.id = cursor.number(self.debugger.client.method_size)!;
        String method_name = cursor.text()!;
        String descriptor = cursor.text()!;
        method.display = string::tformat("%s%s", method_name, descriptor);
        method.flags = (uint)cursor.number(4)!;
        method.lines.tinit();
        info.methods.push(method);
    }
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;

    char[]? source = self.debugger.client.request(2, 7, query.array_view(), expected_error: 101);
    if (catch err = source)
    {
        if (err != JDWP_ERROR || self.debugger.client.last_error != 101) return err~;
    }
    else
    {
        defer free(source);
        cursor = { .bytes = source };
        info.source = cursor.text()!.copy(tmem);
        if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    }
    self.stack_classes.push(info);
    return self.stack_classes.get_ref(self.stack_classes.len() - 1);
}

fn void? parse_stack_lines(StackMethod* method, char[] bytes)
{
    Cursor cursor = { .bytes = bytes };
    cursor.number(8)!; // start
    cursor.number(8)!; // end
    int count = (int)cursor.number(4)!;
    if (count < 0) return INVALID_PACKET~;
    List{StackLine} lines;
    lines.tinit();
    for (int i = 0; i < count; i++)
    {
        ulong index = cursor.number(8)!;
        int line = (int)cursor.number(4)!;
        if (line < 0) return INVALID_PACKET~;
        lines.push({ index, line });
    }
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    method.lines = lines;
    method.lines_loaded = true;
}

fn int stack_line(StackMethod* method, ulong code_index)
{
    int result;
    ulong closest;
    bool found;
    foreach (entry : method.lines)
    {
        if (entry.code_index <= code_index && (!found || entry.code_index >= closest))
        {
            found = true;
            closest = entry.code_index;
            result = entry.line;
        }
    }
    return result;
}

fn void? Dap.load_stack_lines(&self, ulong class_id, StackMethod* method)
{
    if (method.lines_loaded) return;
    if (method.flags & 0x100) { method.lines_loaded = true; return; }
    Bytes query;
    query.tinit();
    query.put(class_id, self.debugger.client.reference_size);
    query.put(method.id, self.debugger.client.method_size);
    char[]? reply = self.debugger.client.request(6, 1, query.array_view(), expected_error: 101, second_expected_error: 511);
    if (catch err = reply)
    {
        if (err != JDWP_ERROR || (self.debugger.client.last_error != 101 && self.debugger.client.last_error != 511)) return err~;
        method.lines_loaded = true;
        return;
    }
    defer free(reply);
    parse_stack_lines(method, reply)!;
}

fn Object*? Dap.stack_frame(&self, ulong thread, ulong jvm_id, ulong class_id, ulong method_id, ulong code_index)
{
    StackClass* info = self.stack_class(class_id)!;
    StackMethod* method;
    foreach (i, candidate : info.methods) if (candidate.id == method_id) method = info.methods.get_ref(i);
    if (!method) return INVALID_PACKET~;
    bool native = (method.flags & 0x100) != 0 || code_index == ulong::max;
    if (!native) self.load_stack_lines(class_id, method)!;
    int line = native ? 0 : stack_line(method, code_index);
    String source = local_source(&self.sources, info.name, info.source);
    String label = string::tformat("%s.%s", info.name.treplace("/", "."), method.display);
    if (native) { label = string::tformat("%s [native]", label); }
    else if (line == 0) { label = string::tformat("%s [line unavailable]", label); }
    else if (source == "") { label = string::tformat("%s [source unavailable]", label); }
    Object* frame = obj();
    int handle_id = self.frame_id(thread, jvm_id)!;
    FrameHandle* handle = self.frame_handle(handle_id);
    handle.class_id = class_id;
    handle.method_id = method_id;
    handle.code_index = code_index;
    handle.native = native;
    frame.set("id", handle_id);
    frame.set("name", label);
    frame.set("line", line);
    frame.set("column", line ? 1 : 0);
    if (source != "" && line > 0)
    {
        Object* mapped = obj();
        mapped.set("name", info.source);
        mapped.set("path", source);
        frame.set("source", mapped);
    }
    else { frame.set("presentationHint", "subtle"); }
    return frame;
}

fn Object*? Dap.stack(&self, Object* args)
{
    int id = args.get_int("threadId")!;
    if (!self.stopped || id < 1 || id > self.threads.len()) return INVALID_DAP~;
    int start;
    int levels;
    if (args.has_key("startFrame")) start = args.get_int("startFrame")!;
    if (args.has_key("levels")) levels = args.get_int("levels")!;
    if (start < 0 || levels < 0) return INVALID_DAP~;
    ulong thread = self.threads[(sz)id - 1];
    Bytes query;
    query.tinit();
    query.put(thread, self.debugger.client.object_size);
    char[] count_reply = self.debugger.client.request(11, 7, query.array_view())!;
    defer free(count_reply);
    Cursor cursor = { .bytes = count_reply };
    int total = (int)cursor.number(4)!;
    if (total < 0 || cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    Object* frames = arr();
    if (start < total)
    {
        int count = total - start;
        if (levels && levels < count) count = levels;
        query.put((ulong)start, 4);
        query.put((ulong)count, 4);
        char[] reply = self.debugger.client.request(11, 6, query.array_view())!;
        defer free(reply);
        cursor = { .bytes = reply };
        int returned = (int)cursor.number(4)!;
        if (returned < 0 || returned > count) return INVALID_PACKET~;
        for (int i = 0; i < returned; i++)
        {
            ulong jvm_id = cursor.number(self.debugger.client.frame_size)!;
            cursor.number(1)!; // location type tag
            ulong class_id = cursor.number(self.debugger.client.reference_size)!;
            ulong method_id = cursor.number(self.debugger.client.method_size)!;
            ulong index = cursor.number(8)!;
            frames.push(self.stack_frame(thread, jvm_id, class_id, method_id, index)!);
        }
        if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    }
    Object* body = obj();
    body.set("stackFrames", frames);
    body.set("totalFrames", total);
    return body;
}
