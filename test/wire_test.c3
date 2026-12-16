module kodap;

import libc;
import std::io::path, std::net, std::time, std::time::clock, std::thread;
import std::os::process;

fn bool test_contains(String text, String needle)
{
    if (try text.index_of(needle)) return true;
    return false;
}

// Test subprocesses are always drained with a deadline before joining. A broken
// transport must fail the test, not leave the runner waiting on a child process.
fn String test_capture(Process* child)
{
    Bytes output;
    output.tinit();
    Clock started = clock::now();
    while (true)
    {
        Duration left = 20 * time::SEC - started.mark().to_duration();
        assert(left > time::DURATION_ZERO, "Test subprocess timed out");
        Poll[1] polls = {{ .socket = (NativeSocket)libc::fileno(child.stdout_file), .events = PollSubscribe.ANY_READ }};
        assert(net::poll(&polls, left)!! > 0, "Test subprocess timed out");
        char[8192] buffer;
        sz count = libc::read(libc::fileno(child.stdout_file), &buffer, buffer.len);
        assert(count >= 0);
        if (count == 0) return (String)output.array_view();
        output.push_all(buffer[:count]);
        assert(output.len() <= MAX_PACKET, "Unexpectedly large test output");
    }
}

fn void test_destroy(Process* child)
{
    if (child.is_running() ?? false) (void)child.terminate();
    (void)child.join();
    (void)child.destroy();
}

struct WireTest
{
    Client peer;
    Process debugger;
    uint last_request;
}

fn void WireTest.start(&self)
{
    TcpServerSocket listener = tcp::listen("127.0.0.1", 0, 1)!!;
    defer (void)listener.close();
    int port = listener.local_port()!!;
    String root = (String)path::tcwd()!!;
    self.debugger = process::spawn({string::tformat("%s/out/kodap", root), "127.0.0.1",
        string::tformat("%s", port), "Example", "12"}, SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
    Poll[1] polls = {{ .socket = listener.sock, .events = PollSubscribe.ANY_READ }};
    assert(net::poll(&polls, 10 * time::SEC)!! > 0, "Debugger did not connect");
    self.peer.socket = tcp::accept(&listener)!!;
    self.peer.connected = true;
    self.peer.timeout = 10 * time::SEC;
    char[14] handshake;
    self.peer.read_exact(&handshake, clock::now())!!;
    assert((String)&handshake == "JDWP-Handshake");
}

fn void WireTest.close(&self)
{
    self.peer.close();
    test_destroy(&self.debugger);
}

fn void WireTest.fragment(&self, char[] bytes)
{
    foreach (i, byte : bytes)
    {
        self.peer.write_all(bytes[i:1])!!;
        // Make partial reads observable rather than relying on TCP preserving
        // write boundaries (which it explicitly does not guarantee).
        thread::sleep(time::MS)!!;
    }
}

fn uint WireTest.command(&self, char set, char command, char[] expected = {})
{
    Packet packet = self.peer.receive(clock::now())!!;
    defer free(packet.body);
    assert(!packet.reply && packet.command_set == set && packet.command == command);
    assert(packet.id > self.last_request, "JDWP request IDs must increase");
    self.last_request = packet.id;
    assert((String)packet.body == (String)expected, "Unexpected JDWP command body");
    return packet.id;
}

fn char[] wire_reply(uint id, char[] body = {}, uint length = 0)
{
    Bytes packet;
    packet.tinit();
    packet.put(length ? length : (ulong)body.len + 11, 4);
    packet.put(id, 4);
    packet.put(0x80, 1);
    packet.put(0, 2);
    packet.push_all(body);
    return packet.array_view();
}

fn void WireTest.reply(&self, uint id, char[] body = {}) => self.fragment(wire_reply(id, body));

fn char[] wire_event(char kind, uint request, char[] body)
{
    Bytes packet;
    packet.tinit();
    packet.put((ulong)body.len + 21, 4);
    packet.put(900, 4);
    packet.put(0, 1);
    packet.put(64, 1);
    packet.put(100, 1);
    packet.put(2, 1); // Suspend all
    packet.put(1, 4); // One event
    packet.put(kind, 1);
    packet.put(request, 4);
    packet.push_all(body);
    return packet.array_view();
}

fn void WireTest.expect_failure(&self, String error)
{
    String output = test_capture(&self.debugger);
    assert(self.debugger.join()!! != 0, "Malformed input unexpectedly succeeded");
    assert(test_contains(output, error), "Expected transport error was not reported");
}

fn void wire_big_endian_golden_bytes() @test
{
    Bytes bytes;
    bytes.tinit();
    bytes.put(0x01020304, 4);
    bytes.put(0x05060708090a0b0c, 8);
    bytes.put_text("A");
    char[17] expected = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 0, 0, 0, 1, 'A'};
    assert((String)bytes.array_view() == (String)&expected);
    Cursor cursor = { .bytes = &expected };
    assert(cursor.number(4)!! == 0x01020304);
    assert(cursor.number(8)!! == 0x05060708090a0b0c);
    assert(cursor.text()!! == "A");
    assert(cursor.offset == expected.len);
}

