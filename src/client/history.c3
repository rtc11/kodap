module kodap;

import std::io;
import std::core::mem::alloc;
import std::encoding::json;
import std::collections::object, std::collections::list;

excuse {
    INVALID_HISTORY, HISTORY_TOO_LARGE, INCOMPLETE_HISTORY, UNSUPPORTED_HISTORY,
    HISTORY_ALREADY_OPEN, HISTORY_EMPTY, HISTORY_BOUNDARY, INVALID_HISTORY_HANDLE,
    HISTORY_HANDLE_LIMIT, INVALID_HISTORY_REQUEST
}

const HISTORY_MAX_BYTES = 16 * 1024 * 1024;
const HISTORY_MAX_RECORD = 65536;
const HISTORY_MAX_MEMORY = 64 * 1024 * 1024;
const HISTORY_MAX_POSITIONS = 100000;

struct RecordedLocal
{
    String name;
    String signature;
    int slot;
    bool available;
    String value;
    String unavailable;
    int error;
}

struct RecordedFrame
{
    String class_name;
    String method;
    String descriptor;
    String source;
    long location;
    int line;
    int line_error;
    int locals_error;
    bool included;
    bool locals_truncated;
    RecordedLocal[] locals;
}

struct RecordedPosition
{
    int sequence;
    int total_frames;
    RecordedFrame[] frames;
}

enum HistoryHandleKind { FRAME, LOCALS }

struct HistoryHandle
{
    int id;
    int frame;
    HistoryHandleKind kind;
}

struct HistoryLocation
{
    String class_name; // JVM signature, e.g. Lrecording/RecordingKt;
    int line;
}

// Owns immutable snapshots. No live JVM, filesystem source lookup, expression
// execution, or JDWP fallback exists in this model. Handles are cursor-scoped;
// their monotonically increasing IDs also survive close/reopen of this object.
struct History
{
    Allocator allocator;
    List{RecordedPosition} positions;
    List{HistoryHandle} handles;
    bool open;
    bool header_seen;
    bool has_footer;
    bool recovered;
    String include;
    String end_reason;
    int end_error;
    int max_events;
    int max_frames;
    int max_locals;
    int max_bytes;
    sz cursor;
    int next_handle;
    usz memory_used;
}

fn void history_free_text(Allocator allocator, String text)
{
    if (text.len) alloc::free(allocator, text);
}

fn void History.close(&self)
{
    foreach (&position : self.positions)
    {
        foreach (&frame : position.frames)
        {
            history_free_text(self.allocator, frame.class_name); history_free_text(self.allocator, frame.method);
            history_free_text(self.allocator, frame.descriptor); history_free_text(self.allocator, frame.source);
            foreach (local : frame.locals)
            {
                history_free_text(self.allocator, local.name); history_free_text(self.allocator, local.signature);
                history_free_text(self.allocator, local.value); history_free_text(self.allocator, local.unavailable);
            }
            if (frame.locals.len) alloc::free(self.allocator, frame.locals);
        }
        if (position.frames.len) alloc::free(self.allocator, position.frames);
    }
    self.positions.free(); self.handles.free();
    history_free_text(self.allocator, self.include); history_free_text(self.allocator, self.end_reason);
    int next = self.next_handle;
    *self = { .cursor = -1, .next_handle = next };
}

fn void? History.charge(&self, usz bytes)
{
    if (bytes > HISTORY_MAX_MEMORY - self.memory_used) return HISTORY_TOO_LARGE~;
    self.memory_used += bytes;
}

fn String? History.own(&self, String text, sz limit = 4096)
{
    if (text.len > limit) return INVALID_HISTORY~;
    if (text == "") return "";
    self.charge((usz)text.len + 33)!;
    return text.copy(self.allocator);
}

