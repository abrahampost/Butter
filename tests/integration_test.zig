//! Integration tests for the Butter language: each case is a complete
//! .butter program (tests/cases/<name>.butter) run end to end through the
//! same loader -> compiler -> VM pipeline the CLI uses, with everything it
//! prints compared byte for byte against tests/cases/<name>.expected.
//!
//! Unlike src/*.zig's unit tests, these never touch a Chunk, AST, or
//! opcode by hand — only Butter source text in and printed output out —
//! so they exercise the language as a user's program actually experiences
//! it, and catch regressions a single stage's own unit tests might miss.
//!
//! Cases are standard textbook programs/problems (FizzBuzz, factorial,
//! Fibonacci, sorting, a sieve, gcd/lcm, binary search, Collatz, the first
//! N primes via break/continue-optimized trial division, array stats, the
//! quadratic formula via the bundled math stdlib, word stats via the
//! bundled string stdlib, and index-based list deletion alongside map
//! deletion) chosen to exercise recursion, loops, fixed/generic arrays,
//! bool arrays, and imports together, the way a real program would.

const std = @import("std");
const builtin = @import("builtin");
const butter = @import("butter");

/// Runs `source` as a Butter program and returns everything it printed.
/// Caller owns the returned slice.
fn run(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    return runWithArgs(allocator, source, &.{});
}

/// Same as `run`, but with `args` available to the program as `args`
/// (ISA.bnf's PUSH_ARGS) instead of the default empty list.
fn runWithArgs(allocator: std.mem.Allocator, source: []const u8, args: []const []const u8) ![]u8 {
    var loader = butter.module.Loader.init(allocator, std.testing.io, std.Io.Dir.cwd());
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var vm = butter.vm.Vm.init(allocator);
    try vm.run(&compiled, .{ .out = &out.writer, .args = args });

    return out.toOwnedSlice();
}

/// Runs tests/cases/<name>.butter and asserts its output matches
/// tests/cases/<name>.expected exactly.
fn expectCaseOutput(comptime name: []const u8) !void {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/" ++ name ++ ".butter");
    const expected = @embedFile("cases/" ++ name ++ ".expected");

    const actual = try run(allocator, source);
    defer allocator.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}

/// Same as `expectCaseOutput`, but running with `args` available to the
/// program as `args`.
fn expectCaseOutputWithArgs(comptime name: []const u8, args: []const []const u8) !void {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/" ++ name ++ ".butter");
    const expected = @embedFile("cases/" ++ name ++ ".expected");

    const actual = try runWithArgs(allocator, source, args);
    defer allocator.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}

/// Same as `run`, but with `env` available to the program via
/// `getenv`/`hasenv` (ISA.bnf section 15) instead of the default empty
/// environment.
///
/// Injected rather than set on this test process: the VM never reads a
/// process-wide environment itself (`Vm.Host`'s whole point), so a case
/// driven this way is deterministic and can't be perturbed by whatever the
/// machine running the suite happens to have exported — the same reason
/// `runWithArgs` hands `args` over directly instead of re-invoking the CLI.
fn runWithEnv(allocator: std.mem.Allocator, source: []const u8, env: []const butter.vm.Host.EnvVar) ![]u8 {
    var loader = butter.module.Loader.init(allocator, std.testing.io, std.Io.Dir.cwd());
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var vm = butter.vm.Vm.init(allocator);
    try vm.run(&compiled, .{ .out = &out.writer, .env = env });

    return out.toOwnedSlice();
}

/// Same as `expectCaseOutput`, but running with `env` available to the
/// program as `getenv`/`hasenv`.
fn expectCaseOutputWithEnv(comptime name: []const u8, env: []const butter.vm.Host.EnvVar) !void {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/" ++ name ++ ".butter");
    const expected = @embedFile("cases/" ++ name ++ ".expected");

    const actual = try runWithEnv(allocator, source, env);
    defer allocator.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}

