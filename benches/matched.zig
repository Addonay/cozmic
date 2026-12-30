//! Zig half of the matched comparison; `benches/upstream/matched_probe.rs` is
//! the Rust half and must do identical work, row for row.
//! `tools/bench_matched.py` builds, runs, and joins both.
//!
//! Every row discards 5 warmups, times 100 iterations, and prints the median
//! with a glyph count and advance-width sum that must agree across engines.
//! `raster_*` rows compare glyph counts only: FreeType and swash produce
//! different pixels.
//!
//! `HELD` rows are heap bytes in use because one laid out buffer is alive, read
//! from glibc's own books, so they include allocator overhead and slack.
const std = @import("std");
const c = @import("cozmic");
const gpa = std.heap.c_allocator;

const warmups = 5;
const iterations = 100;

const Totals = struct { glyphs: usize = 0, width: f32 = 0 };

fn sum(buffer: *const c.Buffer) Totals {
    var out: Totals = .{};
    var it = buffer.layoutRuns();
    while (it.next()) |run| for (run.glyphs) |g| {
        out.glyphs += 1;
        out.width += g.w;
    };
    return out;
}

const Timer = struct {
    io: std.Io,
    times: [iterations]u64 = undefined,
    start: std.Io.Timestamp = undefined,

    fn begin(self: *Timer) void {
        self.start = std.Io.Clock.now(.awake, self.io);
    }

    fn end(self: *Timer, i: usize, totals: Totals) void {
        const elapsed = self.start.durationTo(std.Io.Clock.now(.awake, self.io)).nanoseconds;
        std.mem.doNotOptimizeAway(totals.glyphs);
        std.mem.doNotOptimizeAway(totals.width);
        if (i >= warmups) self.times[i - warmups] = @intCast(elapsed);
    }

    fn report(self: *Timer, name: []const u8, totals: Totals) void {
        std.mem.sort(u64, &self.times, {}, std.sort.asc(u64));
        std.debug.print("MATCHED {s} median_ns={d} glyphs={d} width_sum={d}\n", .{
            name, self.times[iterations / 2], totals.glyphs, totals.width,
        });
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var fs = try c.FontSystem.init(gpa);
    defer fs.deinit();
    const stats = fs.loadFontsDir(init.io, "tests/fonts");
    if (stats.file_errors != 0 or !fs.hasShaper()) return error.BadFixtures;
    fs.setRunCacheEnabled(false);
    var attrs = c.Attrs.init(a);
    defer attrs.deinit();
    attrs.family = .{ .name = "Inter" };

    const latin = try repeat(a, "The quick brown fox jumps over the lazy dog. ", 100);
    const cases = [_]struct { name: []const u8, text: []const u8 }{
        .{ .name = "small", .text = "Hello, world!" },
        .{ .name = "latin", .text = latin },
        .{ .name = "arabic", .text = try repeat(a, "مرحبا بالعالم ", 100) },
        .{ .name = "bidi", .text = try repeat(a, "Mixed English and العربية النص العربي text. ", 50) },
        .{ .name = "moby", .text = @embedFile("data/moby.txt") },
    };

    // Cold layout: fresh buffer, run cache off.
    for (cases) |case| try layout(init.io, &fs, case.name, case.text, &attrs);

    // The same with the run cache on and warmed.
    fs.setRunCacheEnabled(true);
    for (cases) |case| {
        try layout(init.io, &fs, try a.print("{s}_warm", .{case.name}), case.text, &attrs);
    }
    fs.setRunCacheEnabled(false);

    try held(&fs, "latin", latin, &attrs);
    try held(&fs, "moby", cases[4].text, &attrs);
    // Buffer plus run cache, which starts empty here.
    if (fs.shaper().?.runCache()) |_| return error.CacheStillOn;
    fs.setRunCacheEnabled(true);
    fs.shaper().?.runCache().?.clear();
    try held(&fs, "moby_and_cache", cases[4].text, &attrs);
    fs.setRunCacheEnabled(false);

    try resize(init.io, &fs, latin, &attrs);
    try decorationToggle(init.io, &fs, &attrs);
    try loadFonts(init.io);
    try raster(init.io, &fs, "raster", &attrs);
    // A font whose own hinting program runs for every glyph.
    attrs.family = .{ .name = "Fira Mono" };
    attrs.weight = c.attrs.Weight.medium;
    try raster(init.io, &fs, "raster_hinted", &attrs);
}

fn layout(io: std.Io, fs: *c.FontSystem, name: []const u8, text: []const u8, attrs: *const c.Attrs) !void {
    var timer: Timer = .{ .io = io };
    var totals: Totals = .{};
    for (0..warmups + iterations) |i| {
        var b = try c.Buffer.initWithAllocator(gpa, c.Metrics.new(10, 10));
        defer b.deinit();
        b.setWrap(.word);
        b.setSize(80, null);
        try b.setText(text, attrs, .advanced, null);
        timer.begin();
        try b.shapeUntilScroll(fs, false);
        totals = sum(&b);
        timer.end(i, totals);
    }
    timer.report(name, totals);
}

const MallInfo = extern struct { arena: usize, ordblks: usize, smblks: usize, hblks: usize, hblkhd: usize, usmblks: usize, fsmblks: usize, uordblks: usize, fordblks: usize, keepcost: usize };
extern "c" fn mallinfo2() MallInfo;

fn heapInUse() usize {
    const info = mallinfo2();
    return info.uordblks + info.hblkhd;
}

fn held(fs: *c.FontSystem, name: []const u8, text: []const u8, attrs: *const c.Attrs) !void {
    const before = heapInUse();
    var b = try c.Buffer.initWithAllocator(gpa, c.Metrics.new(10, 10));
    defer b.deinit();
    b.setWrap(.word);
    b.setSize(80, null);
    try b.setText(text, attrs, .advanced, null);
    try b.shapeUntilScroll(fs, false);
    std.debug.print("HELD {s} bytes={d} glyphs={d}\n", .{ name, heapInUse() - before, sum(&b).glyphs });
}

/// Re-wrap already shaped text, as a window resize does.
fn resize(io: std.Io, fs: *c.FontSystem, text: []const u8, attrs: *const c.Attrs) !void {
    var b = try c.Buffer.initWithAllocator(gpa, c.Metrics.new(10, 10));
    defer b.deinit();
    b.setWrap(.word);
    b.setSize(80, null);
    try b.setText(text, attrs, .advanced, null);
    try b.shapeUntilScroll(fs, false);
    var timer: Timer = .{ .io = io };
    var totals: Totals = .{};
    for (0..warmups + iterations) |i| {
        timer.begin();
        b.setSize(if (i % 2 == 0) 200 else 80, null);
        try b.shapeUntilScroll(fs, false);
        totals = sum(&b);
        timer.end(i, totals);
    }
    timer.report("resize", totals);
}

/// Toggle an underline on shaped text (upstream `benches/decoration_toggle.rs`).
fn decorationToggle(io: std.Io, fs: *c.FontSystem, attrs: *const c.Attrs) !void {
    var b = try c.Buffer.initWithAllocator(gpa, c.Metrics.new(14, 20));
    defer b.deinit();
    b.setSize(600, null);
    const text = try repeat(gpa, "The quick brown fox jumps over the lazy dog. ", 8);
    defer gpa.free(text);
    try b.setText(text, attrs, .advanced, null);
    try b.shapeUntilScroll(fs, false);
    var underline = c.Attrs.init(gpa);
    defer underline.deinit();
    underline.family = attrs.family;
    underline.text_decoration.underline = .single;
    var timer: Timer = .{ .io = io };
    var totals: Totals = .{};
    for (0..warmups + iterations) |i| {
        var list = try c.AttrsList.init(gpa, attrs);
        if (i % 2 == 0) try list.add_span(0, 20, &underline);
        timer.begin();
        _ = b.lines.items[0].setAttrsList(list);
        try b.shapeUntilScroll(fs, false);
        totals = sum(&b);
        timer.end(i, totals);
    }
    timer.report("decoration", totals);
}

/// Build a font system over the vendored directory. `glyphs` is a face count.
fn loadFonts(io: std.Io) !void {
    var timer: Timer = .{ .io = io };
    var totals: Totals = .{};
    for (0..warmups + iterations) |i| {
        timer.begin();
        var fs = try c.FontSystem.init(gpa);
        const stats = fs.loadFontsDir(io, "tests/fonts");
        totals = .{ .glyphs = stats.faces_added };
        timer.end(i, totals);
        fs.deinit();
    }
    timer.report("load_fonts", totals);
}

/// Rasterize printable ASCII at 16px uncached, then read it back cached.
fn raster(io: std.Io, fs: *c.FontSystem, comptime name: []const u8, attrs: *const c.Attrs) !void {
    var text: [94]u8 = undefined;
    for (&text, 0..) |*byte, i| byte.* = @intCast('!' + i);
    var b = try c.Buffer.initWithAllocator(gpa, c.Metrics.new(16, 20));
    defer b.deinit();
    try b.setText(&text, attrs, .advanced, null);
    try b.shapeUntilScroll(fs, false);
    var keys: std.ArrayList(c.CacheKey) = .empty;
    defer keys.deinit(gpa);
    var it = b.layoutRuns();
    while (it.next()) |run| for (run.glyphs) |g| {
        try keys.append(gpa, g.physical(0, 0, 1).cache_key);
    };

    var rasterizer = try c.Raster.init(gpa);
    defer rasterizer.deinit();
    try rasterizer.addFromFontSystem(fs, fs.fontIds());
    var cache = c.SwashCache.init(gpa, null);
    defer cache.deinit();
    cache.setRaster(&rasterizer);

    var timer: Timer = .{ .io = io };
    var totals: Totals = .{};
    for (0..warmups + iterations) |i| {
        totals = .{};
        timer.begin();
        for (keys.items) |key| {
            var image = (try cache.getImageUncached(key)) orelse continue;
            if (image.data.len > 0) totals.glyphs += 1;
            image.free(gpa);
        }
        timer.end(i, totals);
    }
    timer.report(name ++ "_cold", totals);

    for (0..warmups + iterations) |i| {
        totals = .{};
        timer.begin();
        for (keys.items) |key| {
            const image = (try cache.getImage(key)) orelse continue;
            if (image.data.len > 0) totals.glyphs += 1;
        }
        timer.end(i, totals);
    }
    timer.report(name ++ "_cached", totals);
}

fn repeat(a: std.mem.Allocator, text: []const u8, count: usize) ![]u8 {
    const out = try a.alloc(u8, text.len * count);
    for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}
