module kodap;

import std::io, std::time;

fn int main(String[] args)
{
    @pool()
    {
        if (args.len == 2 && args[1] == "--dap") return dap_main();
        if (args.len >= 2 && args[1] == "--history") return history_main(args);
        if (args.len != 5)
        {
            io::eprintfn("Usage: kodap <host> <port> <binary.class.Name> <line>");
            io::eprintfn("Launch JVM with -agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:5005");
            return 2;
        }
        int? port = args[2].to_int();
        int? line = args[4].to_int();
        if (catch port) return 2;
        if (catch line) return 2;
        if (port < 1 || port > 65535 || line < 1) return 2;
        Debugger debugger;
        debugger.init();
        defer debugger.free();
        defer debugger.client.close();
        if (catch err = debugger.client.connect(args[1], port))
        {
            io::eprintfn("Connect failed: %s", err);
            return 1;
        }
        if (catch err = debugger.configure(args[3], line))
        {
            io::eprintfn("Breakpoint setup failed: %s", err);
            return 1;
        }
        if (catch err = debugger.run())
        {
            io::eprintfn("Debug session ended before breakpoint: %s", err);
            return 1;
        }
        // Dispose removes requests and resumes the target atomically. Resuming
        // first would race a short-lived target's exit against the detach reply.
        char[]? reply = debugger.client.request(1, 6);
        if (catch reply) return 1;
        free(reply);
        return 0;
    };
}