/// Same as `run`, but with `Host.rng_seed` set, so `random()`/
/// `random(start, end)` (ISA.bnf section 18) are exactly reproducible
/// without needing any clock access at all — the deterministic test mode
/// this feature needs to be testable end to end.
fn runWithSeed(allocator: std.mem.Allocator, source: []const u8, seed: u64) ![]u8 {
    var loader = butter.module.Loader.init(allocator, std.testing.io, std.Io.Dir.cwd());
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var vm = butter.vm.Vm.init(allocator);
    try vm.run(&compiled, .{ .out = &out.writer, .rng_seed = seed });

    return out.toOwnedSlice();
}

/// Same as `expectCaseOutput`, but running with `Host.rng_seed` set.
fn expectCaseOutputWithSeed(comptime name: []const u8, seed: u64) !void {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/" ++ name ++ ".butter");
    const expected = @embedFile("cases/" ++ name ++ ".expected");

    const actual = try runWithSeed(allocator, source, seed);
    defer allocator.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}

/// Runs tests/cases/<name>.butter with a real filesystem available to it,
/// rooted at a scratch directory of its own that is deleted afterward.
///
/// The other case runners deliberately supply no `Host.fs`, so `open` in
/// them is `RuntimeError.FilesUnavailable` — fine for cases that never
/// touch a file, but the file and stream errors can't be reached that way
/// at all. The scratch directory lives under `.zig-cache` (already
/// gitignored, already this build's own scratch space), and is named after
/// the case so two of them could never collide.
fn expectCaseOutputWithFs(comptime name: []const u8) !void {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/" ++ name ++ ".butter");
    const expected = @embedFile("cases/" ++ name ++ ".expected");

    const io = std.testing.io;
    const scratch_path = ".zig-cache/butter-test-" ++ name;

    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, scratch_path) catch {}; // left over from an interrupted run
    var scratch = try cwd.createDirPathOpen(io, scratch_path, .{});
    defer {
        scratch.close(io);
        cwd.deleteTree(io, scratch_path) catch {};
    }

    var loader = butter.module.Loader.init(allocator, io, cwd);
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var vm = butter.vm.Vm.init(allocator);
    try vm.run(&compiled, .{ .out = &out.writer, .fs = .{ .io = io, .dir = scratch } });

    try std.testing.expectEqualStrings(expected, out.written());
}

/// Runs tests/cases/<name>.butter with subprocess-spawning access (a real
/// `std.testing.tmpDir` for `Host.process`'s working directory, mirroring
/// `expectCaseOutputWithFs`'s own scratch-directory setup) AND `args`
/// available to it — the combination `exec` (ISA.bnf section 17) needs to
/// be exercised end to end: the actual command run differs per host OS
/// (there is no single program name every platform has), so it's supplied
/// as `args` from here rather than hardcoded into the `.butter` source,
/// exactly the way `expectCaseOutputWithArgs` injects `args` for the same
/// portability reason.
fn expectCaseOutputWithProcess(comptime name: []const u8, args: []const []const u8) !void {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/" ++ name ++ ".butter");
    const expected = @embedFile("cases/" ++ name ++ ".expected");

    const io = std.testing.io;
    const scratch_path = ".zig-cache/butter-test-" ++ name;

    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, scratch_path) catch {}; // left over from an interrupted run
    var scratch = try cwd.createDirPathOpen(io, scratch_path, .{});
    defer {
        scratch.close(io);
        cwd.deleteTree(io, scratch_path) catch {};
    }

    var loader = butter.module.Loader.init(allocator, io, cwd);
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var vm = butter.vm.Vm.init(allocator);
    try vm.run(&compiled, .{
        .out = &out.writer,
        .args = args,
        .process = .{ .io = io, .dir = scratch },
    });

    try std.testing.expectEqualStrings(expected, out.written());
}

/// Runs tests/cases/<name>.butter with network access and one argument: a
/// port that was free a moment ago.
fn expectCaseOutputWithNet(comptime name: []const u8) !void {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/" ++ name ++ ".butter");
    const expected = @embedFile("cases/" ++ name ++ ".expected");
    const io = std.testing.io;

    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var probe = try any_port.listen(io, .{});
    var port_buf: [5]u8 = undefined;
    const port = try std.fmt.bufPrint(&port_buf, "{d}", .{probe.socket.address.getPort()});
    probe.deinit(io);

    var loader = butter.module.Loader.init(allocator, io, std.Io.Dir.cwd());
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var vm = butter.vm.Vm.init(allocator);
    try vm.run(&compiled, .{ .out = &out.writer, .args = &.{port}, .net = io, .clock = io });

    try std.testing.expectEqualStrings(expected, out.written());
}

