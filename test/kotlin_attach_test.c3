module kodap;

import libc;
import std::io::path, std::net, std::time, std::time::clock;
import std::os::process;

fn String test_jvm_banner(Process* child)
{
    Bytes banner;
    banner.tinit();
    Clock started = clock::now();
    while (true)
    {
        Duration left = 10 * time::SEC - started.mark().to_duration();
        assert(left > time::DURATION_ZERO, "JVM did not announce debug port");
        Poll[1] polls = {{ .socket = (NativeSocket)libc::fileno(child.stdout_file), .events = PollSubscribe.ANY_READ }};
        assert(net::poll(&polls, left)!! > 0, "JVM did not announce debug port");
        char byte;
        assert(libc::read(libc::fileno(child.stdout_file), &byte, 1) == 1, "JVM exited before attach");
        if (byte == '\n') return (String)banner.array_view();
        banner.push(byte);
        assert(banner.len() < 8192);
    }
}

// Preserve the old suite's six short-lived JVM attach runs, but compile and
// debug the real Kotlin sample instead of carrying a separate Java fixture.
fn void kotlin_repeated_cli_attach() @test
{
    String root = (String)path::tcwd()!!;
    String jar = string::tformat("%s/out/attach-sample.jar", root);
    assert(process::run({"kotlinc", "examples/kotlin/src/Main.kt", "examples/kotlin/src/Support.kt", "-include-runtime", "-d", jar},
        SpawnOptions.INHERIT_ENV, out: process::bind(2), err: process::bind(2))!! == 0);
    String[2] classes = {"sample.MainKt", "sample.Worker"};
    int[2] lines = {7, 15};
    for (int repeat = 0; repeat < 3; repeat++)
    {
        foreach (i, class_name : classes)
        {
            Process vm = process::spawn({"java", "-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:0",
                "-jar", jar}, SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
            defer test_destroy(&vm);
            String banner = test_jvm_banner(&vm);
            String prefix = "Listening for transport dt_socket at address: ";
            assert(banner.starts_with(prefix));
            String port = banner[prefix.len..].trim();
            Process debugger = process::spawn({string::tformat("%s/out/kodap", root), "127.0.0.1", port,
                class_name, string::tformat("%s", lines[i])}, SpawnOptions.INHERIT_ENV | SpawnOptions.STDERR_TO_STDOUT)!!;
            defer test_destroy(&debugger);
            String output = test_capture(&debugger);
            assert(debugger.join()!! == 0, "Kotlin attach failed");
            assert(test_contains(output, string::tformat("HIT %s:%s", class_name, lines[i])));
            test_capture(&vm);
            assert(vm.join()!! == 0, "Target JVM did not finish normally");
        }
    }
}
