module kodap;

import std::collections::object, std::collections::list;
import std::encoding::json;

const VARIABLE_PAGE = 100;
const MAX_VARIABLE_PAGE = 1000;
const STRING_PREVIEW = 4096;

struct JvmValue
{
    char tag;
    ulong bits;
}

fn bool reference_tag(char tag) => tag == 'L' || tag == '[' || tag == 's'
    || tag == 't' || tag == 'g' || tag == 'l' || tag == 'c';

fn JvmValue? read_jvm_value(Cursor* cursor, int object_size, char tag = 0)
{
    if (!tag) tag = (char)cursor.number(1)!;
    int width;
    switch (tag)
    {
        case 'B': case 'Z': width = 1;
        case 'C': case 'S': width = 2;
        case 'I': case 'F': width = 4;
        case 'J': case 'D': width = 8;
        case 'V': return {tag, 0};
        default:
            if (!reference_tag(tag)) return INVALID_PACKET~;
            width = object_size;
    }
    ulong bits = cursor.number(width)!;
    if (tag == 'Z' && bits > 1) return INVALID_PACKET~;
    return {tag, bits};
}

fn String? jvm_type(String signature)
{
    int dimensions;
    while (signature.starts_with("[")) { dimensions++; signature = signature[1..]; }
    if (dimensions > 255 || (dimensions && signature == "V")) return INVALID_PACKET~;
    String name;
    switch (signature)
    {
        case "B": name = "byte";
        case "C": name = "char";
        case "S": name = "short";
        case "I": name = "int";
        case "J": name = "long";
        case "F": name = "float";
        case "D": name = "double";
        case "Z": name = "boolean";
        case "V": name = "void";
        default:
            if (!signature.starts_with("L") || !signature.ends_with(";") || signature.len < 3) return INVALID_PACKET~;
            name = signature[1:signature.len - 2].treplace("/", ".");
    }
    for (int i = 0; i < dimensions; i++) name = string::tformat("%s[]", name);
    return name;
}

fn String? primitive_value(JvmValue value)
{
    switch (value.tag)
    {
        case 'B': return string::tformat("%s", bitcast((char)value.bits, ichar));
        case 'S': return string::tformat("%s", bitcast((ushort)value.bits, short));
        case 'I': return string::tformat("%s", bitcast((uint)value.bits, int));
        case 'J': return string::tformat("%s", bitcast(value.bits, long));
        case 'C': return string::tformat("'\\u%04x'", value.bits);
        case 'Z': return value.bits ? "true" : "false";
        case 'F': return string::tformat("%.9g", bitcast((uint)value.bits, float));
        case 'D': return string::tformat("%.17g", bitcast(value.bits, double));
        case 'V': return "void";
        default: return INVALID_PACKET~;
    }
}

struct LocalVariable
{
    ulong start;
    uint length;
    int slot;
    String name;
    String signature;
}

struct LocalTable
{
    ulong class_id;
    ulong method_id;
    bool available;
    List{LocalVariable} slots;
}

fn bool local_is_live(LocalVariable* local, ulong index) => index >= local.start && index - local.start < local.length;

fn List{LocalVariable}? parse_local_table(char[] bytes)
{
    Cursor cursor = { .bytes = bytes };
    int arguments = (int)cursor.number(4)!;
    if (arguments < 0) return INVALID_PACKET~;
    int count = (int)cursor.number(4)!;
    if (count < 0) return INVALID_PACKET~;
    List{LocalVariable} slots;
    slots.tinit();
    for (int i = 0; i < count; i++)
    {
        LocalVariable local;
        local.start = cursor.number(8)!;
        local.name = cursor.text()!.copy(tmem);
        local.signature = cursor.text()!.copy(tmem);
        int length = (int)cursor.number(4)!;
        local.slot = (int)cursor.number(4)!;
        if (length < 0 || local.slot < 0 || local.signature == "" || local.signature == "V") return INVALID_PACKET~;
        jvm_type(local.signature)!;
        local.length = (uint)length;
        slots.push(local);
    }
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    return slots;
}