/// Runs `source` with `args` and returns both everything it printed and
/// the process exit code it requested via `exit` (ISA.bnf's EXIT) — `null`
/// for a program that falls off the end (an ordinary HALT) without ever
/// calling `exit` itself. Caller owns `output`.
fn runCapture(allocator: std.mem.Allocator, source: []const u8, args: []const []const u8) !struct { output: []u8, exit_code: ?u8 } {
    var loader = butter.module.Loader.init(allocator, std.testing.io, std.Io.Dir.cwd());
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var vm = butter.vm.Vm.init(allocator);
    try vm.run(&compiled, .{ .out = &out.writer, .args = args, .clock = std.testing.io });

    return .{ .output = try out.toOwnedSlice(), .exit_code = vm.exit_code };
}

test "fizzbuzz: Fizz/Buzz/FizzBuzz/number for 1..20" {
    try expectCaseOutput("fizzbuzz");
}

test "factorial: 0! through 10!, computed iteratively" {
    try expectCaseOutput("factorial");
}

test "fibonacci: fib(0) through fib(9), computed recursively" {
    try expectCaseOutput("fibonacci");
}

test "bubble_sort: sorts a fixed-size array ascending in place" {
    try expectCaseOutput("bubble_sort");
}

test "sieve_of_eratosthenes: primes up to 30 via a bool array" {
    try expectCaseOutput("sieve_of_eratosthenes");
}

test "gcd_lcm: greatest common divisor and least common multiple" {
    try expectCaseOutput("gcd_lcm");
}

test "binary_search: found and not-found cases over a sorted array" {
    try expectCaseOutput("binary_search");
}

test "collatz: step counts for the first 20 positive integers" {
    try expectCaseOutput("collatz");
}

test "break_continue: the first 10 primes via trial division, break-optimized and continue-filtered" {
    try expectCaseOutput("break_continue");
}

test "array_stats: sum, float average, min, and max of an array" {
    try expectCaseOutput("array_stats");
}

test "list_delete: delete(list, i) removes/returns an element and shifts the rest down, alongside delete's unchanged map form" {
    try expectCaseOutput("list_delete");
}

test "quadratic_formula: roots via the bundled math stdlib's sqrt/pow" {
    try expectCaseOutput("quadratic_formula");
}

test "string_indexing: hand-rolled key=value;... parsing via s[i]/s[a..b]" {
    try expectCaseOutput("string_indexing");
}

test "strings: concatenation and lexicographic ordering, incl. a bubble sort" {
    try expectCaseOutput("strings");
}

test "parse_numbers: int(...)/float(...) parse strings into numbers" {
    try expectCaseOutput("parse_numbers");
}

test "escapes: \\n/\\t/\\\\/\\\" decode inside string literals" {
    try expectCaseOutput("escapes");
}

test "string_utils: word stats via the bundled string stdlib's split/join/trim/case/pad/classify" {
    try expectCaseOutput("string_utils");
}

test "try_catch: one caught case per catchable RuntimeError a program can raise" {
    try expectCaseOutputWithFs("try_catch");
}

test "throw: a program raising and catching its own Error values, nested, re-thrown, and several frames deep" {
    try expectCaseOutput("throw");
}

test "callback: a named function passed as a value, through both a parameter and a local, then called dynamically" {
    try expectCaseOutput("callback");
}

test "string_interpolation: ${expr} spliced into string literals, incl. structs, enums, maps, and nesting" {
    try expectCaseOutput("string_interpolation");
}

test "args: the bare 'args' keyword sees the host's argv, in order" {
    try expectCaseOutputWithArgs("args", &.{ "alpha", "beta", "gamma" });
}