fn bool history_utf8(String text)
{
    for (sz i = 0; i < text.len; i++)
    {
        uint first = text[i];
        if (first < 0x80) continue;
        int extra;
        if (first >= 0xc2 && first <= 0xdf) { extra = 1; }
        else if (first >= 0xe0 && first <= 0xef) { extra = 2; }
        else if (first >= 0xf0 && first <= 0xf4) { extra = 3; }
        else { return false; }
        if (i + extra >= text.len) return false;
        uint second = text[i + 1];
        if ((first == 0xe0 && second < 0xa0) || (first == 0xed && second > 0x9f)
            || (first == 0xf0 && second < 0x90) || (first == 0xf4 && second > 0x8f)) return false;
        for (int j = 0; j < extra; j++) if ((text[++i] & 0xc0) != 0x80) return false;
    }
    return true;
}

// Reject excessive nesting and oversized records before invoking the JSON DOM
// parser. The per-record pool is discarded after copying validated typed data.
fn void? history_json_shape(String line)
{
    if (line.len == 0 || line.len >= HISTORY_MAX_RECORD || !history_utf8(line)) return INVALID_HISTORY~;
    int depth;
    bool quoted;
    bool escaped;
    foreach (byte : line)
    {
        if (quoted)
        {
            if (escaped) { escaped = false; }
            else if (byte == '\\') { escaped = true; }
            else if (byte == '"') { quoted = false; }
            continue;
        }
        if (byte == '"') { quoted = true; }
        else if (byte == '{' || byte == '[')
        {
            if (++depth > 12) return INVALID_HISTORY~;
        }
        else if (byte == '}' || byte == ']')
        {
            if (--depth < 0) return INVALID_HISTORY~;
        }
    }
    if (quoted || depth != 0) return INVALID_HISTORY~;
}

fn String? history_nullable_text(Object* record, String key)
{
    Object* value = record.get(key)!;
    if (value.is_null()) return "";
    return record.get_string(key);
}

// Object.get_int/get_long intentionally coerce strings/floats and narrow int128
// values. A recording schema must not accept a huge value wrapping to version 1,
// a budget, a slot number, or a valid sequence number.
fn long? history_long(Object* record, String key)
{
    Object* value = record.get(key)!;
    if (!value.is_int()) return INVALID_HISTORY~;
    int128 number = record.get_int128(key)!;
    if (number < long::min || number > long::max) return INVALID_HISTORY~;
    return (long)number;
}

fn int? history_int(Object* record, String key)
{
    long number = history_long(record, key)!;
    if (number < int::min || number > int::max) return INVALID_HISTORY~;
    return (int)number;
}

fn void? History.read_header(&self, Object* record)
{
    if (record.get_string("format")! != "kodap-native-trace" || history_int(record, "version")! != 1)
    { return UNSUPPORTED_HISTORY~; }
    if (record.get_string("scope")! != "initial-thread" || record.get_string("capture")! != "primitive-locals")
    { return UNSUPPORTED_HISTORY~; }
    self.include = self.own(record.get_string("include")!, 1024)!;
    if (self.include.len < 2 || !self.include.ends_with("/")) return INVALID_HISTORY~;
    self.max_events = history_int(record, "maxEvents")!;
    self.max_bytes = history_int(record, "maxBytes")!;
    self.max_frames = history_int(record, "maxFrames")!;
    self.max_locals = history_int(record, "maxLocals")!;
    if (self.max_events < 1 || self.max_events > 1000000 || self.max_bytes < 1024
        || self.max_bytes > HISTORY_MAX_BYTES || self.max_frames < 1 || self.max_frames > 32
        || self.max_locals < 1 || self.max_locals > 128) return INVALID_HISTORY~;
    self.header_seen = true;
}

fn void? history_primitive(String signature, String value)
{
    if (value.len == 0 || value.len > 64 || signature.len != 1) return INVALID_HISTORY~;
    switch (signature[0])
    {
        case 'Z': if (value != "0" && value != "1") return INVALID_HISTORY~;
        case 'B': case 'C': case 'S': case 'I': case 'J':
            int128 integer = value.to_int128()!;
            if (integer < long::min || integer > long::max) return INVALID_HISTORY~;
            long number = (long)integer;
            if (signature == "B" && (number < -128 || number > 127)) return INVALID_HISTORY~;
            if (signature == "C" && (number < 0 || number > 65535)) return INVALID_HISTORY~;
            if (signature == "S" && (number < -32768 || number > 32767)) return INVALID_HISTORY~;
            if (signature == "I" && (number < int::min || number > int::max)) return INVALID_HISTORY~;
        case 'F': case 'D':
            // printf can emit these spellings; preserve the exact recorded text.
            if (value == "nan" || value == "-nan" || value == "inf" || value == "-inf") return;
            if (signature == "F") { value.to_float()!; }
            else { value.to_double()!; }
        default: return INVALID_HISTORY~;
    }
}

