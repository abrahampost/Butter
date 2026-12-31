//! Turns every open document's latest analysis (documents.zig) into LSP
//! `Diagnostic`s ready for `textDocument/publishDiagnostics`, one entry
//! per distinct FILE (not per open document — see `collect`'s doc
//! comment), each carrying every diagnostic recovered for that file (not
//! just one — see `documents.Document.diagnosticInfos`). A syntax (lex/
//! parse) diagnostic already carries a real column (`workspace.Diag`'s doc
//! comment) — used directly, 1-wide (a caret, not a full-token squiggle;
//! the offending token's own length isn't captured today). A semantic
//! (`compiler.Diagnostic`) one has no column of its own, so it's recovered
//! here instead, by searching that file's own token cache (already built
//! by workspace.zig) for a token matching the diagnostic's `name` on that
//! line. A load failure (module-resolution problem) has no token cache to
//! search at all (loading itself is what failed) and no real column
//! either, so it falls back to column 1 — a full-line squiggle rather than
//! a precise one, an accepted simplification for this rarer case.

const std = @import("std");
const documents = @import("documents.zig");
const protocol = @import("protocol.zig");
const tk = @import("tokens.zig");

pub const FileDiagnostics = struct {
    /// A plain filesystem path (see uri.zig for the `file://` URI it
    /// becomes when published).
    path: []const u8,
    diagnostics: []const protocol.Diagnostic,
};

/// The full set of diagnostics every currently-open document's latest
/// analysis produced, one entry per distinct file path that has a
/// problem right now — deliberately not one entry per open document: two
/// open files importing the same broken dependency both re-derive the
/// SAME diagnostics for THAT shared file, so whichever document is
/// processed last simply replaces (not appends to) that path's entry here,
/// rather than duplicating them.
///
/// Caller-owned: free the returned slice and each entry's `diagnostics`
/// slice with `allocator`. Every string inside (`path`, `message`, ...)
/// is borrowed from the `DocumentStore`'s own documents, not copied — do
/// not use the result past the next mutation of `store`.
pub fn collect(allocator: std.mem.Allocator, store: *const documents.DocumentStore) ![]const FileDiagnostics {
    var by_path: std.StringHashMap(std.ArrayList(protocol.Diagnostic)) = .init(allocator);
    defer {
        var vit = by_path.valueIterator();
        while (vit.next()) |list| list.deinit(allocator);
        by_path.deinit();
    }

    var it = store.iterator();
    while (it.next()) |doc_ptr| {
        const doc: *const documents.Document = doc_ptr.*;
        const infos = try doc.diagnosticInfos(allocator);
        defer allocator.free(infos);

        // `infos` is grouped by path already (a module's own diagnostics
        // are always contiguous within it — `module.Loader` lexes/parses
        // each module exactly once) — walk it in same-path runs so each
        // run can replace `by_path`'s entry for that path in one shot.
        var i: usize = 0;
        while (i < infos.len) {
            const path = infos[i].path;
            var group: std.ArrayList(protocol.Diagnostic) = .empty;
            while (i < infos.len and std.mem.eql(u8, infos[i].path, path)) : (i += 1) {
                try group.append(allocator, .{
                    .range = rangeFor(doc, infos[i]),
                    .severity = protocol.DiagnosticSeverity.err,
                    .message = infos[i].message,
                });
            }
            if (by_path.fetchRemove(path)) |old| {
                var old_list = old.value;
                old_list.deinit(allocator);
            }
            try by_path.put(path, group);
        }
    }

    var out: std.ArrayList(FileDiagnostics) = .empty;
    var vit = by_path.iterator();
    while (vit.next()) |entry| {
        try out.append(allocator, .{ .path = entry.key_ptr.*, .diagnostics = try entry.value_ptr.toOwnedSlice(allocator) });
    }
    return out.toOwnedSlice(allocator);
}