test "args: with no host args, 'args' is an empty list" {
    const allocator = std.testing.allocator;
    const actual = try run(allocator, "print len(args)\n");
    defer allocator.free(actual);
    try std.testing.expectEqualStrings("0\n", actual);
}

test "env: getenv/hasenv drive an override-the-default config pattern" {
    try expectCaseOutputWithEnv("env", &.{
        .{ .name = "EDITOR", .value = "vim" },
        .{ .name = "QUIET", .value = "" },
        .{ .name = "BUTTER_WIDTH", .value = "40" },
        .{ .name = "HOME", .value = "/home/ada" },
    });
}

test "env: with no host env, every variable is unset" {
    const allocator = std.testing.allocator;
    const actual = try run(allocator, "print hasenv(\"HOME\")\nprint len(getenv(\"HOME\"))\n");
    defer allocator.free(actual);
    try std.testing.expectEqualStrings("false\n0\n", actual);
}

test "dir_ops: exists/listDir/remove/rename/mkdir against a real scratch directory" {
    try expectCaseOutputWithFs("dir_ops");
}

test "io_read_file: the bundled io stdlib's readFile against a real scratch file" {
    try expectCaseOutputWithFs("io_read_file");
}

test "time_random: random()/random(a, b) are exactly reproducible under a fixed seed" {
    try expectCaseOutputWithSeed("time_random", 20260804);
}

test "exec: spawns a real process and captures stdout/stderr/exit_code" {
    // No single program name exists on every host OS, so the command run
    // here is chosen per-platform via `builtin.os.tag` and handed to the
    // `.butter` source as `args` (see `expectCaseOutputWithProcess`'s own
    // comment) — `[Console]::Out.Write`/`.Error.Write` on Windows and
    // `printf` on POSIX are both chosen specifically because neither
    // appends a trailing newline on its own, so the captured "hello"/
    // "world" bytes are exactly what tests/cases/exec.expected asserts,
    // with no platform-specific CRLF-vs-LF ambiguity to account for.
    const args: []const []const u8 = if (builtin.os.tag == .windows)
        &.{
            "powershell",
            "-NoProfile",
            "-Command",
            "[Console]::Out.Write('hello'); [Console]::Error.Write('world'); exit 7",
        }
    else
        &.{ "/bin/sh", "-c", "printf %s hello; printf %s world 1>&2; exit 7" };

    try expectCaseOutputWithProcess("exec", args);
}

test "http_messages: requests, headers and responses from the bundled HTTP module" {
    try expectCaseOutputWithNet("http_messages");
}

test "http_routes: routing, middleware and errors through handle" {
    try expectCaseOutputWithNet("http_routes");
}

fn runOnThread(vm: *butter.vm.Vm, program: anytype, host: butter.vm.Host, failure: *?anyerror) void {
    vm.run(program, host) catch |err| {
        failure.* = err;
    };
}

/// What a raw client sends, and what the reply must be. `body` is compared
/// exactly unless null; `contains` may appear anywhere in the reply.
const Exchange = struct {
    send: []const u8,
    status: []const u8,
    body: ?[]const u8 = null,
    contains: []const u8 = "",

    fn run(self: Exchange, io: std.Io, address: std.Io.net.IpAddress) !void {
        const allocator = std.testing.allocator;
        var attempt: usize = 0;
        const stream = while (true) : (attempt += 1) {
            break address.connect(io, .{ .mode = .stream, .protocol = .tcp }) catch |err| {
                if (attempt == 100) return err;
                try io.sleep(.fromMilliseconds(20), .awake);
                continue;
            };
        };
        defer stream.close(io);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writer.interface.writeAll(self.send);
        try writer.interface.flush();
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const reply = try reader.interface.allocRemaining(allocator, .limited(4096));
        defer allocator.free(reply);

        const line_end = std.mem.indexOf(u8, reply, "\r\n") orelse reply.len;
        try std.testing.expectEqualStrings(self.status, reply[0..line_end]);
        if (std.mem.indexOf(u8, reply, self.contains) == null) {
            std.debug.print("reply lacks '{s}':\n{s}\n", .{ self.contains, reply });
            return error.TestUnexpectedResult;
        }
        if (self.body) |body| {
            const head_end = std.mem.indexOf(u8, reply, "\r\n\r\n") orelse return error.MissingBlankLine;
            try std.testing.expectEqualStrings(body, reply[head_end + 4 ..]);
        }
    }
};

