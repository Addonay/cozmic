//! Features upstream has no counterpart for, or only ships behind `vi`:
//! COLRv1 color glyphs, `edit.History` undo/redo, `Buffer.measure`, and the
//! byte-capped glyph image cache. Prints a median per row, plus the cache
//! footprint after filling it past its cap.
const std = @import("std");
const c = @import("cozmic");
const gpa = std.heap.c_allocator;

const warmups = 5;
const iterations = 100;
/// Not vendored (OFL, 5 MB); the COLRv1 row is skipped when it is missing.
const colr_font = "/usr/share/fonts/google-noto-color-emoji-fonts/Noto-COLRv1.ttf";

fn bench(io: std.Io, name: []const u8, context: anytype) !void {
    var times: [iterations]u64 = undefined;
    for (0..warmups + iterations) |i| {
        const start = std.Io.Clock.now(.awake, io);
        std.mem.doNotOptimizeAway(try context.step());
        const elapsed = start.durationTo(std.Io.Clock.now(.awake, io)).nanoseconds;
        if (i >= warmups) times[i - warmups] = @intCast(elapsed);
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("EXTRA {s} median_ns={d}\n", .{ name, times[iterations / 2] });
}

const Measure = struct {
    buffer: *const c.Buffer,

    fn step(self: Measure) !f32 {
        return self.buffer.measure().width;
    }
};

/// One undo followed by one redo of a 45-byte insert in a 100-line document.
const UndoRedo = struct {
    editor: *c.Editor,
    history: *c.History,

    fn step(self: UndoRedo) !usize {
        if (!try self.history.undo(self.editor)) return error.UndoFailed;
        if (!try self.history.redo(self.editor)) return error.RedoFailed;
        return self.editor.cursor.index;
    }
};

const Glyph = struct {
    cache: *c.SwashCache,
    key: c.CacheKey,

    fn step(self: Glyph) !usize {
        var image = (try self.cache.getImageUncached(self.key)) orelse return error.MissingGlyph;
        defer image.free(gpa);
        if (image.content != .color) return error.NotColor;
        return image.data.len;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var fs = try c.FontSystem.init(gpa);
    defer fs.deinit();
    const stats = fs.loadFontsDir(io, "tests/fonts");
    if (stats.file_errors != 0 or !fs.hasShaper()) return error.BadFixtures;
    var attrs = c.Attrs.init(gpa);
    defer attrs.deinit();
    attrs.family = .{ .name = "Inter" };

    var buffer = try c.Buffer.initWithAllocator(gpa, c.Metrics.new(10, 10));
    defer buffer.deinit();
    buffer.setSize(80, null);
    try buffer.setText(@embedFile("data/moby.txt"), &attrs, .advanced, null);
    try buffer.shapeUntilScroll(&fs, false);
    try bench(io, "measure_moby", Measure{ .buffer = &buffer });

    const line = "The quick brown fox jumps over the lazy dog.\n";
    var editor = try c.Editor.init(gpa);
    defer editor.deinit();
    for (0..100) |_| try editor.insertString(line, null);
    var history = c.History.init(gpa);
    defer history.deinit();
    editor.startChange();
    _ = try editor.insertAt(c.Cursor.new(50, 0), line, null);
    try history.push(editor.finishChange().?);
    try bench(io, "undo_redo", UndoRedo{ .editor = &editor, .history = &history });

    var raster = try c.Raster.init(gpa);
    defer raster.deinit();
    try raster.addFromFontSystem(&fs, fs.fontIds());
    var cache = c.SwashCache.init(gpa, null);
    defer cache.deinit();
    cache.setRaster(&raster);

    // 40,000 distinct images: A-Z at ever-growing sizes, like a zoom gesture.
    const face = (try raster.ensureFace(0)) orelse return error.MissingFace;
    var produced: usize = 0;
    for (0..40_000) |i| {
        const size: f32 = 12 + @as(f32, @floatFromInt(i / 26)) / 16;
        const image = (try cache.getImage(key(0, face.charIndex('A' + @as(u32, @intCast(i % 26))), size))) orelse continue;
        produced += image.data.len;
    }
    std.debug.print("EXTRA image_cache produced_kib={d} retained_kib={d} cap_kib={d}\n", .{
        produced / 1024, cache.image_bytes / 1024, cache.max_image_bytes / 1024,
    });

    const colr_id = 1000;
    try raster.addFontSource(colr_id, colr_font, 0);
    const emoji = (try raster.ensureFace(colr_id)) orelse {
        std.debug.print("EXTRA colr_v1 skipped (no {s})\n", .{colr_font});
        return;
    };
    try bench(io, "colr_v1_64px", Glyph{ .cache = &cache, .key = key(colr_id, emoji.charIndex(0x1F600), 64) });
}

fn key(font_id: u32, glyph_id: u32, size: f32) c.CacheKey {
    return .{
        .font_id = font_id,
        .glyph_id = @intCast(glyph_id),
        .font_size_bits = @bitCast(size),
        .x_bin = .zero,
        .y_bin = .zero,
        .font_weight = 400,
        .flags = .{},
    };
}