fn LocalTable*? Dap.local_table(&self, FrameHandle* frame)
{
    foreach (i, table : self.local_tables)
        if (table.class_id == frame.class_id && table.method_id == frame.method_id) return self.local_tables.get_ref(i);
    LocalTable table = { .class_id = frame.class_id, .method_id = frame.method_id };
    table.slots.tinit();
    Bytes query;
    query.tinit();
    query.put(frame.class_id, self.debugger.client.reference_size);
    query.put(frame.method_id, self.debugger.client.method_size);
    char[]? reply = self.debugger.client.request(6, 2, query.array_view(), expected_error: 101, second_expected_error: 511);
    if (catch err = reply)
    {
        if (err != JDWP_ERROR || (self.debugger.client.last_error != 101 && self.debugger.client.last_error != 511)) return err~;
    }
    else
    {
        defer free(reply);
        table.slots = parse_local_table(reply)!;
        table.available = true;
    }
    self.local_tables.push(table);
    return self.local_tables.get_ref(self.local_tables.len() - 1);
}

enum VariableKind { LOCALS, OBJECT, ARRAY }

struct VariableReference
{
    int reference;
    VariableKind kind;
    int frame_id;
    ulong object_id;
    int offset;
    int length;
}

fn int? Dap.variable_reference(&self, VariableKind kind, int frame_id = 0, ulong object_id = 0, int offset = 0, int length = 0)
{
    if (!self.stopped) return INVALID_DAP~;
    foreach (item : self.variable_references)
        if (item.kind == kind && item.frame_id == frame_id && item.object_id == object_id && item.offset == offset) return item.reference;
    if (self.next_variable_reference == int::max) return INVALID_DAP~;
    int id = ++self.next_variable_reference;
    self.variable_references.push({id, kind, frame_id, object_id, offset, length});
    return id;
}

fn VariableReference* Dap.variable_handle(&self, int reference)
{
    if (!self.stopped) return null;
    foreach (i, item : self.variable_references) if (item.reference == reference) return self.variable_references.get_ref(i);
    return null;
}

fn Object* display_variable(String name, String value, String type = "", int reference = 0)
{
    Object* variable = obj();
    variable.set("name", name); variable.set("value", value);
    variable.set("type", type); variable.set("variablesReference", reference);
    Object* hint = obj(); Object* attributes = arr(); attributes.push("readOnly");
    hint.set("attributes", attributes); variable.set("presentationHint", hint);
    return variable;
}

fn Object*? Dap.scopes(&self, Object* args)
{
    int id = args.get_int("frameId")!;
    if (!self.frame_handle(id)) return INVALID_DAP~;
    Object* scope = obj();
    scope.set("name", "Locals"); scope.set("presentationHint", "locals"); scope.set("expensive", false);
    scope.set("variablesReference", self.variable_reference(LOCALS, frame_id: id)!);
    Object* scopes = arr(); scopes.push(scope);
    Object* body = obj(); body.set("scopes", scopes);
    return body;
}

fn List{JvmValue}? Dap.local_values(&self, FrameHandle* frame, LocalVariable[] slots)
{
    Bytes query;
    query.tinit();
    query.put(frame.thread, self.debugger.client.object_size);
    query.put(frame.jvm_id, self.debugger.client.frame_size);
    query.put((ulong)slots.len, 4);
    foreach (local : slots)
    {
        query.put((ulong)local.slot, 4);
        query.put(local.signature[0], 1);
    }
    char[] reply = self.debugger.client.request(16, 1, query.array_view(), expected_error: 35, second_expected_error: 34)!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    if (cursor.number(4)! != (ulong)slots.len) return INVALID_PACKET~;
    List{JvmValue} values;
    values.tinit();
    foreach (local : slots) values.push(read_jvm_value(&cursor, self.debugger.client.object_size)!);
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    return values;
}

