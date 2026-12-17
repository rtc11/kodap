module kodap::recorder;

import libc;

struct RecordingOptions
{
    char* storage;
    char* output;
    char* include;
    usz include_length;
    ulong max_events;
    ulong max_bytes;
    int control_fd;
    bool pause_on_start;
    ulong control_timeout_ms;
}

fn ulong positive_limit(char* value, ulong maximum)
{
    ulong number;
    for (char* digit = value; *digit; digit++)
    {
        if (*digit < '0' || *digit > '9' || number > maximum / 10) return 0;
        number = number * 10 + *digit - '0';
    }
    return number <= maximum ? number : 0;
}

// Agent options are intentionally narrow. An explicit package and a new output
// file are required; never accidentally record an entire JVM or overwrite a
// recording. Commas in paths are not supported by this initial format.
fn bool RecordingOptions.parse(&self, char* text)
{
    if (!text || libc::strlen((ZString)text) > 8192) return false;
    self.storage = (char*)libc::strdup((ZString)text);
    if (!self.storage) return false;
    self.max_events = 10000;
    self.max_bytes = MAX_TRACE_BYTES;
    self.control_fd = -1;
    self.pause_on_start = true;
    self.control_timeout_ms = 30000;
    bool has_limit;
    bool has_bytes;
    bool has_control;
    bool has_pause;
    bool has_timeout;
    char* item = self.storage;
    while (true)
    {
        char* next = libc::strchr(item, ',');
        if (next) *next++ = 0;
        char* value = libc::strchr(item, '=');
        if (!value) return false;
        *value++ = 0;
        if (!*value) return false;
        if (libc::strcmp((ZString)item, "output") == 0)
        {
            if (self.output) return false;
            self.output = value;
        }
        else if (libc::strcmp((ZString)item, "include") == 0)
        {
            if (self.include) return false;
            self.include = value;
            self.include_length = libc::strlen((ZString)value);
            if (self.include_length > 1024 || value[self.include_length - 1] != '/') return false;
            foreach (byte : value[:self.include_length])
            {
                if (!(byte >= 'a' && byte <= 'z') && !(byte >= 'A' && byte <= 'Z')
                    && !(byte >= '0' && byte <= '9') && byte != '/' && byte != '_' && byte != '$') return false;
            }
        }
        else if (libc::strcmp((ZString)item, "maxEvents") == 0)
        {
            if (has_limit) return false;
            has_limit = true;
            self.max_events = positive_limit(value, 1000000);
            if (!self.max_events) return false;
        }
        else if (libc::strcmp((ZString)item, "maxBytes") == 0)
        {
            if (has_bytes) return false;
            has_bytes = true;
            self.max_bytes = positive_limit(value, MAX_TRACE_BYTES);
            if (self.max_bytes < 1024) return false;
        }
        else if (libc::strcmp((ZString)item, "controlFd") == 0)
        {
            if (has_control) return false;
            has_control = true;
            ulong descriptor = positive_limit(value, 2147483647);
            if (descriptor < 3) return false;
            self.control_fd = (int)descriptor;
        }
        else if (libc::strcmp((ZString)item, "pauseOnStart") == 0)
        {
            if (has_pause) return false;
            has_pause = true;
            if (libc::strcmp((ZString)value, "true") == 0) { self.pause_on_start = true; }
            else if (libc::strcmp((ZString)value, "false") == 0) { self.pause_on_start = false; }
            else { return false; }
        }
        else if (libc::strcmp((ZString)item, "controlTimeoutMs") == 0)
        {
            if (has_timeout) return false;
            has_timeout = true;
            self.control_timeout_ms = positive_limit(value, 300000);
            if (self.control_timeout_ms < 250) return false;
        }
        else { return false; }
        if (!next) break;
        item = next;
    }
    // Reserve enough space for the ASCII package filter, header, and footer
    // before creating any file, even with a very small byte budget.
    return self.output && self.include && self.include_length > 1
        && (has_control || (!has_pause && !has_timeout))
        && self.max_bytes >= self.include_length + 512;
}
