//! Port of upstream `tests/editor_modified_state.rs`: save points, modified
//! state, and line-ending fidelity across undo/redo.
//!
//! Upstream drives these through `ViEditor` (its suite is gated on the `vi`
//! feature). Here undo and save points belong to `edit.History`, so the suite
//! runs in every build. Upstream's commented-out `undo_all_changes` stub has
//! no body to port.

const std = @import("std");
const c = @import("cozmic");
const a = std.testing.allocator;
const expect = std.testing.expect;

/// `Editor` + `History` with the method names the upstream tests use.
const Harness = struct {
    editor: c.Editor,
    history: c.History,

    fn init() !Harness {
        return .{ .editor = try c.Editor.init(a), .history = c.History.init(a) };
    }

    fn deinit(self: *Harness) void {
        self.history.deinit();
        self.editor.deinit();
    }

    fn finishChange(self: *Harness) !void {
        if (self.editor.finishChange()) |change| try self.history.push(change);
    }

    fn insertAt(self: *Harness, at: c.Cursor, text: []const u8) !c.Cursor {
        self.editor.startChange();
        const end = try self.editor.insertAt(at, text, null);
        try self.finishChange();
        return end;
    }

    fn insertString(self: *Harness, text: []const u8) !void {
        self.editor.startChange();
        try self.editor.insertString(text, null);
        try self.finishChange();
    }

    fn undo(self: *Harness) !void {
        try expect(try self.history.undo(&self.editor));
    }

    fn redo(self: *Harness) !void {
        try expect(try self.history.redo(&self.editor));
    }

    fn changed(self: *const Harness) bool {
        return self.history.isModified();
    }

    fn expectText(self: *const Harness, want: []const u8) !void {
        var text = try self.editor.fullText();
        defer text.deinit(a);
        try std.testing.expectEqualStrings(want, text.items);
    }
};

test "editor_modified_state: line endings preserved" {
    var ed = try Harness.init();
    defer ed.deinit();
    try ed.expectText("");

    const start = c.Cursor.new(0, 0);
    for ([_][]const u8{
        "No newlines",
        "One Newline\n",
        "Two\nNewlines\n",
        "LF\nCRLF\r\nCR\rLFCR\n\rNONE",
    }) |text| {
        const end = try ed.insertAt(start, text);
        try ed.expectText(text);

        ed.editor.startChange();
        try ed.editor.deleteRange(start, end);
        try ed.finishChange();
        try ed.expectText("");

        // Undo/redo inside an open, still-empty change, as upstream does.
        ed.editor.startChange();
        try ed.undo();
        try ed.finishChange();
        try ed.expectText(text);

        ed.editor.startChange();
        try ed.redo();
        try ed.finishChange();
        try ed.expectText("");
    }
}

test "editor_modified_state: insert in empty editor sets changed" {
    var ed = try Harness.init();
    defer ed.deinit();
    try expect(!ed.changed());
    _ = try ed.insertAt(c.Cursor.new(0, 0), "Robert'); DROP TABLE Students;--");
    try expect(ed.changed());
}

test "editor_modified_state: insert and undo in unsaved editor is unchanged" {
    var ed = try Harness.init();
    defer ed.deinit();
    try expect(!ed.changed());
    _ = try ed.insertAt(c.Cursor.new(0, 0), "loop {}");
    try expect(ed.changed());

    ed.editor.startChange();
    try ed.undo();
    try ed.finishChange();
    try expect(!ed.changed());
}

test "editor_modified_state: undo to save point sets editor to unchanged" {
    var ed = try Harness.init();
    defer ed.deinit();
    const cursor = try ed.insertAt(c.Cursor.new(0, 0), "Ferris is Rust's ");
    try expect(ed.changed());
    ed.history.markSaved();
    try expect(!ed.changed());

    _ = try ed.insertAt(cursor, "mascot");
    try expect(ed.changed());

    ed.editor.startChange();
    try ed.undo();
    try ed.finishChange();
    try expect(!ed.changed());
}

test "editor_modified_state: redoing to save point sets editor as unchanged" {
    var ed = try Harness.init();
    defer ed.deinit();
    try expect(!ed.changed());
    _ = try ed.insertAt(c.Cursor.new(0, 0), "editor.start_change();");
    try expect(ed.changed());
    ed.history.markSaved();
    try expect(!ed.changed());

    // Line 1 does not exist yet, exactly as in the upstream test.
    _ = try ed.insertAt(c.Cursor.new(1, 0), "editor.finish_change()");
    try expect(ed.changed());
    ed.history.markSaved();
    try expect(!ed.changed());

    try ed.undo();
    try expect(ed.changed());
    try ed.redo();
    try expect(!ed.changed());
}

test "editor_modified_state: redoing past save point sets editor to changed" {
    var ed = try Harness.init();
    defer ed.deinit();
    try ed.insertString("Walt Whitman ");
    try expect(ed.changed());
    ed.history.markSaved();
    try expect(!ed.changed());

    try ed.insertString("Allen Ginsberg ");
    try ed.insertString("Jack Kerouac ");
    try expect(ed.changed());

    try ed.undo();
    try ed.undo();
    try expect(!ed.changed());

    try ed.redo();
    try ed.redo();
    try expect(ed.changed());
}

test "editor_modified_state: undoing past save point sets editor to changed" {
    var ed = try Harness.init();
    defer ed.deinit();
    try ed.insertString("Robert Fripp ");
    try ed.insertString("Thurston Moore ");
    try expect(ed.changed());
    ed.history.markSaved();
    try expect(!ed.changed());

    try ed.insertString("Kim Deal ");
    try ed.undo();
    try ed.undo();
    try expect(ed.changed());
}
