const std = @import("std");
const cozmic = @import("cozmic");

fn repeat(arena: std.mem.Allocator, text: []const u8, n: usize) ![]u8 {
    var out = try arena.alloc(u8, text.len * n);
    var i: usize = 0;
    while (i < n) : (i += 1) @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

fn initFontSystem(arena: std.mem.Allocator, io: std.Io) !cozmic.FontSystem {
    var fsys = try cozmic.FontSystem.init(arena);
    errdefer fsys.deinit();
    const fonts = [_]struct { file: []const u8, family: []const u8, mono: bool }{
        .{ .file = "tests/fonts/Inter-Regular.ttf", .family = "Inter", .mono = false },
        .{ .file = "tests/fonts/FiraMono-Medium.ttf", .family = "FiraMono", .mono = true },
    };
    for (fonts) |f| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, f.file, arena, .limited(1 << 24)) catch continue;
        const id = fsys.dbMut().addFace(f.file, 0, &.{f.family}, f.family, cozmic.font_system.WEIGHT_NORMAL, .normal, .normal, f.mono) catch {
            arena.free(bytes);
            continue;
        };
        fsys.addFontData(id, bytes, 0, false, null) catch {};
        arena.free(bytes);
    }
    try fsys.dbMut().setSansFamily("Inter");
    try fsys.dbMut().setMonoFamily("FiraMono");
    return fsys;
}

const default_iters: usize = 200;
const default_warmup: usize = 20;
const quick_iters: usize = 10;
const quick_warmup: usize = 2;

fn truthy(value: []const u8) bool {
    return value.len != 0 and
        !std.mem.eql(u8, value, "0") and
        !std.ascii.eqlIgnoreCase(value, "false") and
        !std.ascii.eqlIgnoreCase(value, "no");
}

fn parseArgs(
    args: []const []const u8,
    environ: *const std.process.Environ.Map,
) struct { iters: usize, warmup: usize, json: bool, quick: bool } {
    var iters: ?usize = null;
    var warmup: ?usize = null;
    var json = false;
    var quick = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--iter") and i + 1 < args.len) {
            iters = std.fmt.parseInt(usize, args[i + 1], 10) catch iters;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--warmup") and i + 1 < args.len) {
            warmup = std.fmt.parseInt(usize, args[i + 1], 10) catch warmup;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--format") and i + 1 < args.len) {
            json = std.mem.eql(u8, args[i + 1], "json");
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--quick")) {
            quick = true;
        }
    }
    const env_quick = if (environ.get("COZMIC_BENCH_QUICK")) |v| truthy(v) else false;
    const use_quick = quick or env_quick;
    return .{
        .iters = @max(iters orelse if (use_quick) quick_iters else default_iters, 1),
        .warmup = warmup orelse if (use_quick) quick_warmup else default_warmup,
        .json = json,
        .quick = use_quick,
    };
}

/// Port of cosmic-text `benches/decoration_toggle.rs`: toggles an underline
/// decoration span on a laid-out paragraph without changing shaping attrs,
/// measuring layout-only refresh speed (decoupled decorations, upstream `#511`).
pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const opts = parseArgs(args[1..], init.environ_map);

    var out_buf: [4096]u8 = undefined;
    var out: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const w = &out.interface;

    var fsys = try initFontSystem(arena, io);
    defer fsys.deinit();

    var gpa_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer gpa_state.deinit();
    const alloc = gpa_state.allocator();

    var default_attrs = cozmic.attrs.Attrs.init(alloc);
    defer default_attrs.deinit();

    var underline_attrs = cozmic.attrs.Attrs.init(alloc);
    defer underline_attrs.deinit();
    underline_attrs.text_decoration.underline = .single;

    var buf = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(14, 20));
    defer buf.deinit();
    buf.setSize(600.0, null);

    const text = try repeat(arena, "The quick brown fox jumps over the lazy dog. ", 8);
    try buf.setText(text, &default_attrs, .advanced, null);
    try buf.shapeUntilScroll(&fsys, false);

    var on = false;
    var k: usize = 0;
    while (k < opts.warmup) : (k += 1) {
        on = !on;
        var list = try cozmic.attrs.AttrsList.init(alloc, &default_attrs);
        errdefer list.deinit();
        if (on) try list.add_span(0, 20, &underline_attrs);
        _ = buf.lines.items[0].setAttrsList(list);
        try buf.shapeUntilScroll(&fsys, false);
        var it = buf.layoutRuns();
        while (it.next()) |_| {}
    }

    var times = try arena.alloc(u64, opts.iters);
    defer arena.free(times);
    var runs: usize = 0;
    k = 0;
    while (k < opts.iters) : (k += 1) {
        on = !on;
        var list = try cozmic.attrs.AttrsList.init(alloc, &default_attrs);
        errdefer list.deinit();
        if (on) try list.add_span(0, 20, &underline_attrs);
        const t0 = std.Io.Clock.now(.awake, io);
        _ = buf.lines.items[0].setAttrsList(list);
        try buf.shapeUntilScroll(&fsys, false);
        var it = buf.layoutRuns();
        var count: usize = 0;
        while (it.next()) |_| count += 1;
        const t1 = std.Io.Clock.now(.awake, io);
        times[k] = @intCast(t0.durationTo(t1).nanoseconds);
        runs = count;
    }

    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    var sum: f64 = 0;
    for (times) |t| sum += @floatFromInt(t);
    const mean_ns = sum / @as(f64, @floatFromInt(times.len));
    const median_ns: f64 = @floatFromInt(times[times.len / 2]);

    if (opts.json) {
        try w.print("{{\"bench\":\"shaping/decoration-toggle\",\"iters\":{d},\"mean_ns\":{d:.1},\"median_ns\":{d:.1},\"runs\":{d}}}\n", .{ opts.iters, mean_ns, median_ns, runs });
    } else {
        try w.print("cozmic bench-decoration-toggle: iters={d} warmup={d} runs={d} mean={d:.0}ns median={d:.0}ns\n", .{ opts.iters, opts.warmup, runs, mean_ns, median_ns });
    }
    try w.flush();
}