test "http_server: raw requests over a socket, valid and malformed" {
    const exchanges = [_]Exchange{
        .{ .send = "GET /echo?a=1 HTTP/1.1\r\nHost: x\r\n\r\n", .status = "HTTP/1.1 200 OK", .body = "GET a=1 []", .contains = "\r\nX-Extra: yes\r\n" },
        .{ .send = "POST /echo HTTP/1.1\r\nhost:x\r\nCONTENT-LENGTH: 5\r\n\r\nhello and more", .status = "HTTP/1.1 200 OK", .body = "POST a= [hello]" },
        .{ .send = "HEAD /echo HTTP/1.1\r\nHost: x\r\n\r\n", .status = "HTTP/1.1 200 OK", .body = "", .contains = "\r\nContent-Length: 10\r\n" },
        .{ .send = "GET /echo HTTP/1.0\r\n\r\n", .status = "HTTP/1.1 200 OK", .body = "GET a= []", .contains = "\r\nConnection: close\r\n" },
        .{ .send = "POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 1001\r\n\r\n", .status = "HTTP/1.1 413 Content Too Large", .contains = "request body too large" },
        // Told to go ahead, but the body never comes.
        .{ .send = "POST /echo HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n", .status = "HTTP/1.1 100 Continue", .body = "" },
        .{ .send = "GET /empty HTTP/1.1\r\nHost: x\r\n\r\n", .status = "HTTP/1.1 204 No Content", .body = "" },
        .{ .send = "GET /echo HTTP/1.1\r\n\r\n", .status = "HTTP/1.1 400 Bad Request", .contains = "missing Host" },
        .{ .send = "GET /echo HTTP/1.1\r\nHost: x\r\nHost: y\r\n\r\n", .status = "HTTP/1.1 400 Bad Request", .contains = "repeated Host" },
        .{ .send = "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab", .status = "HTTP/1.1 400 Bad Request", .contains = "repeated Content-Length" },
        .{ .send = "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .status = "HTTP/1.1 400 Bad Request", .contains = "chunked" },
        .{ .send = "GET /echo HTTP/1.1\r\nHost : x\r\n\r\n", .status = "HTTP/1.1 400 Bad Request", .contains = "malformed header" },
        .{ .send = "GET /echo HTTP/2\r\nHost: x\r\n\r\n", .status = "HTTP/1.1 505 HTTP Version Not Supported" },
        .{ .send = "GET /" ++ "a" ** 600 ++ " HTTP/1.1\r\nHost: x\r\n\r\n", .status = "HTTP/1.1 431 Request Header Fields Too Large" },
        .{ .send = "nonsense\r\n\r\n", .status = "HTTP/1.1 400 Bad Request", .contains = "malformed request line" },
        // The client goes silent partway through, then never sends anything.
        .{ .send = "GET /echo HT", .status = "" },
        .{ .send = "", .status = "" },
        .{ .send = "GET /echo HTTP/1.1\r\nHost: x\r\n\r\n", .status = "HTTP/1.1 200 OK", .body = "GET a= []" },
    };

    const source =
        \\import "http.std.butter"
        \\func echo(Request req) -> Response {
        \\    string a := ""
        \\    if has(req.query, "a") { a := req.query["a"] }
        \\    Response res := respondText("${req.method} a=${a} [${req.body}]")
        \\    res.headers.set("X-Extra", "yes")
        \\    return res
        \\}
        \\func empty(Request req) -> Response { return respond(204, "", "") }
        \\App app := appNew()
        \\app.log.level := "warn"
        \\app.timeoutMs := 200
        \\app.maxHeadBytes := 500
        \\app.maxBodyBytes := 1000
        \\app.get("/echo", echo)
        \\app.post("/echo", echo)
        \\app.get("/empty", empty)
        \\int listener := listen(int(args[0]))
        \\for i in 0..int(args[1]) { app.serveOne(listener) }
        \\close listener
    ;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var probe = try any_port.listen(io, .{});
    const port = probe.socket.address.getPort();
    probe.deinit(io);
    var port_buf: [5]u8 = undefined;
    const port_text = try std.fmt.bufPrint(&port_buf, "{d}", .{port});

    var loader = butter.module.Loader.init(allocator, io, std.Io.Dir.cwd());
    defer loader.deinit();
    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);
    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();
    var compiled = try compiler.compileModules(modules.entry_index, modules.units);
    defer compiled.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var vm = butter.vm.Vm.init(allocator);
    var failure: ?anyerror = null;
    const args: []const []const u8 = &.{ port_text, std.fmt.comptimePrint("{d}", .{exchanges.len}) };
    const host: butter.vm.Host = .{ .out = &out.writer, .args = args, .net = io, .clock = io };
    const thread = try std.Thread.spawn(.{}, runOnThread, .{ &vm, &compiled, host, &failure });
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    // Every exchange runs even after a failure: the server waits for them all.
    var first_error: ?anyerror = null;
    for (exchanges, 0..) |exchange, i| exchange.run(io, address) catch |err| {
        std.debug.print("exchange {d} failed: {t}\n", .{ i, err });
        if (first_error == null) first_error = err;
    };
    thread.join();
    if (first_error) |err| return err;
    try std.testing.expectEqual(@as(?anyerror, null), failure);
    // The two clients that stopped partway each get a warning; the one that
    // sent nothing doesn't.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "\n"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "SocketTimeout"));
}