fn void? History.read_local(&self, RecordedLocal* local, Object* record)
{
    if (!record.is_map()) return INVALID_HISTORY~;
    local.name = self.own(record.get_string("name")!)!;
    local.signature = self.own(record.get_string("type")!)!;
    if (local.name == "" || local.signature == "") return INVALID_HISTORY~;
    if (history_type_end(local.signature, 0)! != local.signature.len) return INVALID_HISTORY~;
    jvm_type(local.signature)!;
    local.slot = history_int(record, "slot")!;
    if (local.slot < 0 || local.slot > 65535) return INVALID_HISTORY~;
    bool value = record.has_key("value");
    if (value == record.has_key("unavailable")) return INVALID_HISTORY~;
    local.available = value;
    if (value)
    {
        String text = record.get_string("value")!;
        history_primitive(local.signature, text)!;
        local.value = self.own(text, 64)!;
    }
    else
    {
        local.unavailable = self.own(record.get_string("unavailable")!)!;
        if (local.unavailable == "") return INVALID_HISTORY~;
    }
    if (record.has_key("error"))
    {
        local.error = history_int(record, "error")!;
        if (local.error < 1 || local.available) return INVALID_HISTORY~;
    }
}

fn void? History.read_frame(&self, RecordedFrame* frame, Object* record)
{
    if (!record.is_map()) return INVALID_HISTORY~;
    frame.class_name = self.own(record.get_string("class")!)!;
    frame.method = self.own(record.get_string("method")!)!;
    frame.descriptor = self.own(record.get_string("descriptor")!)!;
    frame.source = self.own(history_nullable_text(record, "source")!)!;
    if (frame.class_name.len < 3 || !frame.class_name.starts_with("L") || !frame.class_name.ends_with(";")
        || frame.method == "" || !frame.descriptor.starts_with("(") || !history_descriptor(frame.descriptor)) return INVALID_HISTORY~;
    frame.location = history_long(record, "location")!;
    frame.line = history_int(record, "line")!;
    frame.line_error = history_int(record, "lineError")!;
    frame.locals_error = history_int(record, "localsError")!;
    frame.included = record.get_bool("included")!;
    frame.locals_truncated = record.get_bool("localsTruncated")!;
    if (frame.location < -1 || frame.line < -1 || frame.line_error < 0 || frame.locals_error < 0) return INVALID_HISTORY~;
    Object* locals = record.get("locals")!;
    if (!locals.is_array() || locals.len() > self.max_locals || (!frame.included && locals.len() != 0)) return INVALID_HISTORY~;
    if (locals.len())
    {
        self.charge((usz)locals.len() * RecordedLocal::size + 32)!;
        frame.locals = alloc::new_array(self.allocator, RecordedLocal, locals.len());
        for (sz i = 0; i < locals.len(); i++) self.read_local(&frame.locals[i], locals.get_at(i))!;
    }
}

fn sz? history_type_end(String descriptor, sz offset, bool allow_void = false)
{
    sz dimensions;
    while (offset < descriptor.len && descriptor[offset] == '[')
    { offset++; if (++dimensions > 255) return INVALID_HISTORY~; }
    if (offset >= descriptor.len) return INVALID_HISTORY~;
    char tag = descriptor[offset++];
    if (tag == 'V' && allow_void && !dimensions) return offset;
    if (tag == 'L')
    {
        sz start = offset;
        while (offset < descriptor.len && descriptor[offset] != ';')
        {
            if (descriptor[offset] == '[' || descriptor[offset] == '(' || descriptor[offset] == ')') return INVALID_HISTORY~;
            offset++;
        }
        if (offset == start || offset == descriptor.len) return INVALID_HISTORY~;
        return offset + 1;
    }
    if (tag == 'Z' || tag == 'B' || tag == 'C' || tag == 'S' || tag == 'I' || tag == 'J' || tag == 'F' || tag == 'D') return offset;
    return INVALID_HISTORY~;
}