fn Object*? Dap.local_variables(&self, int frame_id, int start, int count)
{
    FrameHandle* frame = self.frame_handle(frame_id);
    if (!frame) return INVALID_DAP~;
    Object* variables = arr();
    if (frame.native)
    {
        if (start == 0) variables.push(display_variable("<locals unavailable>", "Native frame has no inspectable JVM local slots"));
        return variables;
    }
    LocalTable* table = self.local_table(frame)!;
    if (!table.available)
    {
        if (start == 0) variables.push(display_variable("<locals unavailable>", "No local-variable debug information"));
        return variables;
    }
    List{LocalVariable} live;
    live.tinit();
    foreach (local : table.slots) if (local_is_live(&local, frame.code_index)) live.push(local);
    int remaining = (int)live.len() - start;
    if (remaining <= 0) return variables;
    int length = count ? count : VARIABLE_PAGE;
    if (length > remaining) length = remaining;
    LocalVariable[] slots = live.array_view()[start:length];
    List{JvmValue}? values = self.local_values(frame, slots);
    bool fallback;
    if (catch err = values)
    {
        if (err != JDWP_ERROR || (self.debugger.client.last_error != 35 && self.debugger.client.last_error != 34)) return err~;
        fallback = true;
    }
    for (int i = 0; i < length; i++)
    {
        LocalVariable local = slots[i];
        String name = local.name;
        foreach (other : live)
            if (other.name == local.name && other.slot != local.slot) name = string::tformat("%s (slot %s)", local.name, local.slot);
        JvmValue value;
        if (fallback)
        {
            List{JvmValue}? single = self.local_values(frame, slots[i:1]);
            if (catch err = single)
            {
                if (err != JDWP_ERROR || (self.debugger.client.last_error != 35 && self.debugger.client.last_error != 34)) return err~;
                variables.push(display_variable(name, "<unavailable: JVM local slot is not readable>", jvm_type(local.signature)!));
                continue;
            }
            value = single[0];
        }
        else { value = values!![i]; }
        variables.push(self.inspect_value(name, local.signature, value)!);
    }
    if (!count && remaining > length)
    {
        int next = start + length;
        variables.push(display_variable("<more locals>", "Expand next page", "",
            self.variable_reference(LOCALS, frame_id: frame_id, offset: next)!));
    }
    return variables;
}

struct InspectField
{
    ulong id;
    String name;
    String signature;
    String owner;
}

struct InspectType
{
    ulong id;
    char tag;
    String signature;
    ulong superclass;
    List{InspectField} fields;
    bool fields_loaded;
}