test "the HTTP module's logger writes one valid JSON object per line" {
    const allocator = std.testing.allocator;
    const result = try runCapture(allocator,
        \\import "http.std.butter"
        \\Request req := requestNew("GET", "/")
        \\Logger log := req.log.with({"service": "api"})
        \\log.debug("hidden", {"n": 0})
        \\log.info("quote \" and " + chr(255) + chr(195) + chr(169), {"n": 1, "msg": "ignored", "service": "ignored"})
        \\log.level := "error"
        \\log.warn("hidden", {"n": 2})
        \\log.error("shown", {"nested": {"list": [1, 2]}})
        \\log.level := "off"
        \\log.error("hidden", {"n": 3})
    , &.{});
    defer allocator.free(result.output);

    const Line = struct { time: []const u8, level: []const u8, msg: []const u8, service: []const u8 };
    const expected = [_]Line{
        .{ .time = "", .level = "info", .msg = "quote \" and ?é", .service = "api" },
        .{ .time = "", .level = "error", .msg = "shown", .service = "api" },
    };
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, result.output, "\n"), '\n');
    for (expected) |want| {
        const line = lines.next() orelse return error.MissingLogLine;
        const got = try std.json.parseFromSlice(Line, allocator, line, .{ .ignore_unknown_fields = true });
        defer got.deinit();
        try std.testing.expectEqualStrings(want.level, got.value.level);
        try std.testing.expectEqualStrings(want.msg, got.value.msg);
        try std.testing.expectEqualStrings(want.service, got.value.service);
        try std.testing.expectEqual("2026-12-30T16:55:22Z".len, got.value.time.len);
    }
    try std.testing.expectEqual(@as(?[]const u8, null), lines.next());
}

test "json_text: parseJson/parseJsonList round-trip, large input and rejected roots" {
    try expectCaseOutput("json_text");
}

test "sockets: loopback connections, timeouts, and every socket error" {
    try expectCaseOutputWithNet("sockets");
}

test "exec_stdin: pipes bytes into the child's stdin and they round-trip via stdout" {
    // `cat` on POSIX and `[Console]::In.ReadToEnd()` on Windows both read
    // all of stdin and write it straight back out, unmodified and with no
    // extra trailing newline, chosen for the same reason the plain `exec`
    // test above picks its own per-platform command — see this file's
    // `exec` test and `expectCaseOutputWithProcess`'s own comment.
    const args: []const []const u8 = if (builtin.os.tag == .windows)
        &.{
            "powershell",
            "-NoProfile",
            "-Command",
            "[Console]::Out.Write([Console]::In.ReadToEnd())",
        }
    else
        &.{ "/bin/sh", "-c", "cat" };

    try expectCaseOutputWithProcess("exec_stdin", args);
}

