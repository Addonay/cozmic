//! Contract of upstream #544: `Renderer.glyph` receives the font system that
//! drives the render, so a renderer needs no stored `FontSystem` pointer.
//! Upstream ships no tests for it.

const std = @import("std");
const c = @import("cozmic");
const fonts = @import("common/fonts.zig");
const a = std.testing.allocator;

/// Uses the font system from inside `glyph`, including to shape other text,
/// which is what the parameter exists to allow.
const Probe = struct {
    expected: *c.FontSystem,
    label: *c.Buffer,
    label_attrs: *const c.Attrs,
    glyphs: usize = 0,
    wrong_font_system: usize = 0,
    unresolved: usize = 0,
    err: ?anyerror = null,

    fn renderer(self: *Probe) c.Renderer {
        return .{ .ctx = self, .vtable = &.{ .rectangle = rectangle, .glyph = glyph } };
    }

    fn rectangle(_: *anyopaque, _: i32, _: i32, _: u32, _: u32, _: c.Color) void {}

    fn glyph(ctx: *anyopaque, fs: *c.FontSystem, physical: c.layout.PhysicalGlyph, _: c.Color) void {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        if (fs != self.expected) self.wrong_font_system += 1;
        if (fs.dbMut().face(physical.cache_key.font_id) == null) self.unresolved += 1;
        self.shapeLabel(fs) catch |err| {
            self.err = err;
        };
        self.glyphs += 1;
    }

    fn shapeLabel(self: *Probe, fs: *c.FontSystem) !void {
        try self.label.setText("nested مرحبا", self.label_attrs, .advanced, null);
        try self.label.shapeUntilScroll(fs, false);
    }

    fn expectClean(self: *const Probe, glyphs: usize) !void {
        if (self.err) |err| return err;
        try std.testing.expectEqual(glyphs, self.glyphs);
        try std.testing.expectEqual(@as(usize, 0), self.wrong_font_system);
        try std.testing.expectEqual(@as(usize, 0), self.unresolved);
    }
};

fn countGlyphs(buffer: *const c.Buffer) usize {
    var n: usize = 0;
    var it = buffer.layoutRuns();
    while (it.next()) |run| n += run.glyphs.len;
    return n;
}

test "renderer: glyph receives a usable font system from Buffer and Editor" {
    var fs = try fonts.fontSystem(a);
    defer fs.deinit();
    var attrs = fonts.attrsWithFamily(a, "Inter");
    defer attrs.deinit();
    var label = try c.Buffer.initWithAllocator(a, c.Metrics.new(10, 12));
    defer label.deinit();

    var buffer = try c.Buffer.initWithAllocator(a, c.Metrics.new(16, 20));
    defer buffer.deinit();
    buffer.setSize(60, null);
    try buffer.setText("outer text that wraps", &attrs, .advanced, null);

    var probe: Probe = .{ .expected = &fs, .label = &label, .label_attrs = &attrs };
    try buffer.render(&fs, probe.renderer(), c.Color.rgb(0, 0, 0));
    try std.testing.expect(probe.glyphs > 0);
    try probe.expectClean(countGlyphs(&buffer));

    var editor = try c.Editor.init(a);
    defer editor.deinit();
    try editor.insertString("editor text", null);
    try editor.bufferMut().shapeUntilScroll(&fs, false);
    const black = c.Color.rgb(0, 0, 0);
    probe.glyphs = 0;
    try editor.render(&fs, probe.renderer(), black, black, black, black);
    try std.testing.expect(probe.glyphs > 0);
    try probe.expectClean(countGlyphs(editor.buffer()));
}