fn rangeFor(doc: *const documents.Document, info: documents.Document.DiagnosticInfo) protocol.Range {
    const line = info.line orelse 1;
    const zero_line: u32 = @intCast(line -| 1);
    var column: usize = info.column orelse 1;
    var width: usize = 1;
    // The problem may be in an IMPORTED file, not `doc` itself (see this
    // file's own doc comment) — default to `doc.text` (right whenever
    // `info.path == doc.path`, the common case) and swap in the actual
    // target module's own text below once/if we find it, syntax or
    // semantic diagnostic alike.
    var text: []const u8 = doc.text;

    if (doc.good) |good| {
        if (good.findModule(info.path)) |mod_analysis| {
            text = mod_analysis.text;
            // Only a semantic diagnostic needs the rescan — a syntax one
            // already has `info.column` (see this file's own doc comment).
            if (info.column == null and info.name.len > 0) {
                if (findColumnByName(mod_analysis.tokens, line, info.name)) |found| {
                    column = found.column;
                    width = found.lexeme.len;
                }
            }
        }
    }

    const byte_start = protocol.Position{ .line = zero_line, .character = @intCast(column -| 1) };
    const byte_end = protocol.Position{ .line = zero_line, .character = @intCast(column -| 1 + width) };
    return .{ .start = tk.Position.toUtf16(text, byte_start), .end = tk.Position.toUtf16(text, byte_end) };
}

fn findColumnByName(tokens: []const tk.Token, line: usize, name: []const u8) ?tk.Token {
    for (tokens) |t| {
        if (t.line == line and std.mem.eql(u8, t.lexeme, name)) return t;
        if (t.line > line) break;
    }
    return null;
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

test "collect surfaces a syntax error at its own precise column" {
    var store = documents.DocumentStore.init(testing.allocator, testing.io);
    defer store.deinit();
    try store.open("file:///main.butter", "int x @ 1\n", 1);

    const result = try collect(testing.allocator, &store);
    defer {
        for (result) |fd| testing.allocator.free(fd.diagnostics);
        testing.allocator.free(result);
    }

    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqual(@as(usize, 1), result[0].diagnostics.len);
    try testing.expectEqual(@as(u32, 0), result[0].diagnostics[0].range.start.line);
    // '@' is the 7th byte on the line (1-based column 7) — the lexer
    // recovers from it and reports its own real column now, rather than
    // falling back to a whole-line squiggle.
    try testing.expectEqual(@as(u32, 6), result[0].diagnostics[0].range.start.character);
}

test "collect surfaces several independent syntax errors in one document at once" {
    var store = documents.DocumentStore.init(testing.allocator, testing.io);
    defer store.deinit();
    try store.open("file:///main.butter", "print 1\nint := 5\nprint 2\nexport int x\nprint 3\n", 1);

    const result = try collect(testing.allocator, &store);
    defer {
        for (result) |fd| testing.allocator.free(fd.diagnostics);
        testing.allocator.free(result);
    }

    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqual(@as(usize, 2), result[0].diagnostics.len);
    try testing.expectEqual(@as(u32, 1), result[0].diagnostics[0].range.start.line);
    try testing.expectEqual(@as(u32, 3), result[0].diagnostics[1].range.start.line);
}

test "collect recovers a semantic error's exact column from the token cache" {
    var store = documents.DocumentStore.init(testing.allocator, testing.io);
    defer store.deinit();
    try store.open("file:///main.butter", "print undefinedThing\n", 1);

    const result = try collect(testing.allocator, &store);
    defer {
        for (result) |fd| testing.allocator.free(fd.diagnostics);
        testing.allocator.free(result);
    }

    try testing.expectEqual(@as(usize, 1), result.len);
    const range = result[0].diagnostics[0].range;
    // "undefinedThing" starts at 0-based column 6 on line 0.
    try testing.expectEqual(@as(u32, 6), range.start.character);
    try testing.expectEqual(@as(u32, 6 + "undefinedThing".len), range.end.character);
}

test "collect clears once the document is fixed" {
    var store = documents.DocumentStore.init(testing.allocator, testing.io);
    defer store.deinit();
    try store.open("file:///main.butter", "print undefinedThing\n", 1);

    {
        const result = try collect(testing.allocator, &store);
        defer {
            for (result) |fd| testing.allocator.free(fd.diagnostics);
            testing.allocator.free(result);
        }
        try testing.expectEqual(@as(usize, 1), result.len);
    }

    try store.change("file:///main.butter", "print 1\n", 2);
    const result = try collect(testing.allocator, &store);
    defer {
        for (result) |fd| testing.allocator.free(fd.diagnostics);
        testing.allocator.free(result);
    }
    try testing.expectEqual(@as(usize, 0), result.len);
}
