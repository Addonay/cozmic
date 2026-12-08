//! Interactive editing workflow with `Editor`, `History` (undo/redo + save
//! points), selections, and `borrowWith`.
//!
//! Run with: `zig build run-editor`

const std = @import("std");
const cozmic = @import("cozmic");

fn printBuffer(out: *std.Io.Writer, label: []const u8, editor: *const cozmic.Editor) !void {
    try out.print("[{s}] cursor=({d},{d}):\n", .{
        label,
        editor.getCursor().line,
        editor.getCursor().index,
    });
    for (editor.buffer().linesSlice(), 0..) |*line, i| {
        try out.print("  {d}: \"{s}\"\n", .{ i, line.textSlice() });
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var out_file: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    var fs = try cozmic.FontSystem.init(allocator);
    defer fs.deinit();
    _ = fs.loadSystemFonts(io);

    var editor = try cozmic.Editor.init(allocator);
    defer editor.deinit();

    var history = cozmic.History.init(allocator);
    defer history.deinit();
    history.limit = 64;

    var ed = editor.borrowWith(&fs);

    // First recorded edit.
    editor.startChange();
    try ed.insertString("Hello, world!\nSecond line.", null);
    if (editor.finishChange()) |c| try history.push(c);
    history.markSaved();
    try ed.shapeAsNeeded(false);
    try printBuffer(out, "initial (saved)", &editor);
    try out.print("  modified={}\n", .{history.isModified()});

    // Move back, select a word via motion, and replace it.
    try ed.action(.{ .motion = .previous_word });
    editor.setSelection(.{ .normal = editor.getCursor() });
    try ed.action(.{ .motion = .next_word });

    if (try ed.copySelection()) |sel| {
        var sel_owned = sel;
        defer sel_owned.deinit(allocator);
        try out.print("selected: \"{s}\"\n", .{sel_owned.items});
    }

    editor.startChange();
    _ = try ed.deleteSelection();
    try ed.insertString("cozmic", null);
    if (editor.finishChange()) |c| try history.push(c);
    try ed.shapeAsNeeded(false);
    try printBuffer(out, "after edit", &editor);
    try out.print("  modified={}\n", .{history.isModified()});

    // Undo back to the saved state.
    _ = try history.undo(&editor);
    try ed.shapeAsNeeded(false);
    try printBuffer(out, "after undo", &editor);
    try out.print("  modified={}\n", .{history.isModified()});

    // Redo forward again.
    _ = try history.redo(&editor);
    try ed.shapeAsNeeded(false);
    try printBuffer(out, "after redo", &editor);
    try out.flush();
}
