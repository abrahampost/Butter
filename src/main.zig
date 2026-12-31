//! CLI front-end for the `butter` lexer/parser/compiler/VM: lexes,
//! parses, compiles to bytecode, and runs a Butter program — or prints a
//! diagnostic if any stage fails.
//!
//!     butter path/to/program.butter
//!     butter --stdin < path/to/program.butter
//!     butter --disassemble path/to/program.butter
//!     butter --disassemble --stdin < path/to/program.butter
//!     butter path/to/program.butter -- foo bar   (program sees `args` == ["foo", "bar"])
//!     butter --version

const std = @import("std");
const butter = @import("butter");
const build_options = @import("build_options");

const usage =
    \\usage: butter [--disassemble] (<file> | --stdin) [-- <program-args>...]
    \\       butter --version
    \\
    \\  <file>            run the Butter source file at this path
    \\  --stdin           read the Butter source program from standard input
    \\  --disassemble     print compiled bytecode instead of running it
    \\  --version         print the butter version and exit
    \\  -- <program-args> everything after '--' is passed to the running
    \\                    program as its own `args`, not parsed as CLI flags
    \\
;

fn printUsageAndExit(comptime message: []const u8, args: anytype) noreturn {
    std.debug.print(message, args);
    std.debug.print("\n{s}", .{usage});
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);

    // The process's own environment, flattened into the plain slice
    // `Vm.Host` takes (see its `env` field). Snapshotted once here rather
    // than read per lookup, so a program's view of it can't shift mid-run.
    const env_vars = try gpa.alloc(butter.vm.Host.EnvVar, init.environ_map.count());
    for (init.environ_map.keys(), init.environ_map.values(), 0..) |name, value, i| {
        env_vars[i] = .{ .name = name, .value = value };
    }

    var disassemble = false;
    var use_stdin = false;
    var show_version = false;
    var file_path: ?[]const u8 = null;
    var program_args: []const []const u8 = &.{};

    // Everything from a bare '--' onward belongs to the running program
    // (its own `args`), not to this CLI — so it's never matched against
    // '--disassemble'/'--stdin' or treated as the source file/an extra
    // argument below.
    var cli_args = args[1..];
    for (cli_args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            program_args = cli_args[i + 1 ..];
            cli_args = cli_args[0..i];
            break;
        }
    }

    for (cli_args) |arg| {
        if (std.mem.eql(u8, arg, "--disassemble")) {
            disassemble = true;
        } else if (std.mem.eql(u8, arg, "--stdin")) {
            use_stdin = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            show_version = true;
        } else if (file_path != null) {
            printUsageAndExit("error: unexpected extra argument '{s}'", .{arg});
        } else {
            file_path = arg;
        }
    }

    // Short-circuits before the file/--stdin checks below: `--version`
    // is valid on its own, with no source to run.
    if (show_version) {
        std.debug.print("butter {s}\n", .{build_options.version});
        return;
    }

    if (use_stdin and file_path != null) {
        printUsageAndExit("error: pass either a file or --stdin, not both", .{});
    }
    if (!use_stdin and file_path == null) {
        printUsageAndExit("error: expected a source file or --stdin", .{});
    }

    // One stdin reader for the whole process, shared between reading the
    // source program (--stdin) and the running program's own `read(stdin,
    // ...)`. With --stdin the source read consumes all of it, so the
    // program then sees standard input already at its end — the two uses
    // can't both have it.
    var stdin_buffer: [4096]u8 = undefined;
    var stdin_reader: std.Io.File.Reader = .init(.stdin(), init.io, &stdin_buffer);

    const source = if (use_stdin)
        stdin_reader.interface.allocRemaining(gpa, .unlimited) catch |err| {
            printUsageAndExit("error: failed to read standard input: {s}", .{@errorName(err)});
        }
    else
        std.Io.Dir.cwd().readFileAlloc(init.io, file_path.?, gpa, .unlimited) catch |err| {
            printUsageAndExit("error: failed to read '{s}': {s}", .{ file_path.?, @errorName(err) });
        };

    // Relative `import`s resolve against the entry file's own directory
    // (or the current directory, for --stdin, which has no file of its
    // own to be relative to) — see GRAMMAR.bnf design note h.
    var entry_key: []const u8 = "<stdin>";
    var entry_dir: []const u8 = ".";
    if (!use_stdin) {
        entry_key = try std.fs.path.resolve(gpa, &.{file_path.?});
        entry_dir = std.fs.path.dirname(file_path.?) orelse ".";
    }

    var loader = butter.module.Loader.init(gpa, init.io, std.Io.Dir.cwd());
    defer loader.deinit();

    const entry_module = loader.loadEntry(source, entry_key, entry_dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            // Everything left in `LoadError` is a module-resolution
            // problem (file not found, circular import, disallowed
            // top-level code in an import) — never a syntax error; the
            // lexer/parser recover from those instead of aborting the load
            // (see `loader.diagnostics`, checked below). There's no one
            // line in `path` to blame for a resolution problem, hence the
            // "import error" wording rather than "compile error".
            const diag = loader.diagnostic.?;
            std.debug.print("import error in '{s}': {s}\n", .{ diag.path, diag.message });
            std.process.exit(1);
        },
    };

    // The load itself succeeded (every module structurally loaded), but
    // one or more of them may still have had lex/parse problems recovered
    // from along the way — report every one of those before ever attempting
    // to compile, same as an unrecovered failure: a program with a known
    // syntax error still doesn't run, it just doesn't stop at the first one.
    if (loader.diagnostics.items.len > 0) {
        for (loader.diagnostics.items) |diag| {
            std.debug.print("compile error in '{s}' at line {d}: {s}\n", .{ diag.path, diag.line.?, diag.message });
        }
        std.process.exit(1);
    }

    const modules = try butter.module.toCompilerUnits(loader.allocator(), loader.order.items, entry_module);

    // Constant-fold and dead-code-eliminate every module's AST in place
    // before compiling it — see optimizer.zig. Each unit's program is
    // reassigned since a module whose top-level code provably never falls
    // through past some point (e.g. an unconditional `exit`) can come back
    // shorter than it went in.
    for (modules.units) |*unit| {
        unit.program = try butter.optimizer.optimizeProgram(loader.allocator(), unit.program);
    }

    var compiler = butter.compiler.Compiler.init(gpa);
    var chunk = compiler.compileModules(modules.entry_index, modules.units) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            const diag = compiler.diagnostic.?;
            std.debug.print("compile error in '{s}' at line {d}: {s}: '{s}'\n", .{ diag.path, diag.line, diag.message, diag.name });
            std.process.exit(1);
        },
    };

    // Bytecode-level peephole cleanup (jump threading, unreachable-code
    // elimination) — see peephole.zig. Distinct from the AST pass above:
    // this cleans up jumps codegen itself introduces, which the AST pass
    // can't see since they have no source statement behind them.
    try butter.peephole.optimizeProgram(gpa, &chunk);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    if (disassemble) {
        try chunk.disassemble(stdout_writer);
        try stdout_writer.flush();
        return;
    }

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr_writer = &stderr_file_writer.interface;

    var vm = butter.vm.Vm.init(gpa);
    vm.run(&chunk, .{
        .out = stdout_writer,
        .err = stderr_writer,
        .in = &stdin_reader.interface,
        // A program run from the CLI gets filesystem access, with relative
        // paths in `open` resolved against the current directory — not the
        // source file's own directory, unlike `import` (which is resolved at
        // compile time, and whose base is the importing file). An embedder
        // that wants a sandboxed program simply passes no `fs` at all.
        .fs = .{ .io = init.io, .dir = std.Io.Dir.cwd() },
        .args = program_args,
        // A program run from the CLI inherits this process's environment
        // whole, the same way it inherits the current directory for `open`.
        .env = env_vars,
        // Likewise, a program run from the CLI gets permission to spawn
        // processes (`exec`) — the same capability-gate shape `fs` has,
        // granted here for the same reason. An embedder that wants a
        // sandboxed program simply passes no `process` at all.
        .process = .{ .io = init.io, .dir = std.Io.Dir.cwd() },
        // Network access for `listen`/`connect`, granted like `fs` above.
        .net = init.io,
        // Clock/entropy access for `now()`/`random()` — an unconditional
        // grant, the same as `fs`/`process` above and for the same reason:
        // an embedder that wants a sandboxed program simply passes no
        // `clock` at all. `rng_seed` is deliberately left unset, so a
        // program run from the CLI draws real entropy rather than a fixed
        // sequence.
        .clock = init.io,
    }) catch |err| {
        // Flush whatever the program managed to produce before the error,
        // so a partial run's output isn't swallowed by the diagnostic.
        stdout_writer.flush() catch {};
        stderr_writer.flush() catch {};
        if (vm.uncaught_throw) |thrown| {
            // A `throw <expr>` (GRAMMAR.bnf design note 3u) that reached the
            // top uncaught already carries a fully-formed `Error` struct —
            // no `diagnostic`/`@errorName` to derive a message from, the way
            // an internal error needs; its own `message` field IS the
            // message, formatted identically to how a caught one's would
            // read.
            const message = thrown.object.payload.record.fields[1].asStringBytes() orelse "uncaught error, whose message isn't a string";
            if (vm.line) |line| {
                std.debug.print("runtime error at line {d}: {s}\n", .{ line, message });
            } else {
                std.debug.print("runtime error: {s}\n", .{message});
            }
        } else if (vm.diagnostic) |diag| {
            if (diag.path.len > 0) {
                if (vm.line) |line| {
                    std.debug.print("runtime error at line {d}: {s} '{s}': {s}\n", .{ line, diag.operation, diag.path, diag.cause });
                } else {
                    std.debug.print("runtime error: {s} '{s}': {s}\n", .{ diag.operation, diag.path, diag.cause });
                }
            } else {
                if (vm.line) |line| {
                    std.debug.print("runtime error at line {d}: {s}: {s}\n", .{ line, diag.operation, diag.cause });
                } else {
                    std.debug.print("runtime error: {s}: {s}\n", .{ diag.operation, diag.cause });
                }
            }
        } else {
            if (vm.line) |line| {
                std.debug.print("runtime error at line {d}: {s}\n", .{ line, @errorName(err) });
            } else {
                std.debug.print("runtime error: {s}\n", .{@errorName(err)});
            }
        }
        std.process.exit(1);
    };
    try stdout_writer.flush();
    try stderr_writer.flush();

    // `exit(n)` (GRAMMAR.bnf design note 3q) sets this before `vm.run`
    // returns; a program that never calls it falls off the end via HALT,
    // leaving it null, which is exit code 0 — the same convention every
    // shell uses for "ran to completion without calling exit itself".
    if (vm.exit_code) |code| std.process.exit(code);
}