// ---- exit_code: a grep-style tool built on `args` + `exit` ------------
//
// Same case source (tests/cases/exit_code.butter) run three ways — found,
// not found, no argument at all — each asserting both what it printed and
// the process exit code it requested, the way a shell script driving a
// real `grep`/`diff`-style CLI tool would actually observe it.

test "exit_code: the needle is found, prints a match and exits 0" {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/exit_code.butter");

    const result = try runCapture(allocator, source, &.{"cat"});
    defer allocator.free(result.output);

    try std.testing.expectEqualStrings("found: cat\n", result.output);
    try std.testing.expectEqual(@as(?u8, 0), result.exit_code);
}

test "exit_code: the needle is absent, prints nothing found and exits 1" {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/exit_code.butter");

    const result = try runCapture(allocator, source, &.{"shark"});
    defer allocator.free(result.output);

    try std.testing.expectEqualStrings("not found: shark\n", result.output);
    try std.testing.expectEqual(@as(?u8, 1), result.exit_code);
}

test "exit_code: no needle given, prints usage and exits 2" {
    const allocator = std.testing.allocator;
    const source = @embedFile("cases/exit_code.butter");

    const result = try runCapture(allocator, source, &.{});
    defer allocator.free(result.output);

    try std.testing.expectEqualStrings("usage: exit_code <needle>\n", result.output);
    try std.testing.expectEqual(@as(?u8, 2), result.exit_code);
}

// ---- Error-path cases ------------------------------------------------
//
// Programs that are expected to fail: no .expected file (there is nothing
// printed to check), just the RuntimeError the VM must report.

test "division by zero is a runtime error" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.DivisionByZero, run(allocator, "print 1 / 0\n"));
}

test "indexing past an array's length is a runtime error" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.IndexOutOfBounds, run(allocator, "int[3] a\nprint a[5]\n"));
}

test "indexing past a string's length is a runtime error" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.IndexOutOfBounds, run(allocator, "string s := \"hi\"\nprint s[5]\n"));
}

test "slicing a string with start > end is a runtime error" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.IndexOutOfBounds, run(allocator, "string s := \"hi\"\nprint s[2..0]\n"));
}

test "assigning through a string index is a runtime error (strings are read-only)" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.TypeMismatch, run(allocator, "string s := \"hi\"\ns[0] := \"X\"\n"));
}

test "int(...) on a malformed string is a runtime error" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.NumberParseFailed, run(allocator, "print int(\"not a number\")\n"));
}

test "float(...) on a non-string value is a runtime error" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.TypeMismatch, run(allocator, "print float(true)\n"));
}

test "int(x) on a float outside i64's range is a runtime Overflow" {
    // Butter float literals have no exponent syntax (GRAMMAR.bnf section 1),
    // so this spells the out-of-range magnitude out in plain decimal.
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.Overflow, run(allocator, "print int(99999999999999999999999999999999.0)\n"));
}

// ---- Compile errors: reported line number ------------------------------
//
// The compiler stamps every diagnostic with the source line of the
// statement it failed on (compiler.zig's `current_line`/`fail`). These
// drive that line-tracking through the same loader -> compiler pipeline
// `run` uses, but stop short of the VM, and check *which* line lands in
// the diagnostic — not just that compilation failed — since a wrong-line
// diagnostic is a distinct, less obvious bug from a wrong-error diagnostic.