fn void wire_fragmented_packets_and_pending_breakpoint() @test
{
    WireTest test;
    test.start();
    defer test.close();
    test.fragment((char[])"JDWP-Handshake");
    uint request = test.command(1, 7);
    char[20] sizes = {0, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0, 4};
    char[4] thread = {0, 0, 0, 7};
    Bytes coalesced;
    coalesced.tinit();
    coalesced.push_all(wire_event(90, 0, &thread));
    coalesced.push_all(wire_reply(request, &sizes));
    test.peer.write_all(coalesced.array_view())!!;

    Bytes body;
    body.tinit();
    body.put(8, 1); body.put(2, 1); body.put(1, 4);
    body.put(5, 1); body.put_text("Example");
    request = test.command(15, 1, body.array_view());
    char[4] prepare = {0, 0, 0, 41};
    test.reply(request, &prepare);
    body.clear(); body.put_text("LExample;");
    request = test.command(1, 2, body.array_view());
    char[4] zero;
    test.reply(request, &zero);
    test.reply(test.command(1, 9));

    body.clear();
    body.put(7, 4); body.put(1, 1); body.put(42, 4);
    body.put_text("LExample;"); body.put(3, 4);
    test.peer.write_all(wire_event(8, 41, body.array_view()))!!;
    char[4] class_id = {0, 0, 0, 42};
    request = test.command(2, 5, &class_id);
    body.clear();
    body.put(1, 4); body.put(43, 4); body.put_text("main"); body.put_text("()V"); body.put(8, 4);
    test.reply(request, body.array_view());
    char[8] method = {0, 0, 0, 42, 0, 0, 0, 43};
    request = test.command(6, 1, &method);
    body.clear();
    body.put(0, 8); body.put(10, 8); body.put(1, 4); body.put(5, 8); body.put(12, 4);
    test.reply(request, body.array_view());
    body.clear();
    body.put(2, 1); body.put(2, 1); body.put(1, 4); body.put(7, 1); body.put(1, 1);
    body.put(42, 4); body.put(43, 4); body.put(5, 8);
    request = test.command(15, 1, body.array_view());
    char[4] breakpoint = {0, 0, 0, 44};
    test.reply(request, &breakpoint);
    test.reply(test.command(1, 9));
    body.clear();
    body.put(7, 4); body.put(1, 1); body.put(42, 4); body.put(43, 4); body.put(5, 8);
    test.peer.write_all(wire_event(2, 44, body.array_view()))!!;
    test.reply(test.command(1, 6));

    String output = test_capture(&test.debugger);
    assert(test.debugger.join()!! == 0);
    assert(test_contains(output, "PENDING Example:12"));
    assert(test_contains(output, "BOUND Example:12"));
    assert(test_contains(output, "HIT Example:12"));
}

fn void wire_invalid_handshake() @test
{
    WireTest test;
    test.start();
    defer test.close();
    test.peer.write_all((char[])"XXXXXXXXXXXXXX")!!;
    test.expect_failure("BAD_HANDSHAKE");
}

fn void wire_truncated_packet() @test
{
    WireTest test;
    test.start();
    defer test.close();
    test.peer.write_all((char[])"JDWP-Handshake")!!;
    test.command(1, 7);
    char[3] partial;
    test.peer.write_all(&partial)!!;
    test.peer.close();
    test.expect_failure("DISCONNECTED");
}

fn void wire_invalid_packet(char[] packet)
{
    WireTest test;
    test.start();
    defer test.close();
    test.peer.write_all((char[])"JDWP-Handshake")!!;
    test.command(1, 7);
    test.peer.write_all(packet)!!;
    test.expect_failure("INVALID_PACKET");
}

fn void wire_short_header_length() @test => wire_invalid_packet(wire_reply(1, length: 10));
fn void wire_oversized_packet() @test => wire_invalid_packet(wire_reply(1, length: 17 * 1024 * 1024));
fn void wire_unexpected_reply_id() @test => wire_invalid_packet(wire_reply(99));

fn void wire_short_id_sizes() @test
{
    char[1] body;
    wire_invalid_packet(wire_reply(1, &body));
}

fn void wire_unsupported_id_size() @test
{
    char[20] sizes = {0, 0, 0, 9, 0, 0, 0, 9, 0, 0, 0, 9, 0, 0, 0, 9, 0, 0, 0, 9};
    wire_invalid_packet(wire_reply(1, &sizes));
}
