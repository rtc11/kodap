module kodap;

import std::io;
import std::encoding::json;
import std::collections::object;

// A fresh JSON presentation: callers cannot mutate the stored history through
// returned Object pointers. No sources or application classes are loaded.
fn Object*? History.snapshot(&self)
{
    Object* result = obj();
    result.set("format", "kodap-history-view");
    result.set("readOnly", true);
    result.set("scope", "initial-thread");
    result.set("capture", "primitive-locals");
    result.set("include", self.include);
    result.set("sourcesVerified", false);
    result.set("positionCount", self.positions.len());
    result.set("hasFooter", self.has_footer);
    result.set("recovered", self.recovered);
    result.set("endReason", self.end_reason);
    result.set("endError", self.end_error);
    Object* frames = arr();
    result.set("frames", frames);
    if (!self.open) return HISTORY_EMPTY~;
    if (self.cursor < 0) { result.set("sequence", 0); return result; }
    RecordedPosition* position = self.current()!;
    result.set("sequence", position.sequence);
    result.set("totalFrames", position.total_frames);
    result.set("stackTruncated", position.total_frames > position.frames.len);
    foreach (i, frame : position.frames)
    {
        Object* entry = obj();
        int id = self.make_handle((int)i, FRAME)!;
        entry.set("id", id);
        entry.set("localsReference", self.locals_reference(id)!);
        entry.set("class", frame.class_name); entry.set("method", frame.method);
        entry.set("descriptor", frame.descriptor); entry.set("source", frame.source);
        entry.set("line", frame.line); entry.set("location", frame.location);
        entry.set("lineError", frame.line_error); entry.set("localsError", frame.locals_error);
        entry.set("included", frame.included); entry.set("localsTruncated", frame.locals_truncated);
        Object* locals = arr();
        foreach (local : frame.locals)
        {
            Object* value = obj();
            value.set("name", local.name); value.set("type", local.signature); value.set("slot", local.slot);
            if (local.available) { value.set("value", local.value); }
            else { value.set("unavailable", local.unavailable); }
            if (local.error) value.set("error", local.error);
            locals.push(value);
        }
        entry.set("locals", locals);
        frames.push(entry);
    }
    return result;
}

fn String history_json(Object* snapshot)
{
    String raw = json::marshal(tmem, snapshot);
    Bytes output;
    output.tinit();
    String hex = "0123456789abcdef";
    for (sz i = 0; i < raw.len; i++)
    {
        uint code = raw[i];
        if (code == 0xc2 && i + 1 < raw.len && raw[i + 1] >= 0x80 && raw[i + 1] <= 0x9f)
        { code = raw[++i]; }
        else if (code != 0x7f) { output.push((char)code); continue; }
        // JSON's encoder already escapes C0 controls. Also escape DEL and C1
        // controls so recorded metadata cannot send terminal control sequences.
        output.push_all((char[])"\\u00");
        output.push(hex[code >> 4]); output.push(hex[code & 15]);
    }
    return (String)output.array_view();
}

fn int history_main(String[] args)
{
    if (args.len < 3 || args.len > 5)
    {
        io::eprintfn("Usage: kodap --history <recording.jsonl> [sequence] [--allow-incomplete]");
        return 2;
    }
    bool allow_incomplete;
    int sequence;
    for (sz i = 3; i < args.len; i++)
    {
        if (args[i] == "--allow-incomplete")
        {
            if (allow_incomplete) return 2;
            allow_incomplete = true;
        }
        else
        {
            if (sequence) return 2;
            int? number = args[i].to_int();
            if (catch number) return 2;
            if (number < 1) return 2;
            sequence = number;
        }
    }
    History history;
    defer history.close();
    if (catch err = history.load_file(args[2], allow_incomplete))
    {
        io::eprintfn("Cannot open recording: %s", err);
        return 1;
    }
    if (sequence)
    {
        if (catch err = history.seek(sequence))
        {
            io::eprintfn("Cannot select recorded position: %s", err);
            return 1;
        }
    }
    Object*? snapshot = history.snapshot();
    if (catch err = snapshot)
    {
        io::eprintfn("Cannot display recorded position: %s", err);
        return 1;
    }
    io::printn(history_json(snapshot));
    return 0;
}
