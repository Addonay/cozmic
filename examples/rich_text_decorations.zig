//! Rich text styling, OpenType features, and decoupled text decorations.
//!
//! Run with: `zig build run-rich-text`

const std = @import("std");
const cozmic = @import("cozmic");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var out_file: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    var fs = try cozmic.FontSystem.init(allocator);
    defer fs.deinit();
    _ = fs.loadSystemFonts(io);
    if (!fs.hasShaper()) {
        try out.print("no fonts/shaper available\n", .{});
        try out.flush();
        return;
    }

    var default_attrs = cozmic.Attrs.init(allocator);
    defer default_attrs.deinit();
    default_attrs.family = .sans_serif;

    var bold_underlined = cozmic.Attrs.init(allocator);
    defer bold_underlined.deinit();
    bold_underlined.family = .sans_serif;
    bold_underlined.weight = cozmic.Weight.bold;
    bold_underlined.color_opt = cozmic.Color.rgb(0x25, 0x63, 0xEB);
    bold_underlined.text_decoration.underline = .single;

    var struck_mono = cozmic.Attrs.init(allocator);
    defer struck_mono.deinit();
    struck_mono.family = .monospace;
    struck_mono.color_opt = cozmic.Color.rgb(0xDC, 0x26, 0x26);
    struck_mono.text_decoration.strikethrough = true;
    _ = try struck_mono.font_features.enable(cozmic.FeatureTag.standard_ligatures);

    const spans = [_]cozmic.RichSpan{
        .{ .text = "Plain text, ", .attrs = default_attrs },
        .{ .text = "bold underlined link", .attrs = bold_underlined },
        .{ .text = ", and ", .attrs = default_attrs },
        .{ .text = "deprecated_fn()", .attrs = struck_mono },
        .{ .text = ".", .attrs = default_attrs },
    };

    var buffer = try cozmic.Buffer.initEmpty(allocator, cozmic.Metrics.new(16.0, 24.0));
    defer buffer.deinit();
    buffer.setSize(420.0, null);
    try buffer.setRichText(&spans, &default_attrs, .advanced, null);
    try buffer.shapeUntilScroll(&fs, false);

    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        try out.print("line {d} (width={d:.1}px, glyphs={d}, decorations={d}):\n", .{
            run.line_i,
            run.line_w,
            run.glyphs.len,
            run.decorations.len,
        });
        for (run.decorations) |deco| {
            const xr = deco.xRange(run.glyphs);
            const ul = deco.data.text_decoration.underline != .none;
            const st = deco.data.text_decoration.strikethrough;
            try out.print("  deco glyphs[{d}..{d}] x=[{d:.1}..{d:.1}] underline={} strike={}\n", .{
                deco.glyph_range.start,
                deco.glyph_range.end,
                xr.start,
                xr.end,
                ul,
                st,
            });
        }
    }
    try out.flush();
}