fn bool history_descriptor(String descriptor)
{
    if (!descriptor.starts_with("(")) return false;
    sz offset = 1;
    while (offset < descriptor.len && descriptor[offset] != ')')
    {
        sz? next = history_type_end(descriptor, offset);
        if (catch next) return false;
        offset = next;
    }
    if (offset >= descriptor.len) return false;
    sz? end = history_type_end(descriptor, offset + 1, allow_void: true);
    if (catch end) return false;
    return end == descriptor.len;
}

fn void? History.read_position(&self, Object* record)
{
    if (self.positions.len() >= self.max_events || self.positions.len() >= HISTORY_MAX_POSITIONS) return HISTORY_TOO_LARGE~;
    if (history_int(record, "sequence")! != self.positions.len() + 1 || history_int(record, "thread")! != 1) return INVALID_HISTORY~;
    Object* frames = record.get("frames")!;
    int total = history_int(record, "totalFrames")!;
    if (!frames.is_array() || frames.len() < 1 || frames.len() > self.max_frames || total < frames.len()) return INVALID_HISTORY~;
    self.charge(2 * RecordedPosition::size)!;
    RecordedPosition position = { .sequence = (int)self.positions.len() + 1, .total_frames = total };
    self.positions.push(position);
    RecordedPosition* stored = self.positions.get_ref(self.positions.len() - 1);
    self.charge((usz)frames.len() * RecordedFrame::size + 32)!;
    stored.frames = alloc::new_array(self.allocator, RecordedFrame, frames.len());
    for (sz i = 0; i < frames.len(); i++) self.read_frame(&stored.frames[i], frames.get_at(i))!;
}

fn void? History.read_record(&self, String line)
{
    history_json_shape(line)!;
    @pool()
    {
        Object* record = line.tparse_json(json::JsonFlavor.JSON)!;
        if (!record.is_map() || self.has_footer) return INVALID_HISTORY~;
        String kind = record.get_string("kind")!;
        if (!self.header_seen)
        {
            if (kind != "header") return INVALID_HISTORY~;
            self.read_header(record)!;
        }
        else if (kind == "step") { self.read_position(record)!; }
        else if (kind == "end")
        {
            if (history_int(record, "events")! != self.positions.len()) return INVALID_HISTORY~;
            self.end_reason = self.own(record.get_string("reason")!, 128)!;
            self.end_error = history_int(record, "error")!;
            if (self.end_reason == "" || self.end_error < 0) return INVALID_HISTORY~;
            self.has_footer = true;
        }
        else { return INVALID_HISTORY~; }
    };
}

fn void? History.parse(&self, String text, bool allow_incomplete)
{
    if (text.len > HISTORY_MAX_BYTES) return HISTORY_TOO_LARGE~;
    sz start;
    foreach (i, byte : text)
    {
        if (i - start >= HISTORY_MAX_RECORD) return HISTORY_TOO_LARGE~;
        if (byte != '\n') continue;
        self.read_record(text[start:i - start])!;
        if (text.len > self.max_bytes) return HISTORY_TOO_LARGE~;
        start = i + 1;
    }
    if (!self.header_seen) return INVALID_HISTORY~;
    if (start != text.len && self.has_footer) return INVALID_HISTORY~;
    if (start != text.len || !self.has_footer)
    {
        if (!allow_incomplete) return INCOMPLETE_HISTORY~;
        self.recovered = true;
    }
}