fn InspectType*? Dap.inspect_type(&self, ulong id, char tag = 1)
{
    foreach (i, info : self.inspect_types) if (info.id == id) return self.inspect_types.get_ref(i);
    Bytes query;
    query.tinit(); query.put(id, self.debugger.client.reference_size);
    char[] reply = self.debugger.client.request(2, 1, query.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    String signature = cursor.text()!.copy(tmem);
    jvm_type(signature)!;
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    InspectType info = { .id = id, .tag = tag, .signature = signature };
    info.fields.tinit();
    self.inspect_types.push(info);
    return self.inspect_types.get_ref(self.inspect_types.len() - 1);
}

fn InspectType*? Dap.object_type(&self, ulong object_id)
{
    Bytes query;
    query.tinit(); query.put(object_id, self.debugger.client.object_size);
    char[] reply = self.debugger.client.request(9, 1, query.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    char tag = (char)cursor.number(1)!;
    ulong id = cursor.number(self.debugger.client.reference_size)!;
    if (tag < 1 || tag > 3 || id == 0 || cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    return self.inspect_type(id, tag);
}

fn int? Dap.array_length(&self, ulong id)
{
    Bytes query;
    query.tinit(); query.put(id, self.debugger.client.object_size);
    char[] reply = self.debugger.client.request(13, 1, query.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    int length = (int)cursor.number(4)!;
    if (length < 0 || cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    return length;
}

fn Object*? Dap.inspect_value(&self, String name, String signature, JvmValue value)
{
    String type = jvm_type(signature)!;
    if (!reference_tag(value.tag)) return display_variable(name, primitive_value(value)!, type);
    if (value.bits == 0) return display_variable(name, "null", type);
    InspectType* actual = self.object_type(value.bits)!;
    signature = actual.signature;
    type = jvm_type(signature)!;
    if (signature == "Ljava/lang/String;")
    {
        Bytes query;
        query.tinit(); query.put(value.bits, self.debugger.client.object_size);
        char[] reply = self.debugger.client.request(10, 1, query.array_view())!;
        defer free(reply);
        Cursor cursor = { .bytes = reply };
        String text = cursor.text()!;
        if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
        bool truncated = text.len > STRING_PREVIEW;
        if (truncated)
        {
            sz cut = STRING_PREVIEW;
            while (cut > 0 && (text[cut] & 0xc0) == 0x80) cut--;
            text = text[:cut];
        }
        String display = json::marshal(tmem, text);
        if (truncated) display = string::tformat("%s <truncated>", display);
        return display_variable(name, display, type);
    }
    if (signature.starts_with("["))
    {
        int length = self.array_length(value.bits)!;
        int reference = length ? self.variable_reference(ARRAY, object_id: value.bits, length: length)! : 0;
        Object* variable = display_variable(name, string::tformat("%s (length %s) @%s", type, length, value.bits), type, reference);
        variable.set("indexedVariables", length);
        return variable;
    }
    return display_variable(name, string::tformat("%s @%s", type, value.bits), type,
        self.variable_reference(OBJECT, object_id: value.bits)!);
}

fn InspectType*? Dap.load_inspect_fields(&self, ulong id)
{
    InspectType* info = self.inspect_type(id)!;
    if (info.fields_loaded) return info;
    Bytes query;
    query.tinit(); query.put(id, self.debugger.client.reference_size);
    char[] reply = self.debugger.client.request(2, 4, query.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    int count = (int)cursor.number(4)!;
    if (count < 0) return INVALID_PACKET~;
    List{InspectField} fields;
    fields.tinit();
    for (int i = 0; i < count; i++)
    {
        InspectField field;
        field.id = cursor.number(self.debugger.client.field_size)!;
        field.name = cursor.text()!.copy(tmem);
        field.signature = cursor.text()!.copy(tmem);
        field.owner = jvm_type(info.signature)!;
        uint flags = (uint)cursor.number(4)!;
        if (flags & 8) continue; // Static state is not part of this instance.
        jvm_type(field.signature)!;
        fields.push(field);
    }
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    ulong superclass;
    if (info.tag == 1)
    {
        char[] parent = self.debugger.client.request(3, 1, query.array_view())!;
        defer free(parent);
        cursor = { .bytes = parent };
        superclass = cursor.number(self.debugger.client.reference_size)!;
        if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    }
    info.fields = fields;
    info.superclass = superclass;
    info.fields_loaded = true;
    return info;
}

fn Object*? Dap.object_variables(&self, ulong id, int start, int count)
{
    InspectType* actual = self.object_type(id)!;
    ulong class_id = actual.id;
    List{InspectField} fields;
    fields.tinit();
    List{ulong} visited;
    visited.tinit();
    while (class_id)
    {
        if (visited.contains(class_id)) return INVALID_PACKET~;
        visited.push(class_id);
        InspectType* info = self.load_inspect_fields(class_id)!;
        fields.push_all(info.fields.array_view());
        class_id = info.superclass;
    }
    Object* variables = arr();
    int remaining = (int)fields.len() - start;
    if (remaining <= 0) return variables;
    int length = count ? count : VARIABLE_PAGE;
    if (length > remaining) length = remaining;
    InspectField[] slice = fields.array_view()[start:length];
    Bytes query;
    query.tinit(); query.put(id, self.debugger.client.object_size); query.put((ulong)length, 4);
    foreach (field : slice) query.put(field.id, self.debugger.client.field_size);
    char[] reply = self.debugger.client.request(9, 2, query.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    if (cursor.number(4)! != (ulong)length) return INVALID_PACKET~;
    for (int i = 0; i < length; i++)
    {
        InspectField field = slice[i];
        String name = field.name;
        foreach (other : fields)
            if (other.name == field.name && other.id != field.id) name = string::tformat("%s.%s", field.owner, field.name);
        JvmValue value = read_jvm_value(&cursor, self.debugger.client.object_size)!;
        variables.push(self.inspect_value(name, field.signature, value)!);
    }
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    if (!count && remaining > length)
    {
        variables.push(display_variable("<more fields>", "Expand next page", "",
            self.variable_reference(OBJECT, object_id: id, offset: start + length)!));
    }
    return variables;
}

fn Object*? Dap.array_variables(&self, VariableReference reference, int start, int count)
{
    Object* variables = arr();
    int remaining = reference.length - start;
    if (remaining <= 0) return variables;
    int length = count ? count : VARIABLE_PAGE;
    if (length > remaining) length = remaining;
    InspectType* info = self.object_type(reference.object_id)!;
    if (!info.signature.starts_with("[")) return INVALID_PACKET~;
    String component = info.signature[1..];
    Bytes query;
    query.tinit(); query.put(reference.object_id, self.debugger.client.object_size);
    query.put((ulong)start, 4); query.put((ulong)length, 4);
    char[] reply = self.debugger.client.request(13, 2, query.array_view())!;
    defer free(reply);
    Cursor cursor = { .bytes = reply };
    char tag = (char)cursor.number(1)!;
    if (!reference_tag(tag) && tag != component[0]) return INVALID_PACKET~;
    if (cursor.number(4)! != (ulong)length) return INVALID_PACKET~;
    for (int i = 0; i < length; i++)
    {
        JvmValue value = read_jvm_value(&cursor, self.debugger.client.object_size, reference_tag(tag) ? 0 : tag)!;
        if (reference_tag(tag) && !reference_tag(value.tag)) return INVALID_PACKET~;
        variables.push(self.inspect_value(string::tformat("[%s]", start + i), component, value)!);
    }
    if (cursor.offset != cursor.bytes.len) return INVALID_PACKET~;
    if (!count && remaining > length)
    {
        int next = start + length;
        Object* page = display_variable(string::tformat("[%s..]", next), "Expand next page", "",
            self.variable_reference(ARRAY, object_id: reference.object_id, offset: next, length: reference.length)!);
        page.set("indexedVariables", reference.length - next);
        variables.push(page);
    }
    return variables;
}

fn Object*? Dap.variables(&self, Object* args)
{
    int id = args.get_int("variablesReference")!;
    VariableReference* handle = self.variable_handle(id);
    if (!handle) return INVALID_DAP~;
    VariableReference reference = *handle; // Child handles can reallocate the table.
    int start;
    int count;
    if (args.has_key("start")) start = args.get_int("start")!;
    if (args.has_key("count")) count = args.get_int("count")!;
    if (start < 0 || count < 0 || count > MAX_VARIABLE_PAGE || start > int::max - reference.offset) return INVALID_DAP~;
    start += reference.offset;
    String filter = "";
    if (args.has_key("filter")) filter = args.get_string("filter")!;
    if (filter != "" && filter != "indexed" && filter != "named") return INVALID_DAP~;
    Object* variables;
    if ((filter == "indexed" && reference.kind != ARRAY) || (filter == "named" && reference.kind == ARRAY))
    {
        variables = arr();
    }
    else
    {
        switch (reference.kind)
        {
            case LOCALS: variables = self.local_variables(reference.frame_id, start, count)!;
            case OBJECT: variables = self.object_variables(reference.object_id, start, count)!;
            case ARRAY: variables = self.array_variables(reference, start, count)!;
        }
    }
    Object* body = obj(); body.set("variables", variables);
    return body;
}