/// Compiles `source` expecting it to fail with `expected`, then asserts
/// the diagnostic's line number is `expected_line`.
fn expectCompileErrorAtLine(
    allocator: std.mem.Allocator,
    source: []const u8,
    expected: butter.compiler.SemanticError,
    expected_line: usize,
) !void {
    var loader = butter.module.Loader.init(allocator, std.testing.io, std.Io.Dir.cwd());
    defer loader.deinit();

    const entry = try loader.loadEntry(source, "<test>", ".");
    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry);

    var compiler = butter.compiler.Compiler.init(allocator);
    defer compiler.deinit();

    try std.testing.expectError(expected, compiler.compileModules(modules.entry_index, modules.units));

    const diag = compiler.diagnostic orelse return error.TestExpectedDiagnostic;
    try std.testing.expectEqual(expected_line, diag.line);
}

test "compile error line: undefined variable reports the line it's used on, not line 1" {
    const allocator = std.testing.allocator;
    try expectCompileErrorAtLine(
        allocator,
        "int a := 1\nint b := 2\nprint a + nope\n",
        error.UndefinedVariable,
        3,
    );
}

test "compile error line: error nested inside an if/while/for reports the inner statement's own line, not the block's" {
    const allocator = std.testing.allocator;
    try expectCompileErrorAtLine(
        allocator,
        "int i\n" ++
            "while true {\n" ++
            "    print 1\n" ++
            "    print nope\n" ++
            "}\n",
        error.UndefinedVariable,
        4,
    );
}

test "compile error line: error in a function body reports the line within that function, not the call site" {
    const allocator = std.testing.allocator;
    try expectCompileErrorAtLine(
        allocator,
        "func greet() -> int {\n" ++
            "    print \"hi\"\n" ++
            "    print missing\n" ++
            "}\n" ++
            "greet()\n",
        error.UndefinedVariable,
        3,
    );
}

test "compile error line: error in the second of two functions doesn't inherit the line from the first" {
    const allocator = std.testing.allocator;
    try expectCompileErrorAtLine(
        allocator,
        "func first() -> int {\n" ++
            "    print 1\n" ++
            "    print 2\n" ++
            "    return 3\n" ++
            "}\n" ++
            "func second() -> int {\n" ++
            "    print oops\n" ++
            "    return 0\n" ++
            "}\n" ++
            "first()\n",
        error.UndefinedVariable,
        7,
    );
}

test "compile error line: array length mismatch reports the declaration's own line" {
    const allocator = std.testing.allocator;
    try expectCompileErrorAtLine(
        allocator,
        "int x := 1\nint y := 2\nint[3] a := [1, 2]\n",
        error.ArrayLengthMismatch,
        3,
    );
}

test "compile error line: duplicate function declaration reports the second declaration's line, not line 0" {
    const allocator = std.testing.allocator;
    try expectCompileErrorAtLine(
        allocator,
        "func f() -> int {\n" ++
            "    print 1\n" ++
            "    return 1\n" ++
            "}\n" ++
            "func f() -> int {\n" ++
            "    print 2\n" ++
            "    return 2\n" ++
            "}\n",
        error.DuplicateFunction,
        5,
    );
}

/// Whether a `\b(a|b)\b` or `\ba\b` pattern in the grammar lists `word`.
fn grammarListsWord(value: std.json.Value, word: []const u8) bool {
    switch (value) {
        .array => |items| for (items.items) |item| {
            if (grammarListsWord(item, word)) return true;
        },
        .object => |fields| {
            if (fields.get("match")) |match| {
                const pattern = match.string;
                if (std.mem.startsWith(u8, pattern, "\\b") and std.mem.endsWith(u8, pattern, "\\b") and pattern.len > 4) {
                    var words = std.mem.tokenizeAny(u8, pattern[2 .. pattern.len - 2], "(|)");
                    while (words.next()) |listed| {
                        if (std.mem.eql(u8, listed, word)) return true;
                    }
                }
            }
            for (fields.values()) |field| {
                if (grammarListsWord(field, word)) return true;
            }
        },
        else => {},
    }
    return false;
}

test "the editor grammar highlights every lexer keyword" {
    const grammar = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("butter_grammar"), .{});
    defer grammar.deinit();

    var missing: usize = 0;
    for (butter.lexer.keywords.keys()) |keyword| {
        if (grammarListsWord(grammar.value, keyword)) continue;
        std.debug.print("grammar has no pattern for keyword '{s}'\n", .{keyword});
        missing += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}