fn void? History.load(&self, String text, bool allow_incomplete = false)
{
    if (self.open) return HISTORY_ALREADY_OPEN~;
    self.allocator = mem;
    self.positions.init(self.allocator); self.handles.init(self.allocator);
    self.memory_used = 16 * RecordedPosition::size + 64 * HistoryHandle::size;
    self.cursor = -1;
    if (catch err = self.parse(text, allow_incomplete))
    {
        self.close();
        if (err == HISTORY_TOO_LARGE || err == INCOMPLETE_HISTORY || err == UNSUPPORTED_HISTORY) return err~;
        return INVALID_HISTORY~;
    }
    self.open = true;
    self.cursor = self.positions.len() - 1;
}

fn void? History.load_file(&self, String filename, bool allow_incomplete = false)
{
    if (self.open) return HISTORY_ALREADY_OPEN~;
    File input = file::open(filename, "rb")!;
    defer (void)input.close();
    Bytes bytes;
    bytes.init(mem);
    defer bytes.free();
    char[8192] buffer;
    while (true)
    {
        sz count = input.read(&buffer)!;
        if (!count) break;
        if (bytes.len() > HISTORY_MAX_BYTES - count) return HISTORY_TOO_LARGE~;
        bytes.push_all(buffer[:count]);
    }
    self.load((String)bytes.array_view(), allow_incomplete)!;
}

fn RecordedPosition*? History.current(&self)
{
    if (!self.open || self.cursor < 0) return HISTORY_EMPTY~;
    return self.positions.get_ref(self.cursor);
}

fn void? History.seek(&self, sz sequence)
{
    self.current()!;
    if (sequence < 1 || sequence > self.positions.len()) return HISTORY_BOUNDARY~;
    if (self.cursor == sequence - 1) return;
    self.cursor = sequence - 1;
    self.handles.clear();
}

fn void? History.step(&self, int direction)
{
    if (direction != -1 && direction != 1) return INVALID_HISTORY_REQUEST~;
    self.current()!;
    self.seek(self.cursor + 1 + direction)!;
}

// Future breakpoint navigation can search multiple class/line locations without
// depending on mutable local sources. This is not a recorded breakpoint-hit log.
fn void? History.find(&self, HistoryLocation[] locations, int direction)
{
    if ((direction != -1 && direction != 1) || locations.len == 0 || locations.len > 1024) return INVALID_HISTORY_REQUEST~;
    self.current()!;
    foreach (location : locations) if (location.line < 1 || location.class_name == "") return INVALID_HISTORY_REQUEST~;
    for (sz i = self.cursor + direction; i >= 0 && i < self.positions.len(); i += direction)
    {
        RecordedPosition* position = self.positions.get_ref(i);
        RecordedFrame* frame = &position.frames[0];
        foreach (location : locations)
        {
            if (location.line == frame.line && location.class_name == frame.class_name)
            { self.seek(i + 1)!; return; }
        }
    }
    return HISTORY_BOUNDARY~;
}

fn int? History.make_handle(&self, int frame, HistoryHandleKind kind)
{
    RecordedPosition* position = self.current()!;
    if (frame < 0 || frame >= position.frames.len) return INVALID_HISTORY_HANDLE~;
    foreach (handle : self.handles) if (handle.frame == frame && handle.kind == kind) return handle.id;
    if (self.next_handle == int::max) return HISTORY_HANDLE_LIMIT~;
    HistoryHandle handle = { .id = ++self.next_handle, .frame = frame, .kind = kind };
    self.handles.push(handle);
    return handle.id;
}

fn RecordedFrame*? History.resolve(&self, int id, HistoryHandleKind kind)
{
    if (!self.open || self.cursor < 0 || id < 1) return INVALID_HISTORY_HANDLE~;
    foreach (handle : self.handles)
    {
        if (handle.id == id && handle.kind == kind)
        {
            RecordedPosition* position = self.positions.get_ref(self.cursor);
            return &position.frames[handle.frame];
        }
    }
    return INVALID_HISTORY_HANDLE~;
}

fn int? History.locals_reference(&self, int frame_id)
{
    self.resolve(frame_id, FRAME)!;
    foreach (handle : self.handles) if (handle.id == frame_id) return self.make_handle(handle.frame, LOCALS);
    return INVALID_HISTORY_HANDLE~;
}
