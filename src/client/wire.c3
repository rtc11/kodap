module kodap;

import std::io, std::net, std::time;
import std::time::clock;
import std::collections::list;

excuse { INVALID_PACKET, DISCONNECTED, REQUEST_TIMEOUT, JDWP_ERROR, BAD_HANDSHAKE, UNSUPPORTED_EVENT }

const MAX_PACKET = 16 * 1024 * 1024;

struct Cursor
{
    char[] bytes;
    sz offset;
}

fn ulong? Cursor.number(&self, int width)
{
    if (width < 1 || width > 8 || self.offset > self.bytes.len - width) return INVALID_PACKET~;
    ulong value;
    for (int i = 0; i < width; i++) value = (value << 8) | self.bytes[self.offset++];
    return value;
}

fn String? Cursor.text(&self)
{
    ulong size = self.number(4)!;
    if (size > (ulong)(self.bytes.len - self.offset)) return INVALID_PACKET~;
    String result = (String)self.bytes[self.offset: (sz)size];
    self.offset += (sz)size;
    return result;
}

typedef Bytes = inline List{char};

fn void Bytes.put(&self, ulong value, int width)
{
    for (int i = width - 1; i >= 0; i--) self.push((char)(value >> (i * 8)));
}

fn void Bytes.put_text(&self, String value)
{
    self.put((ulong)value.len, 4);
    self.push_all((char[])value);
}

struct Packet
{
    uint id;
    bool reply;
    ushort error;
    char command_set;
    char command;
    char[] body;
}

struct Client
{
    TcpSocket socket;
    uint sequence;
    List{Packet} events;
    int field_size;
    int method_size;
    int object_size;
    int reference_size;
    int frame_size;
    Duration timeout;
    bool connected;
    ushort last_error;
}

fn void? Client.wait_readable(&self, Clock deadline)
{
    Duration remaining = self.timeout - deadline.mark().to_duration();
    if (remaining <= time::DURATION_ZERO) return REQUEST_TIMEOUT~;
    Poll[1] polls = {{ .socket = self.socket.sock, .events = PollSubscribe.ANY_READ }};
    if (net::poll(&polls, remaining)! == 0) return REQUEST_TIMEOUT~;
}

fn void? Client.read_exact(&self, char[] bytes, Clock deadline)
{
    sz offset;
    while (offset < bytes.len)
    {
        self.wait_readable(deadline)!;
        sz count = self.socket.read(bytes[offset..])!;
        if (count == 0) return DISCONNECTED~;
        offset += count;
    }
}

fn void? Client.write_all(&self, char[] bytes)
{
    sz offset;
    while (offset < bytes.len)
    {
        sz count = self.socket.write(bytes[offset..])!;
        if (count == 0) return DISCONNECTED~;
        offset += count;
    }
}

fn void? Client.connect(&self, String host, int port)
{
    self.timeout = 10 * time::SEC;
    self.events.init(mem);
    self.socket = tcp::connect(host, port, self.timeout)!;
    self.connected = true;
    self.write_all((char[])"JDWP-Handshake")!;
    char[14] handshake;
    self.read_exact(&handshake, clock::now())!;
    if ((String)&handshake != "JDWP-Handshake") return BAD_HANDSHAKE~;
    char[] sizes = self.request(1, 7)!;
    defer free(sizes);
    Cursor cursor = { .bytes = sizes };
    self.field_size = (int)cursor.number(4)!;
    self.method_size = (int)cursor.number(4)!;
    self.object_size = (int)cursor.number(4)!;
    self.reference_size = (int)cursor.number(4)!;
    self.frame_size = (int)cursor.number(4)!;
    int[5] widths = {self.field_size, self.method_size, self.object_size, self.reference_size, self.frame_size};
    foreach (width : widths) if (width < 1 || width > 8) return INVALID_PACKET~;
}

fn void Client.close(&self)
{
    foreach (packet : self.events) free(packet.body);
    self.events.free();
    if (self.connected) (void)self.socket.close();
    self.connected = false;
}

fn Packet? Client.receive(&self, Clock deadline)
{
    char[11] header;
    self.read_exact(&header, deadline)!;
    Cursor cursor = { .bytes = &header };
    ulong length = cursor.number(4)!;
    if (length < 11 || length > MAX_PACKET) return INVALID_PACKET~;
    Packet packet;
    packet.id = (uint)cursor.number(4)!;
    char flags = (char)cursor.number(1)!;
    if (flags != 0 && flags != 0x80) return INVALID_PACKET~;
    packet.reply = (flags & 0x80) != 0;
    if (packet.reply) { packet.error = (ushort)cursor.number(2)!; }
    else
    {
        packet.command_set = (char)cursor.number(1)!;
        packet.command = (char)cursor.number(1)!;
    }
    packet.body = mem::new_array(char, (sz)length - 11);
    defer catch free(packet.body);
    self.read_exact(packet.body, deadline)!;
    return packet;
}

// One owner reads the socket. Events received while awaiting replies are queued.
fn char[]? Client.request(&self, char set, char command, char[] body = {},
    ushort expected_error = 0, ushort second_expected_error = 0)
{
    Bytes bytes;
    bytes.tinit();
    uint id = ++self.sequence;
    self.last_error = 0;
    bytes.put((ulong)body.len + 11, 4);
    bytes.put(id, 4);
    bytes.put(0, 1);
    bytes.put(set, 1);
    bytes.put(command, 1);
    bytes.push_all(body);
    self.write_all(bytes.array_view())!;
    Clock deadline = clock::now();
    while (true)
    {
        Packet packet = self.receive(deadline)!;
        if (!packet.reply)
        {
            self.events.push(packet);
            continue;
        }
        if (packet.id != id)
        {
            free(packet.body);
            return INVALID_PACKET~;
        }
        if (packet.error)
        {
            self.last_error = packet.error;
            if (packet.error != expected_error && packet.error != second_expected_error)
            {
                io::eprintfn("JDWP command %s/%s failed: error %s", set, command, packet.error);
            }
            free(packet.body);
            return JDWP_ERROR~;
        }
        return packet.body;
    }
}

fn void? Client.resume(&self)
{
    char[] reply = self.request(1, 9)!;
    free(reply);
}

fn Packet? Client.next_event(&self)
{
    // User code may run arbitrarily long. Only an in-flight packet or command
    // has a deadline; an otherwise idle debug session does not expire.
    Poll[1] polls = {{ .socket = self.socket.sock, .events = PollSubscribe.ANY_READ }};
    net::poll(&polls, net::POLL_FOREVER)!;
    return self.receive(clock::now());
}

fn void? Client.clear_event(&self, char kind, uint request)
{
    Bytes body;
    body.tinit();
    body.put(kind, 1);
    body.put(request, 4);
    char[] reply = self.request(15, 2, body.array_view())!;
    free(reply);
}
