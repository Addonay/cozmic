//! Port of cosmic-text `shape.rs` (3084 lines): shaping core types + layout engine.
//!
//! Type ownership follows `types.zig`; canonical owners are imported:
//! - `attrs.zig`: Metrics, Color, Weight, Style (`FontStyle`), Attrs,
//!   AttrsList, UnderlineStyle, TextDecoration, CacheKeyFlags,
//!   DecorationMetrics, GlyphDecorationData.
//! - `layout.zig`: LayoutGlyph, LayoutLine, DecorationSpan, Wrap, Align,
//!   Ellipsize, EllipsizeHeightLimit, Hinting.
//! - `unicode.zig`: Script/scriptOf/collectScripts, grapheme clusters,
//!   UAX#14 line breaks, UAX#9 paragraph levels.
//! `FontId` is a placeholder `u32` owned by `layout.zig` until `font.zig`
//! becomes the canonical owner.
//!
//! Section map to `shape.rs` (verbatim ports are marked with line refs):
//! - `Shaping`, `Direction` ........................... shape.rs:26-106
//! - `ShapeBuffer` (scratch sets) ..................... shape.rs:108-141
//! - HarfBuzz path (`shape_fallback`, `shape_run`) .... shape.rs:143-438
//!   via the narrow `ShapeAdapter` vtable. The production implementation is
//!   `shape_hb.Backend` (runtime-loaded HarfBuzz); `CharmapAdapter` is a
//!   pure-Zig stand-in for tests and for hosts without the library. The
//!   surrounding logic (tab rewrite, missing-glyph splice, end adjustment,
//!   script collection, effective-feature pass-through) is verbatim.
//! - Fallback memoization: the optional `ShapeAdapter.VTable.note_fallback`
//!   hook reports each fallback attempt's coverage after the splice; it
//!   defaults to a no-op, so adapters and tests without a cache need no
//!   changes. The bounded cache itself lives in `shape_hb.Backend`
//!   (per query attrs + script, invalidated on font registration); `shapeRun`
//!   remains cache-agnostic and only reports outcomes.
//! - `shape_run_cached` key building .................. shape.rs:440-498
//! - Basic path (`shape_skip` + repatch) .............. shape.rs:500-638
//! - `override_fake_italic` ........................... shape.rs:640-650
//! - `ShapeGlyph` ..................................... shape.rs:652-708
//! - `decoration_metrics` ............................. shape.rs:710-731
//! - `ELLIPSIS_SPAN`, `shape_ellipsis` ................ shape.rs:733-773
//! - `ShapeWord` fast/slow paths ...................... shape.rs:775-912
//! - `ShapeSpan` splitting ............................ shape.rs:914-1212
//! - `ShapeLine::build`, `adjust_levels` .............. shape.rs:1215-1530
//! - `reorder` (L2) ................................... shape.rs:1532-1587
//! - `layout`, `fit_glyphs`, `layout_spans`, .......... shape.rs:1589-2302
//!   `layout_middle`, ellipsis helpers
//! - `layout_to_buffer` full engine ................... shape.rs:2304-3083

const std = @import("std");
const attrs_mod = @import("attrs.zig");
const layout = @import("layout.zig");
const layout_mod = layout;
const unicode = @import("unicode.zig");
pub const GlyphRange = layout.GlyphRange;

pub const ShapeError = error{
    OutOfMemory,
    /// BiDi level overflow in `reorder` (`new_lowest_ge_rtl`, shape.rs:1556).
    LevelOverflow,
    /// Glyph byte-offset underflow in `rebaseGlyphs`.
    GlyphUnderflow,
    /// Ellipsis range references a missing `ellipsis_span`.
    EllipsisNotShaped,
    /// A lazily registered font source could not be loaded (missing file,
    /// unreadable path, invalid font data). Shaping callers propagate it;
    /// non-fallible adapter queries degrade instead.
    FontUnavailable,
    /// One paragraph is longer than 4 GiB, past what glyph offsets can hold.
    LineTooLong,
};

// ---------------------------------------------------------------------------
// Canonical re-exports (owners: attrs.zig / layout.zig / unicode.zig)
// ---------------------------------------------------------------------------

/// Placeholder font identifier (owned by `layout.zig` until `font.zig`).
pub const FontId = layout.FontId;

pub const Weight = attrs_mod.Weight;
pub const WEIGHT_NORMAL: Weight = Weight.normal;

pub const Color = attrs_mod.Color;

pub const CacheKeyFlags = attrs_mod.CacheKeyFlags;
/// Skew by 14 degrees to synthesize italic (glyph_cache.rs bit 1).
pub const FLAG_FAKE_ITALIC: CacheKeyFlags = .{ .bits = 1 };

/// Unicode BiDi embedding level: even = LTR, odd = RTL.
pub const Level = layout.Level;
pub const LEVEL_LTR: Level = 0;
pub const LEVEL_RTL: Level = 1;
pub const levelIsRtl = unicode.levelIsRtl;

pub const Metrics = attrs_mod.Metrics;
pub const FontStyle = attrs_mod.Style;
pub const UnderlineStyle = attrs_mod.UnderlineStyle;
pub const TextDecoration = attrs_mod.TextDecoration;
pub const DecorationMetrics = attrs_mod.DecorationMetrics;
pub const GlyphDecorationData = attrs_mod.GlyphDecorationData;

pub const Attrs = attrs_mod.Attrs;
pub const AttrsList = attrs_mod.AttrsList;
pub const Span = attrs_mod.Span;
pub const Feature = attrs_mod.Feature;
pub const FeatureTag = attrs_mod.FeatureTag;

pub const BidiClass = unicode.BidiClass;
pub const Script = unicode.Script;
pub const scriptOf = unicode.scriptOf;
pub const collectScripts = unicode.collectScripts;

/// Grapheme cursor over a byte range (UAX#29 via `unicode.zig`).
pub const GraphemeCursor = unicode.GraphemeIndices;

pub const Wrap = layout.Wrap;
pub const Align = layout.Align;
pub const Ellipsize = layout.Ellipsize;
pub const EllipsizeHeightLimit = layout.EllipsizeHeightLimit;
pub const Hinting = layout.Hinting;
pub const LayoutGlyph = layout.LayoutGlyph;
pub const LayoutLine = layout.LayoutLine;
pub const DecorationSpan = layout.DecorationSpan;

/// Hash canonical owned attrs for run-cache keys.
pub fn hashAttrs(a: *const attrs_mod.AttrsOwned) u64 {
    var h = std.hash.Wyhash.init(0);
    a.hash(&h);
    return h.final();
}

/// `true` when `family` is an explicit font name (drives Basic repatch).
fn familyIsNamed(a: *const attrs_mod.AttrsOwned) bool {
    return switch (a.family_owned.as_family()) {
        .name => true,
        else => false,
    };
}

/// `Attrs::compatible` (attrs.rs:413-418, `6171673`): same shaping-relevant
/// font selection & OpenType features, so one HarfBuzz run covers both.
pub fn attrsCompatible(a: *const attrs_mod.AttrsOwned, b: *const attrs_mod.AttrsOwned) bool {
    return a.family_owned.eql(&b.family_owned) and
        a.stretch.eql(b.stretch) and
        a.style.eql(b.style) and
        a.weight.eql(b.weight) and
        a.font_features.eql(&b.font_features);
}

fn letterSpacing(a: *const attrs_mod.AttrsOwned) f32 {
    return if (a.letter_spacing_opt) |ls| ls.value else 0;
}

fn metricsOpt(a: *const attrs_mod.AttrsOwned) ?attrs_mod.Metrics {
    return if (a.metrics_opt) |m| m.to_metrics() else null;
}

// ---------------------------------------------------------------------------
// UTF-8 / Unicode helpers (self-contained; ezi-code UAX logic is the oracle)
// ---------------------------------------------------------------------------

fn utf8CharLen(first: u8) usize {
    if (first < 0x80) return 1;
    if (first >> 5 == 0b110) return 2;
    if (first >> 4 == 0b1110) return 3;
    if (first >> 3 == 0b11110) return 4;
    return 1;
}

const Decoded = struct {
    cp: u21,
    len: usize,
};

fn decodeOne(text: []const u8, i: usize) Decoded {
    const first = text[i];
    const len = utf8CharLen(first);
    if (i + len > text.len) return .{ .cp = 0xFFFD, .len = 1 };
    if (len == 1) {
        if (first < 0x80) return .{ .cp = first, .len = 1 };
        return .{ .cp = 0xFFFD, .len = 1 };
    }
    var cp: u21 = switch (len) {
        2 => @as(u21, first & 0x1F),
        3 => @as(u21, first & 0x0F),
        else => @as(u21, first & 0x07),
    };
    var j: usize = 1;
    while (j < len) : (j += 1) {
        const b = text[i + j];
        if (b >> 6 != 0b10) return .{ .cp = 0xFFFD, .len = 1 };
        cp = (cp << 6) | @as(u21, b & 0x3F);
    }
    // Reject overlongs / surrogates / out-of-range.
    const min: u21 = switch (len) {
        2 => 0x80,
        3 => 0x800,
        else => 0x10000,
    };
    if (cp < min or (cp >= 0xD800 and cp <= 0xDFFF) or cp > 0x10FFFF) {
        return .{ .cp = 0xFFFD, .len = 1 };
    }
    return .{ .cp = cp, .len = len };
}

fn isAsciiPunct(cp: u21) bool {
    return (cp < 0x80) and switch (@as(u8, @intCast(cp))) {
        '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+', ',', '-', '.', '/', ':', ';', '<', '=', '>', '?', '@', '[', '\\', ']', '^', '_', '`', '{', '|', '}', '~' => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Shaping strategy + base direction (shape.rs:26-106)
// ---------------------------------------------------------------------------

/// The shaping strategy of some text (shape.rs:26-44).
pub const Shaping = enum {
    /// Basic shaping with no font fallback (cheap; caller controls text+font).
    basic,
    /// Advanced shaping and font fallback.
    advanced,

    pub fn run(
        self: Shaping,
        alloc: std.mem.Allocator,
        adapter: ShapeAdapter,
        buf: *ShapeBuffer,
        out: *std.ArrayList(ShapeGlyph),
        line: []const u8,
        attrs: *const AttrsList,
        start_run: usize,
        end_run: usize,
        span_rtl: bool,
    ) ShapeError!void {
        switch (self) {
            .basic => try shapeSkip(alloc, adapter, out, line, attrs, start_run, end_run),
            .advanced => try shapeRunCached(alloc, adapter, buf, out, line, attrs, start_run, end_run, span_rtl),
        }
    }
};

/// Base direction used when shaping text (shape.rs:84-106).
pub const Direction = enum {
    auto,
    left_to_right,
    right_to_left,

    /// Base paragraph level for the bidi algorithm, or `null` to auto-detect
    /// from the text (shape.rs:96-106).
    pub fn bidiLevel(self: Direction) ?Level {
        return switch (self) {
            .auto => null,
            .left_to_right => LEVEL_LTR,
            .right_to_left => LEVEL_RTL,
        };
    }
};

// ---------------------------------------------------------------------------
// Scripts: canonical in `unicode.zig` (`Script`, `scriptOf`,
// `collectScripts`); re-exported at the top of this file.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// ShapeBuffer scratch (shape.rs:108-141)
// ---------------------------------------------------------------------------

pub const VisualLine = struct {
    ranges: std.ArrayList(VlRange) = .empty,
    spaces: u32 = 0,
    w: f32 = 0,
    ellipsized: bool = false,
    elided_byte_range: ?[2]usize = null,

    pub fn clear(self: *VisualLine) void {
        self.ranges.clearRetainingCapacity();
        self.spaces = 0;
        self.w = 0;
        self.ellipsized = false;
        self.elided_byte_range = null;
    }

    pub fn deinit(self: *VisualLine, alloc: std.mem.Allocator) void {
        self.ranges.deinit(alloc);
    }
};

/// Scratch buffers for shaped text (shape.rs:110-135).
///
/// Pooling note: `visual_lines` / `cached_visual_lines` / `glyph_sets` retain
/// `ArrayList` capacity across layouts exactly like the Rust scratch sets.
/// `span_pool` / `word_pool` recycle span/word *shells* for the buffer-layer
/// rebuild cycle; word glyph payloads are owned slices (see `freeShapeWord`
/// via `ShapeWord.deinitChildren`), so unlike Rust's nested-`Vec` take/restore
/// they do not retain inner capacity — documented trade-off of the
/// slice-based word payload design (TODO(shape): revisit with an arena paged
/// store).
pub const ShapeBuffer = struct {
    /// Optional owning allocator for all scratch fields (`scripts`,
    /// `visual_lines`, `cached_visual_lines`, `span_decoration_*`). When set
    /// (e.g. `FontSystem.shape_buffer`), scratch buffers always allocate/free
    /// from this allocator regardless of the caller's `Buffer` allocator.
    scratch_allocator: ?std.mem.Allocator = null,
    scripts: std.ArrayList(Script) = .empty,
    span_pool: std.ArrayList(ShapeSpan) = .empty,
    word_pool: std.ArrayList(ShapeWord) = .empty,
    visual_lines: std.ArrayList(VisualLine) = .empty,
    cached_visual_lines: std.ArrayList(VisualLine) = .empty,
    glyph_sets: std.ArrayList(std.ArrayList(LayoutGlyph)) = .empty,
    /// Flat per-layout decoration spans and per-ShapeSpan offset ranges
    /// populated by `ShapeLine.fillSpanDecorations` (upstream `#511`).
    span_decoration_data: std.ArrayList(DecoRange) = .empty,
    span_decoration_offsets: std.ArrayList(GlyphRange) = .empty,
    /// Reusable fallback scratch buffers (owned by `scratchAlloc`).
    first_missing: std.ArrayList(usize) = .empty,
    fb_missing: std.ArrayList(usize) = .empty,
    fb_glyphs: std.ArrayList(ShapeGlyph) = .empty,
    /// The word being shaped, and the line packed so far (`ShapeLine.build`).
    word_glyphs: std.ArrayList(ShapeGlyph) = .empty,
    line_glyphs: std.ArrayList(LineGlyph) = .empty,
    line_styles: std.ArrayList(ShapeStyle) = .empty,

    /// Line scratch above this many bytes is freed after use, so one huge
    /// paragraph does not pin its own size for the life of the font system.
    const retained_line_bytes = 64 * 1024;

    pub fn init() ShapeBuffer {
        return .{};
    }

    pub fn initWithAllocator(allocator: std.mem.Allocator) ShapeBuffer {
        return .{ .scratch_allocator = allocator };
    }

    pub fn scratchAlloc(self: *const ShapeBuffer, fallback: std.mem.Allocator) std.mem.Allocator {
        return self.scratch_allocator orelse fallback;
    }

    pub fn deinit(self: *ShapeBuffer, alloc: std.mem.Allocator) void {
        const a = self.scratchAlloc(alloc);
        self.scripts.deinit(a);
        for (self.span_pool.items) |*s| s.deinitChildren(a);
        self.span_pool.deinit(a);
        self.word_pool.deinit(a);
        for (self.visual_lines.items) |*vl| vl.deinit(a);
        self.visual_lines.deinit(a);
        for (self.cached_visual_lines.items) |*vl| vl.deinit(a);
        self.cached_visual_lines.deinit(a);
        for (self.glyph_sets.items) |*g| g.deinit(a);
        self.glyph_sets.deinit(a);
        self.span_decoration_data.deinit(a);
        self.span_decoration_offsets.deinit(a);
        self.first_missing.deinit(a);
        self.fb_missing.deinit(a);
        self.fb_glyphs.deinit(a);
        self.word_glyphs.deinit(a);
        self.line_glyphs.deinit(a);
        self.line_styles.deinit(a);
    }

    pub fn takeVisualLine(self: *ShapeBuffer) VisualLine {
        return self.cached_visual_lines.pop() orelse .{};
    }

    pub fn takeGlyphSet(self: *ShapeBuffer) std.ArrayList(LayoutGlyph) {
        return self.glyph_sets.pop() orelse .empty;
    }
};

// ---------------------------------------------------------------------------
// Shaping adapter (narrow HarfBuzz/swash seam; pure-Zig fallback included)
// ---------------------------------------------------------------------------

/// One shaped glyph from the backend. `cluster` is the byte offset (relative
/// to the run start) of the shaping cluster, mirroring `info.cluster`.
pub const ShapedRunGlyph = struct {
    glyph_id: u16,
    cluster: usize,
    x_advance: f32,
    y_advance: f32,
    x_offset: f32,
    y_offset: f32,
};

/// EM-normalized font metrics for shaping.
pub const ShapingFontMetrics = struct {
    ascent: f32,
    descent: f32,
    monospace_width: ?f32 = null,
    italic_or_oblique: bool = false,
    monospaced: bool = false,
    /// Design-unit underline metrics from the face (`post`), or null to use
    /// the cosmic-text fallbacks in `decorationMetrics`.
    underline: ?DecoSpec = null,
    /// Design-unit strikeout metrics from the face (`OS/2`), or null fallback.
    strikethrough: ?DecoSpec = null,
    /// Design units per em and ascent in design units, for
    /// `decorationMetrics` (shape.rs:710-731).
    units_per_em: f32 = 0,
    ascent_units: f32 = 0,
};

pub const ProbeResult = struct {
    /// Shaped glyph count for the probe text.
    count: usize,
    /// Raw charmap ids for comparison (contextual-alternate detection).
    shaped_ids: [2]u16 = .{ 0, 0 },
    charmap_ids: [2]u16 = .{ 0, 0 },
};

/// Narrow adapter interface standing in for HarfBuzz (`harfrust` shape plans +
/// `shape_with_plan`) and the font fallback iterator.
/// Family selector for a font query, mirroring the canonical family kinds
/// without importing attrs/font_system types (keeps this module standalone).
pub const FontFamilyKind = enum { name, serif, sans_serif, cursive, fantasy, monospace };

/// Match attributes for per-run font selection, passed to the adapter's
/// `font_for` / `fallback_for` (primitives only; see `fontQueryFor`).
pub const FontQuery = struct {
    family_kind: FontFamilyKind,
    /// Borrowed family name; only meaningful for `.name`.
    family_name: []const u8 = "",
    /// OS/2 weight class (400 = normal).
    weight: u16 = 400,
    /// OS/2 width class 1..9 (5 = normal).
    stretch: u8 = 5,
    /// 0 = normal, 1 = italic, 2 = oblique.
    style: u8 = 0,
    /// The run's primary script. A resolver whose requested family is not
    /// installed picks the first script/common fallback as the primary
    /// (shape.rs:326-348), which needs it.
    script: Script = .common,
};

/// Build the adapter query for an owned attribute span.
pub fn fontQueryFor(a: *const attrs_mod.AttrsOwned) FontQuery {
    const family = a.family_owned.as_family();
    return .{
        .family_kind = switch (family) {
            .name => .name,
            .serif => .serif,
            .sans_serif => .sans_serif,
            .cursive => .cursive,
            .fantasy => .fantasy,
            .monospace => .monospace,
        },
        .family_name = switch (family) {
            .name => |n| n,
            else => "",
        },
        .weight = a.weight.value,
        .stretch = a.stretch.to_number(),
        .style = @backingInt(a.style),
    };
}

/// Narrow shaping seam.
///
/// `shape_hb.Backend` is the production implementation (real HarfBuzz loaded at
/// runtime through `dynload`); `CharmapAdapter` below is a pure-Zig stand-in
/// used by tests and by hosts without the library. `shapeFallback`/`shapeRun`
/// implement the surrounding logic exactly (tab rewrite, feature pass-through,
/// missing collection, end adjustment, fallback splice).
/// Re-export: the age-stamped shaped-run cache consulted by the advanced
/// path through the adapter seam (`ShapeAdapter.runCache`).
pub const ShapeRunCache = @import("shape_run_cache.zig").ShapeRunCache;
const run_cache_mod = @import("shape_run_cache.zig");

pub const ShapeAdapter = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Shape `text` with `font`, applying `features` (the run's effective
        /// `attrs.font_features`, in order) over the whole run. The slice is
        /// borrowed for the duration of the call and may be empty for the
        /// default font behavior; backends that cannot express features must
        /// still receive them here (upstream `shape_fallback` builds
        /// `rb_font_features` from the run-start span and shapes with them,
        /// shape.rs:181-215).
        shape_run: *const fn (
            ptr: *anyopaque,
            alloc: std.mem.Allocator,
            font: FontId,
            text: []const u8,
            rtl: bool,
            features: []const Feature,
        ) ShapeError![]ShapedRunGlyph,
        map_glyph: *const fn (ptr: *anyopaque, font: FontId, cp: u21) u16,
        advance_em: *const fn (ptr: *anyopaque, font: FontId, glyph_id: u16) f32,
        font_metrics: *const fn (ptr: *anyopaque, font: FontId) ShapingFontMetrics,
        primary_font: *const fn (ptr: *anyopaque) FontId,
        /// Apply the requested OS/2 weight (variable-font `wght` axis) to all
        /// subsequent shaping queries. Static faces ignore it. Callers use
        /// `query.weight`; the adapter keeps the value until changed.
        set_weight: *const fn (ptr: *anyopaque, weight: u16) void,
        /// Best primary font for `query`, or `null` when the backend has no
        /// matching registered face (caller then uses `primary_font`).
        font_for: *const fn (ptr: *anyopaque, query: FontQuery) ?FontId,
        /// Font used to repatch missing glyphs in Basic shaping for a generic
        /// sans/mono query (shape.rs:526-583); `null` leaves the missing
        /// glyphs as `.notdef` instead of panicking on an unknown id.
        repatch_font: *const fn (ptr: *anyopaque, query: FontQuery) ?FontId,
        /// `attempt`-th fallback font for `query` + `script`, or `null` when
        /// exhausted (stands in for `FontFallbackIter::next`).
        fallback_for: *const fn (ptr: *anyopaque, query: FontQuery, script: Script, attempt: usize) ?FontId,
        /// `attempt`-th fallback font for `script`, or `null` when exhausted
        /// (legacy script-only path; retained for backends without attr
        /// matching).
        fallback_font: *const fn (ptr: *anyopaque, script: Script, attempt: usize) ?FontId,
        /// Shape the two-char probe text for the punct-ligature check.
        probe_pair: *const fn (ptr: *anyopaque, font: FontId, c1: u21, c2: u21) ProbeResult,
        /// Age-stamped shaped-run cache for the advanced path. `null` (the
        /// default) disables caching for this adapter — mirroring
        /// cosmic-text's default-off `shape-run-cache` feature — so test
        /// doubles keep counting every shape call; the real HarfBuzz backend
        /// returns its persistent cache (see `shapeRunCached`).
        run_cache: ?*const fn (ptr: *anyopaque) ?*ShapeRunCache = null,
        /// Optional: outcome of one fallback attempt in `shapeRun` (a no-op
        /// when unset, which is the default so charmap/test adapters need no
        /// changes). `font` was shaped for the run and `covered` is true when
        /// its glyphs replaced at least one previously missing glyph after
        /// splicing. Backends use it to memoize successful fallback selection;
        /// see `shape_hb.Backend`'s fallback memo for the key/bounds policy.
        /// Called for every successful fallback shape (including `covered =
        /// false`), so a backend can also observe scan exhaustion.
        note_fallback: ?*const fn (
            ptr: *anyopaque,
            query: FontQuery,
            script: Script,
            font: FontId,
            covered: bool,
        ) void = null,
        /// Optional zero-alloc shaping hook returning a slice borrowed from the
        /// backend's reusable scratch buffer (valid until the next shape call).
        shape_run_borrowed: ?*const fn (
            ptr: *anyopaque,
            font: FontId,
            text: []const u8,
            rtl: bool,
            features: []const Feature,
        ) ShapeError![]const ShapedRunGlyph = null,
    };

    pub fn shapeRun(self: ShapeAdapter, alloc: std.mem.Allocator, font: FontId, text: []const u8, rtl: bool, features: []const Feature) ShapeError![]ShapedRunGlyph {
        return self.vtable.shape_run(self.ptr, alloc, font, text, rtl, features);
    }
    pub fn mapGlyph(self: ShapeAdapter, font: FontId, cp: u21) u16 {
        return self.vtable.map_glyph(self.ptr, font, cp);
    }
    pub fn advanceEm(self: ShapeAdapter, font: FontId, glyph_id: u16) f32 {
        return self.vtable.advance_em(self.ptr, font, glyph_id);
    }
    pub fn fontMetrics(self: ShapeAdapter, font: FontId) ShapingFontMetrics {
        return self.vtable.font_metrics(self.ptr, font);
    }
    pub fn primaryFont(self: ShapeAdapter) FontId {
        return self.vtable.primary_font(self.ptr);
    }
    /// Set the weight applied by subsequent shaping queries (variable fonts;
    /// static faces ignore it).
    pub fn setWeight(self: ShapeAdapter, weight: u16) void {
        self.vtable.set_weight(self.ptr, weight);
    }
    pub fn fontFor(self: ShapeAdapter, query: FontQuery) ?FontId {
        return self.vtable.font_for(self.ptr, query);
    }
    pub fn repatchFont(self: ShapeAdapter, query: FontQuery) ?FontId {
        return self.vtable.repatch_font(self.ptr, query);
    }
    pub fn fallbackFor(self: ShapeAdapter, query: FontQuery, script: Script, attempt: usize) ?FontId {
        return self.vtable.fallback_for(self.ptr, query, script, attempt);
    }
    pub fn fallbackFont(self: ShapeAdapter, script: Script, attempt: usize) ?FontId {
        return self.vtable.fallback_font(self.ptr, script, attempt);
    }
    pub fn probePair(self: ShapeAdapter, font: FontId, c1: u21, c2: u21) ProbeResult {
        return self.vtable.probe_pair(self.ptr, font, c1, c2);
    }
    /// Report the outcome of one fallback attempt to an interested backend.
    /// No-op when the vtable leaves `note_fallback` unset (the default).
    pub fn noteFallback(self: ShapeAdapter, query: FontQuery, script: Script, font: FontId, covered: bool) void {
        if (self.vtable.note_fallback) |hook| hook(self.ptr, query, script, font, covered);
    }
    /// The advanced path's shaped-run cache, or `null` when this adapter
    /// disables caching (the default for test doubles; upstream's feature is
    /// default-off too).
    pub fn runCache(self: ShapeAdapter) ?*ShapeRunCache {
        const hook = self.vtable.run_cache orelse return null;
        return hook(self.ptr);
    }
};

pub const PRIMARY_FONT_ID: FontId = 1;
pub const FALLBACK_FONT_ID: FontId = 2;
pub const SANS_FALLBACK_ID: FontId = 10;
pub const MONO_FALLBACK_ID: FontId = 11;

/// Pure-Zig fallback backend: charmap-advance shaping (no GSUB/GPOS). Test
/// double and no-backend stand-in; NOT a HarfBuzz replacement.
pub const CharmapAdapter = struct {
    advance_em: f32 = 0.6,
    ascent: f32 = 0.8,
    descent: f32 = 0.2,
    /// Codepoints the primary font reports as missing (`.notdef`).
    primary_missing: []const u21 = &.{},
    /// Codepoints the fallback font reports as missing.
    fallback_missing: []const u21 = &.{},
    /// Codepoints the Basic-repatch fonts report as missing.
    repatch_missing: []const u21 = &.{},
    monospaced_primary: bool = false,
    /// Punct pairs that shape as a ligature (probe returns `count = 1`).
    ligature_probe_count: usize = 2,
    runs_shaped: usize = 0,
    /// Optional shaped-run cache for wiring tests (`null` = disabled, the
    /// default; the real cache lives on `shape_hb.Backend`).
    test_run_cache: ?*ShapeRunCache = null,

    pub fn adapter(self: *CharmapAdapter) ShapeAdapter {
        return .{ .ptr = self, .vtable = &.{
            .shape_run = charmapShapeRun,
            .map_glyph = mapGlyph,
            .advance_em = advanceEm,
            .font_metrics = fontMetrics,
            .primary_font = primaryFont,
            .set_weight = charmapSetWeight,
            .font_for = charmapFontFor,
            .repatch_font = charmapRepatchFont,
            .fallback_for = charmapFallbackFor,
            .fallback_font = fallbackFont,
            .probe_pair = probePair,
            .run_cache = charmapRunCache,
        } };
    }

    fn charmapRunCache(ptr: *anyopaque) ?*ShapeRunCache {
        const self: *CharmapAdapter = @ptrCast(@alignCast(ptr));
        return self.test_run_cache;
    }

    /// The charmap stand-in has no database; named queries keep the old
    /// primary/fallback selection by returning null from the attr query.
    fn charmapFontFor(ptr: *anyopaque, query: FontQuery) ?FontId {
        _ = ptr;
        _ = query;
        return null;
    }

    /// Generic-family repatch for Basic shaping: the stand-in exposes the
    /// legacy Sans/Mono ids, which `missingFor` maps to `repatch_missing`.
    fn charmapRepatchFont(ptr: *anyopaque, query: FontQuery) ?FontId {
        _ = ptr;
        return switch (query.family_kind) {
            .monospace => MONO_FALLBACK_ID,
            .sans_serif => SANS_FALLBACK_ID,
            else => null,
        };
    }

    fn charmapFallbackFor(ptr: *anyopaque, query: FontQuery, script: Script, attempt: usize) ?FontId {
        _ = query;
        return fallbackFont(ptr, script, attempt);
    }

    fn missingFor(self: *const CharmapAdapter, font: FontId) []const u21 {
        if (font == PRIMARY_FONT_ID) return self.primary_missing;
        if (font == FALLBACK_FONT_ID) return self.fallback_missing;
        return self.repatch_missing;
    }

    fn mapImpl(self: *const CharmapAdapter, font: FontId, cp: u21) u16 {
        if (cp == '\t') return self.mapImpl(font, ' ');
        if (cp < 0x20 or cp == 0x7F) return 0;
        for (self.missingFor(font)) |m| {
            if (m == cp) return 0;
        }
        if (cp > 0x10FFFF) return 0;
        const id: u32 = @as(u32, @intCast(cp % 0xFFFE)) + 1;
        return @intCast(id);
    }

    fn mapGlyph(ptr: *anyopaque, font: FontId, cp: u21) u16 {
        const self: *const CharmapAdapter = @ptrCast(@alignCast(ptr));
        return self.mapImpl(font, cp);
    }

    fn advanceEm(ptr: *anyopaque, font: FontId, glyph_id: u16) f32 {
        const self: *const CharmapAdapter = @ptrCast(@alignCast(ptr));
        _ = font;
        _ = glyph_id;
        return self.advance_em;
    }

    fn fontMetrics(ptr: *anyopaque, font: FontId) ShapingFontMetrics {
        const self: *const CharmapAdapter = @ptrCast(@alignCast(ptr));
        _ = font;
        return .{
            .ascent = self.ascent,
            .descent = self.descent,
            .monospace_width = if (self.monospaced_primary) self.advance_em else null,
            .monospaced = self.monospaced_primary,
            // No real face: expose a nominal upem/ascent so
            // `decorationMetrics` applies the cosmic-text fallbacks.
            .units_per_em = 1000,
            .ascent_units = self.ascent * 1000,
        };
    }

    fn primaryFont(ptr: *anyopaque) FontId {
        _ = ptr;
        return PRIMARY_FONT_ID;
    }

    /// The charmap stand-in has no variation support; the weight is ignored
    /// (`ShapeGlyph.font_weight` still records the requested value).
    fn charmapSetWeight(ptr: *anyopaque, weight: u16) void {
        _ = ptr;
        _ = weight;
    }

    fn fallbackFont(ptr: *anyopaque, script: Script, attempt: usize) ?FontId {
        _ = ptr;
        _ = script;
        if (attempt == 0) return FALLBACK_FONT_ID;
        return null;
    }

    fn probePair(ptr: *anyopaque, font: FontId, c1: u21, c2: u21) ProbeResult {
        const self: *const CharmapAdapter = @ptrCast(@alignCast(ptr));
        const m1 = self.mapImpl(font, c1);
        const m2 = self.mapImpl(font, c2);
        return .{
            .count = self.ligature_probe_count,
            .shaped_ids = .{ m1, m2 },
            .charmap_ids = .{ m1, m2 },
        };
    }

    fn charmapShapeRun(ptr: *anyopaque, alloc: std.mem.Allocator, font: FontId, text: []const u8, rtl: bool, features: []const Feature) ShapeError![]ShapedRunGlyph {
        _ = features; // No GSUB/GPOS: the stand-in has no feature support.
        const self: *CharmapAdapter = @ptrCast(@alignCast(ptr));
        self.runs_shaped += 1;
        var out: std.ArrayList(ShapedRunGlyph) = .empty;
        errdefer out.deinit(alloc);
        var i: usize = 0;
        while (i < text.len) {
            const d = decodeOne(text, i);
            const id = self.mapImpl(font, d.cp);
            try out.append(alloc, .{
                .glyph_id = id,
                .cluster = i,
                .x_advance = self.advance_em,
                .y_advance = 0,
                .x_offset = 0,
                .y_offset = 0,
            });
            i += d.len;
        }
        // HarfBuzz emits RTL runs in visual order (rightmost glyph first);
        // the ported end-adjustment and BiDi reorder depend on descending
        // clusters, so mirror that here instead of returning logical order.
        if (rtl) std.mem.reverse(ShapedRunGlyph, out.items);
        return out.toOwnedSlice(alloc);
    }
};

// ---------------------------------------------------------------------------
// shape_fallback (shape.rs:143-296) — adapter path
// ---------------------------------------------------------------------------

/// Replace every `'\t'` in `run` with `' '` for shaping (shape.rs:165-173).
///
/// Byte-length preserving, so returned cluster offsets still index the
/// caller's original `line`. The common tab-free case borrows `run` and
/// performs no allocation; the caller owns the returned slice either way and
/// must free it with `alloc`.
pub fn rewriteTabs(alloc: std.mem.Allocator, run: []const u8) std.mem.Allocator.Error![]u8 {
    if (std.mem.indexOfScalar(u8, run, '\t') == null) return alloc.dupe(u8, run);
    const copy = try alloc.dupe(u8, run);
    for (copy) |*byte| {
        if (byte.* == '\t') byte.* = ' ';
    }
    return copy;
}

pub const FallbackResult = struct {
    glyphs: []ShapeGlyph,
    missing: []usize,

    pub fn deinit(self: *FallbackResult, alloc: std.mem.Allocator) void {
        alloc.free(self.glyphs);
        alloc.free(self.missing);
    }
};

/// Shape one font run (shape.rs:143-296). Tab rewrite, per-glyph attrs
/// (`letter_spacing`, color, fake-italic…), missing collection and LTR/RTL end
/// adjustment are verbatim; shaping itself, including the effective feature
/// set and the backend's plan handling, is the `ShapeAdapter.shapeRun` call
/// below.
/// NOTE: `buffer.guess_segment_properties()` (shape.rs:174-177) lives in the
/// backend; the adapter contract requires the caller to pass the span's `rtl`
/// consistently.
const TablessRun = struct {
    slice: []const u8,
    owned: ?[]u8 = null,

    fn deinit(self: TablessRun, alloc: std.mem.Allocator) void {
        if (self.owned) |buf| alloc.free(buf);
    }
};

/// Borrow `run` with zero allocation when it contains no `'\t'`; otherwise
/// return a space-rewritten owned copy.
fn rewriteTabsBorrow(alloc: std.mem.Allocator, run: []const u8) std.mem.Allocator.Error!TablessRun {
    if (std.mem.indexOfScalar(u8, run, '\t') == null) {
        return .{ .slice = run, .owned = null };
    }
    const copy = try alloc.dupe(u8, run);
    for (copy) |*byte| {
        if (byte.* == '\t') byte.* = ' ';
    }
    return .{ .slice = copy, .owned = copy };
}

/// Shape one font run directly into `out_glyphs` and `missing_out`, avoiding
/// per-word intermediate slice allocations when the adapter supports
/// `shape_run_borrowed` and the run contains no tabs.
fn shapeFallbackInto(
    alloc: std.mem.Allocator,
    missing_alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    font: FontId,
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
    span_rtl: bool,
    out_glyphs: *std.ArrayList(ShapeGlyph),
    missing_out: *std.ArrayList(usize),
) ShapeError!void {
    const run = line[start_run..end_run];
    const fm = adapter.fontMetrics(font);
    const tabless = try rewriteTabsBorrow(alloc, run);
    defer tabless.deinit(alloc);
    const feats = attrs.get_span(start_run).font_features.features.items;

    var owned_shaped: ?[]ShapedRunGlyph = null;
    defer if (owned_shaped) |s| alloc.free(s);
    const shaped: []const ShapedRunGlyph = if (adapter.vtable.shape_run_borrowed) |borrowed_fn|
        try borrowed_fn(adapter.ptr, font, tabless.slice, span_rtl, feats)
    else blk: {
        const s = try adapter.shapeRun(alloc, font, tabless.slice, span_rtl, feats);
        owned_shaped = s;
        break :blk s;
    };

    const glyph_start = out_glyphs.items.len;
    try out_glyphs.ensureUnusedCapacity(alloc, shaped.len);

    // Fast path: when there are no attribute spans on this line, all glyphs
    // share `default_attrs`, skipping per-glyph `attrs.get_span` calls.
    const uniform_attrs: ?*const attrs_mod.AttrsOwned = if (attrs.spans.items.len == 0)
        &attrs.default_attrs
    else
        null;

    for (shaped) |info| {
        const start_glyph = start_run + info.cluster;
        if (info.glyph_id == 0) {
            try missing_out.append(missing_alloc, start_glyph);
        }
        const ga = uniform_attrs orelse attrs.get_span(start_glyph);
        out_glyphs.appendAssumeCapacity(.{
            .start = start_glyph,
            .end = end_run,
            .x_advance = info.x_advance + letterSpacing(ga),
            .y_advance = info.y_advance,
            .x_offset = info.x_offset,
            .y_offset = info.y_offset,
            .ascent = fm.ascent,
            .descent = fm.descent,
            .mono_width = fm.monospace_width,
            .font_id = font,
            .font_weight = ga.weight,
            .glyph_id = info.glyph_id,
            .color_opt = ga.color_opt,
            .metadata = ga.metadata,
            .flags = overrideFakeItalic(ga.cache_key_flags, fm.italic_or_oblique, ga.style),
            .metrics_opt = metricsOpt(ga),
        });
    }

    adjustGlyphEnds(out_glyphs.items[glyph_start..], span_rtl);
}

pub fn shapeFallback(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    font: FontId,
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
    span_rtl: bool,
) ShapeError!FallbackResult {
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    errdefer glyphs.deinit(alloc);
    var missing: std.ArrayList(usize) = .empty;
    errdefer missing.deinit(alloc);
    try shapeFallbackInto(alloc, alloc, adapter, font, line, attrs, start_run, end_run, span_rtl, &glyphs, &missing);
    const owned_glyphs = try glyphs.toOwnedSlice(alloc);
    errdefer alloc.free(owned_glyphs);
    return .{ .glyphs = owned_glyphs, .missing = try missing.toOwnedSlice(alloc) };
}

/// End-of-glyph adjustment, verbatim from shape.rs:267-290.
pub fn adjustGlyphEnds(glyphs: []ShapeGlyph, rtl: bool) void {
    if (glyphs.len == 0) return;
    if (rtl) {
        var i: usize = 1;
        while (i < glyphs.len) : (i += 1) {
            const next_start = glyphs[i - 1].start;
            const next_end = glyphs[i - 1].end;
            if (glyphs[i].start == next_start) {
                glyphs[i].end = next_end;
            } else {
                glyphs[i].end = next_start;
            }
        }
    } else {
        var i: usize = glyphs.len - 1;
        while (i > 0) {
            const next_start = glyphs[i].start;
            const next_end = glyphs[i].end;
            if (glyphs[i - 1].start == next_start) {
                glyphs[i - 1].end = next_end;
            } else {
                glyphs[i - 1].end = next_start;
            }
            i -= 1;
        }
    }
}

// ---------------------------------------------------------------------------
// shape_run (shape.rs:298-438) + missing-glyph splice
// ---------------------------------------------------------------------------

/// Non-quadratic fallback glyph splice (upstream `2b4c6be`): keeps fallback
/// glyphs covering clusters that were missing in primary and resolved in the
/// fallback, removes replaced primary glyphs in one linear pass, appends the
/// new glyphs, and restores monotonic cluster order.
pub fn spliceFallback(
    glyphs: *std.ArrayList(ShapeGlyph),
    alloc: std.mem.Allocator,
    glyph_start: usize,
    fb_glyphs: []const ShapeGlyph,
    fb_missing: []const usize,
    missing: *std.AutoHashMapUnmanaged(usize, void),
    span_rtl: bool,
) ShapeError!bool {
    var fb_miss_set: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer fb_miss_set.deinit(alloc);
    try fb_miss_set.ensureTotalCapacity(alloc, @intCast(fb_missing.len));
    for (fb_missing) |m| fb_miss_set.putAssumeCapacity(m, {});

    var kept: std.ArrayList(ShapeGlyph) = .empty;
    defer kept.deinit(alloc);
    var added: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer added.deinit(alloc);

    for (fb_glyphs) |g| {
        if (missing.contains(g.start) and !fb_miss_set.contains(g.start)) {
            try kept.append(alloc, g);
            var pos = g.start;
            while (pos < g.end) : (pos += 1) {
                _ = missing.remove(pos);
                try added.put(alloc, pos, {});
            }
        }
    }
    if (added.count() == 0) return false;

    // Remove replaced primary glyphs in a single O(G) compaction pass.
    var write_i = glyph_start;
    var read_i = glyph_start;
    while (read_i < glyphs.items.len) : (read_i += 1) {
        if (!added.contains(glyphs.items[read_i].start)) {
            glyphs.items[write_i] = glyphs.items[read_i];
            write_i += 1;
        }
    }
    glyphs.items.len = write_i;

    try glyphs.appendSlice(alloc, kept.items);
    const run_slice = glyphs.items[glyph_start..];
    if (span_rtl) {
        std.mem.sort(ShapeGlyph, run_slice, {}, struct {
            fn lessThan(_: void, a: ShapeGlyph, b: ShapeGlyph) bool {
                return a.start > b.start;
            }
        }.lessThan);
    } else {
        std.mem.sort(ShapeGlyph, run_slice, {}, struct {
            fn lessThan(_: void, a: ShapeGlyph, b: ShapeGlyph) bool {
                return a.start < b.start;
            }
        }.lessThan);
    }
    return true;
}

/// Shape one bidi/atomic run with font fallback (shape.rs:298-438).
pub fn shapeRun(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    buf: *ShapeBuffer,
    out: *std.ArrayList(ShapeGlyph),
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
    span_rtl: bool,
) ShapeError!void {
    // Re-use the previous script buffer if possible (shape.rs:307-311).
    buf.scripts.clearRetainingCapacity();
    try collectScripts(&buf.scripts, buf.scratchAlloc(alloc), line, start_run, end_run);

    // Per-run attr-driven primary selection (shape.rs:326-348): the query is
    // taken from the effective attrs at the run start; backends without a
    // database return null and keep their global primary font.
    const run_attrs = attrs.get_span(start_run);
    var query = fontQueryFor(run_attrs);
    const script: Script = if (buf.scripts.items.len > 0) buf.scripts.items[0] else .common;
    query.script = script;
    // Match the backend's variation state to this run's requested weight
    // before any font-selection or shaping query (no-op for static faces).
    adapter.setWeight(query.weight);
    var primary = adapter.fontFor(query) orelse adapter.primaryFont();

    const sa = buf.scratchAlloc(alloc);
    var primary_retried = false;
    const glyph_start = out.items.len;
    buf.first_missing.clearRetainingCapacity();
    while (true) {
        out.items.len = glyph_start;
        buf.first_missing.clearRetainingCapacity();
        shapeFallbackInto(alloc, sa, adapter, primary, line, attrs, start_run, end_run, span_rtl, out, &buf.first_missing) catch |err| {
            if (err != error.FontUnavailable or primary_retried) return err;
            primary_retried = true;
            const alt = adapter.fontFor(query) orelse return err;
            if (alt == primary) return err;
            primary = alt;
            continue;
        };
        break;
    }

    if (buf.first_missing.items.len == 0) return;

    // Fast path: every primary glyph was missing (e.g. Arabic/Hebrew/CJK/Emoji
    // under a Latin primary font). Try the first fallback directly; if it covers
    // the entire run with zero missing glyphs, swap in place without allocating
    // any HashMaps or running spliceFallback.
    var attempt: usize = 0;
    if (buf.first_missing.items.len == out.items.len - glyph_start) {
        while (adapter.fallbackFor(query, script, attempt)) |fb| {
            attempt += 1;
            buf.fb_glyphs.clearRetainingCapacity();
            buf.fb_missing.clearRetainingCapacity();
            shapeFallbackInto(sa, sa, adapter, fb, line, attrs, start_run, end_run, span_rtl, &buf.fb_glyphs, &buf.fb_missing) catch |err| {
                if (err == error.FontUnavailable) continue;
                return err;
            };
            if (buf.fb_missing.items.len == 0 and buf.fb_glyphs.items.len > 0) {
                out.items.len = glyph_start;
                try out.appendSlice(alloc, buf.fb_glyphs.items);
                adapter.noteFallback(query, script, fb, true);
                return;
            }
            // Partial coverage on this fallback: initialize the general splice
            // map and apply `fb` without shaping it a second time.
            var missing: std.AutoHashMapUnmanaged(usize, void) = .empty;
            defer missing.deinit(alloc);
            try missing.ensureTotalCapacity(alloc, @intCast(buf.first_missing.items.len));
            for (buf.first_missing.items) |m| missing.putAssumeCapacity(m, {});
            const covered = try spliceFallback(out, alloc, glyph_start, buf.fb_glyphs.items, buf.fb_missing.items, &missing, span_rtl);
            adapter.noteFallback(query, script, fb, covered);
            while (missing.count() > 0) {
                const fb_next = adapter.fallbackFor(query, script, attempt) orelse break;
                attempt += 1;
                buf.fb_glyphs.clearRetainingCapacity();
                buf.fb_missing.clearRetainingCapacity();
                shapeFallbackInto(sa, sa, adapter, fb_next, line, attrs, start_run, end_run, span_rtl, &buf.fb_glyphs, &buf.fb_missing) catch |err| {
                    if (err == error.FontUnavailable) continue;
                    return err;
                };
                const cov = try spliceFallback(out, alloc, glyph_start, buf.fb_glyphs.items, buf.fb_missing.items, &missing, span_rtl);
                adapter.noteFallback(query, script, fb_next, cov);
            }
            return;
        }
        return;
    }

    var missing: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer missing.deinit(alloc);
    try missing.ensureTotalCapacity(alloc, @intCast(buf.first_missing.items.len));
    for (buf.first_missing.items) |m| missing.putAssumeCapacity(m, {});

    // Fallback loop (shape.rs:350-425, `2b4c6be` non-quadratic).
    while (missing.count() > 0) {
        const fb = adapter.fallbackFor(query, script, attempt) orelse break;
        attempt += 1;
        buf.fb_glyphs.clearRetainingCapacity();
        buf.fb_missing.clearRetainingCapacity();
        shapeFallbackInto(sa, sa, adapter, fb, line, attrs, start_run, end_run, span_rtl, &buf.fb_glyphs, &buf.fb_missing) catch |err| {
            if (err == error.FontUnavailable) continue;
            return err;
        };
        const covered = try spliceFallback(out, alloc, glyph_start, buf.fb_glyphs.items, buf.fb_missing.items, &missing, span_rtl);
        adapter.noteFallback(query, script, fb, covered);
    }
}

// ---------------------------------------------------------------------------
// shape_run_cached key (shape.rs:440-498)
// ---------------------------------------------------------------------------

/// Run-relative non-default span for cache keys.
pub const RunKeySpan = struct {
    start: usize,
    end: usize,
    hash: u64,
};

/// Cache-key half of `shape_run_cached` (shape.rs:452-469): run text plus
/// default-attrs hash plus relativized non-default spans. The glyph
/// store/lookup itself lives in `shape_run_cache.zig` (`ShapeRunCache`,
/// whose key now uses canonical `attrs.AttrsOwned` equality).
pub const RunKey = struct {
    text: []const u8,
    default_hash: u64,
    spans: []RunKeySpan,

    pub fn deinit(self: *RunKey, alloc: std.mem.Allocator) void {
        alloc.free(self.spans);
    }
};

/// Build the run key, verbatim from shape.rs:452-469: spans matching the
/// defaults are skipped, ranges are clamped to the run and relativized, and
/// empty intersections are dropped.
pub fn buildRunKey(
    alloc: std.mem.Allocator,
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
) ShapeError!RunKey {
    const default_hash = hashAttrs(&attrs.default_attrs);
    var spans: std.ArrayList(RunKeySpan) = .empty;
    errdefer spans.deinit(alloc);
    for (attrs.spans.items) |*s| {
        // Skip if attrs matches default attrs (shape.rs:463-466).
        if (s.attrs.eql(&attrs.default_attrs)) continue;
        const start = @max(s.start, start_run) -| start_run;
        const end = @min(s.end, end_run) -| start_run;
        if (end > start) {
            try spans.append(alloc, .{ .start = start, .end = end, .hash = hashAttrs(&s.attrs) });
        }
    }
    return .{
        .text = line[start_run..end_run],
        .default_hash = default_hash,
        .spans = try spans.toOwnedSlice(alloc),
    };
}

/// Rebase glyph byte offsets by a signed delta: `+start_run` on cache hit,
/// `-start_run` on store (shape.rs:470-497). Underflow is an explicit error.
pub fn rebaseGlyphs(glyphs: []ShapeGlyph, delta: isize) ShapeError!void {
    if (delta >= 0) {
        const d: usize = @intCast(delta);
        for (glyphs) |*g| {
            g.start += d;
            g.end += d;
        }
    } else {
        const d: usize = @intCast(-delta);
        for (glyphs) |*g| {
            if (g.start < d or g.end < d) return error.GlyphUnderflow;
            g.start -= d;
            g.end -= d;
        }
    }
}

// ---------------------------------------------------------------------------
// Basic path: shape_skip (shape.rs:500-638)
// ---------------------------------------------------------------------------

/// Per-character charmap shaping (shape.rs:587-638), appending directly into
/// `out` so the basic path never allocates a temporary slice per word.
pub fn shapeSkipAppend(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    out: *std.ArrayList(ShapeGlyph),
    font: FontId,
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
) ShapeError!void {
    // Basic shaping still needs the run's weight (variable fonts); set it
    // before any `mapGlyph`/`advanceEm`/`fontMetrics` query.
    adapter.setWeight(attrs.get_span(start_run).weight.value);
    const fm = adapter.fontMetrics(font);
    // One glyph max per source byte: reserve up front to skip growth copies.
    try out.ensureTotalCapacity(alloc, out.items.len + (end_run - start_run));
    var i = start_run;
    while (i < end_run) {
        const d = decodeOne(line, i);
        const id = adapter.mapGlyph(font, d.cp);
        const ga = attrs.get_span(i);
        try out.append(alloc, .{
            .start = i,
            .end = i + d.len,
            .x_advance = adapter.advanceEm(font, id) + letterSpacing(ga),
            .y_advance = 0,
            .x_offset = 0,
            .y_offset = 0,
            .ascent = fm.ascent,
            .descent = fm.descent,
            .mono_width = fm.monospace_width,
            .font_id = font,
            .font_weight = ga.weight,
            .glyph_id = id,
            .color_opt = ga.color_opt,
            .metadata = ga.metadata,
            .flags = overrideFakeItalic(ga.cache_key_flags, fm.italic_or_oblique, ga.style),
            .metrics_opt = metricsOpt(ga),
        });
        i += d.len;
    }
}

/// Per-character charmap shaping (shape.rs:587-638) into a fresh slice
/// (compat wrapper over `shapeSkipAppend`).
pub fn shapeSkipGlyphs(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    font: FontId,
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
) ShapeError![]ShapeGlyph {
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    errdefer glyphs.deinit(alloc);
    try shapeSkipAppend(alloc, adapter, &glyphs, font, line, attrs, start_run, end_run);
    return glyphs.toOwnedSlice(alloc);
}

/// Advanced-path shaped-run cache (upstream `shape_run_cached`, behind the
/// default-off `shape-run-cache` feature; always available here, opt-in per
/// adapter via `VTable.run_cache`). Identical `(run text, default attrs,
/// non-default spans)` runs shape once per cache lifetime; stored glyphs keep
/// run-relative byte offsets and are rebased to the caller's absolute range on
/// every use, so a hit is indistinguishable from fresh shaping (the image and
/// wrap suites enforce that equality).
pub fn shapeRunCached(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    buf: *ShapeBuffer,
    out: *std.ArrayList(ShapeGlyph),
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
    span_rtl: bool,
) ShapeError!void {
    const cache = adapter.runCache() orelse {
        return shapeRun(alloc, adapter, buf, out, line, attrs, start_run, end_run, span_rtl);
    };

    // Borrowed lookup key: the run text plus every non-default attrs span
    // overlapping it, with run-relative ranges (mirrors `ShapeRunKey`).
    const AttrSpanT = run_cache_mod.AttrSpan;
    const items = attrs.spans.items;
    var wi: usize = 0;
    if (items.len > 0) {
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].end <= start_run) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        wi = lo;
    }
    var wj: usize = wi;
    while (wj < items.len and items[wj].start < end_run) wj += 1;
    const empty: [0]AttrSpanT = .{};
    var stack_storage: [8]AttrSpanT = undefined;
    var heap_storage: ?[]AttrSpanT = null;
    defer if (heap_storage) |hs| alloc.free(hs);
    var spans: []const AttrSpanT = &empty;
    {
        var count: usize = 0;
        for (items[wi..wj]) |*s| {
            if (s.attrs.eql(&attrs.default_attrs)) continue;
            const lo = @max(s.start, start_run);
            if (@min(s.end, end_run) > lo) count += 1;
        }
        if (count > 0) {
            const dst: []AttrSpanT = if (count <= stack_storage.len)
                stack_storage[0..count]
            else blk: {
                heap_storage = try alloc.alloc(AttrSpanT, count);
                break :blk heap_storage.?;
            };
            var n: usize = 0;
            for (items[wi..wj]) |*s| {
                if (s.attrs.eql(&attrs.default_attrs)) continue;
                const lo = @max(s.start, start_run);
                const hi = @min(s.end, end_run);
                if (hi <= lo) continue;
                dst[n] = .{ .start = lo - start_run, .end = hi - start_run, .attrs = &s.attrs };
                n += 1;
            }
            spans = dst[0..n];
        }
    }
    const key = run_cache_mod.KeyRef{
        .text = line[start_run..end_run],
        .default_attrs = &attrs.default_attrs,
        .spans = spans,
        // Direction is a shaping input, not an incidental: RTL runs come back
        // with reversed glyph order and descending clusters.
        .rtl = span_rtl,
    };

    if (cache.get(&key)) |glyphs| {
        // Stored offsets are run-relative; rebase to this call's range. No
        // capacity dance here: the caller's list is already reserved
        // (buildWord sizes per word) and plain append keeps growth doubling
        // instead of forcing an exact-size realloc per cached run.
        for (glyphs) |*g| {
            var abs = cache.unpack(g);
            abs.start += start_run;
            abs.end += start_run;
            try out.append(alloc, abs);
        }
        return;
    }

    const before_len = out.items.len;
    try shapeRun(alloc, adapter, buf, out, line, attrs, start_run, end_run, span_rtl);
    const newly_shaped = out.items[before_len..];
    // Rebase in place to run-relative offsets for cache insertion, then restore.
    if (start_run != 0) {
        try rebaseGlyphs(newly_shaped, -@as(isize, @intCast(start_run)));
        errdefer rebaseGlyphs(newly_shaped, @as(isize, @intCast(start_run))) catch {};
        try cache.insert(&key, newly_shaped);
        try rebaseGlyphs(newly_shaped, @as(isize, @intCast(start_run)));
    } else {
        try cache.insert(&key, newly_shaped);
    }
    cache.enforceBudget();
}

/// Basic shaping without fallback, plus the SansSerif/Monospace repatch for
/// named families (shape.rs:500-584).
pub fn shapeSkip(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    out: *std.ArrayList(ShapeGlyph),
    line: []const u8,
    attrs: *const AttrsList,
    start_run: usize,
    end_run: usize,
) ShapeError!void {
    // Attr-driven selection + weight, matching the advanced path and
    // upstream `shape_skip` (`FontFallbackIter(..., attrs.weight)`).
    const first = attrs.get_span(start_run);
    const query = fontQueryFor(first);
    adapter.setWeight(query.weight);
    const font = adapter.fontFor(query) orelse adapter.primaryFont();
    const glyph_start = out.items.len;
    // Append in place: the old shapeSkipGlyphs round-trip allocated, copied
    // and freed a fresh slice per word on the basic path.
    try shapeSkipAppend(alloc, adapter, out, font, line, attrs, start_run, end_run);

    // If any glyphs are missing and the user specified a font, fall back to a
    // default font (shape.rs:526-583). The generic family is resolved through
    // the adapter (real backends filter to registered faces; the charmap
    // stand-in returns the legacy Sans/Mono repatch ids), so a missing face
    // degrades to "left as .notdef" instead of panicking on an unknown id.
    if (familyIsNamed(first)) {
        var any_missing = false;
        for (out.items[glyph_start..]) |g| {
            if (g.glyph_id == 0) {
                any_missing = true;
                break;
            }
        }
        if (any_missing) {
            const is_mono = adapter.fontMetrics(font).monospaced;
            const fb_query = FontQuery{
                .family_kind = if (is_mono) .monospace else .sans_serif,
                .weight = first.weight.value,
                .stretch = first.stretch.to_number(),
                .style = @backingInt(first.style),
            };
            const fb_font_opt = adapter.repatchFont(fb_query) orelse
                adapter.fallbackFor(fb_query, .latin, 0);
            if (fb_font_opt) |fb_font| {
                const fb_fm = adapter.fontMetrics(fb_font);
                for (out.items[glyph_start..]) |*g| {
                    if (g.glyph_id != 0) continue;
                    const d = decodeOne(line, g.start);
                    const id = adapter.mapGlyph(fb_font, d.cp);
                    if (id != 0) {
                        const ga = attrs.get_span(g.start);
                        g.glyph_id = id;
                        g.font_id = fb_font;
                        g.mono_width = fb_fm.monospace_width;
                        g.ascent = fb_fm.ascent;
                        g.descent = fb_fm.descent;
                        g.x_advance = adapter.advanceEm(fb_font, id) + letterSpacing(ga);
                        g.flags = overrideFakeItalic(ga.cache_key_flags, fb_fm.italic_or_oblique, ga.style);
                    }
                }
            }
        }
    }
}

/// Fake-italic flag override, verbatim from shape.rs:640-650.
pub fn overrideFakeItalic(flags: CacheKeyFlags, font_italic_or_oblique: bool, style: FontStyle) CacheKeyFlags {
    if (!font_italic_or_oblique and (style == .italic or style == .oblique)) {
        return .{ .bits = flags.bits | FLAG_FAKE_ITALIC.bits };
    }
    return flags;
}

// ---------------------------------------------------------------------------
// ShapeGlyph (shape.rs:652-708); layout types are canonical in layout.zig.
// ---------------------------------------------------------------------------

/// A shaped glyph (shape.rs:652-671): the working form shaping produces and
/// edits. Lines and the run cache store the smaller `LineGlyph`.
pub const ShapeGlyph = struct {
    start: usize,
    end: usize,
    x_advance: f32,
    y_advance: f32,
    x_offset: f32,
    y_offset: f32,
    ascent: f32,
    descent: f32,
    mono_width: ?f32 = null,
    font_id: FontId,
    font_weight: Weight,
    glyph_id: u16,
    color_opt: ?Color = null,
    metadata: usize = 0,
    flags: CacheKeyFlags = .{},
    metrics_opt: ?Metrics = null,

    /// The part shared with neighbouring glyphs.
    pub fn style(self: *const ShapeGlyph) ShapeStyle {
        return .{
            .ascent = self.ascent,
            .descent = self.descent,
            .mono_width = self.mono_width,
            .font_id = self.font_id,
            .font_weight = self.font_weight,
            .color_opt = self.color_opt,
            .metadata = self.metadata,
            .flags = self.flags,
            .metrics_opt = self.metrics_opt,
        };
    }

    /// The part of its own, with `style` naming the shared part.
    pub fn pack(self: *const ShapeGlyph, style_index: u32) LineGlyph {
        return .{
            .start = @intCast(self.start),
            .end = @intCast(self.end),
            .x_advance = self.x_advance,
            .y_advance = self.y_advance,
            .x_offset = self.x_offset,
            .y_offset = self.y_offset,
            .style = style_index,
            .glyph_id = self.glyph_id,
        };
    }
};

/// What a run of shaped glyphs has in common (see `ShapeGlyph`).
pub const ShapeStyle = struct {
    ascent: f32,
    descent: f32,
    mono_width: ?f32 = null,
    font_id: FontId,
    font_weight: Weight,
    color_opt: ?Color = null,
    metadata: usize = 0,
    flags: CacheKeyFlags = .{},
    metrics_opt: ?Metrics = null,

    fn fontSize(self: *const ShapeStyle, default: f32) f32 {
        return if (self.metrics_opt) |m| m.font_size else default;
    }

    pub fn eql(a: *const ShapeStyle, b: *const ShapeStyle) bool {
        return std.meta.eql(a.*, b.*);
    }

    /// Index of `value` in `styles`, appended when it is not among the most
    /// recent ones. Only those are searched, so a line with many styles may
    /// store one twice but never costs quadratic time.
    pub fn intern(
        alloc: std.mem.Allocator,
        styles: *std.ArrayList(ShapeStyle),
        value: *const ShapeStyle,
    ) std.mem.Allocator.Error!u32 {
        const window = 16;
        var i = styles.items.len;
        const stop = i -| window;
        while (i > stop) {
            i -= 1;
            if (styles.items[i].eql(value)) return @intCast(i);
        }
        try styles.append(alloc, value.*);
        return @intCast(styles.items.len - 1);
    }
};

/// A shaped glyph as stored: a `ShapeGlyph` with its shared fields replaced by
/// an index into the styles stored beside it (`ShapeLine.styles`).
pub const LineGlyph = struct {
    start: u32,
    end: u32,
    x_advance: f32,
    y_advance: f32,
    x_offset: f32,
    y_offset: f32,
    style: u32,
    glyph_id: u16,

    /// Width in pixels (shape.rs:703-707).
    pub fn width(self: *const LineGlyph, sizer: Sizer) f32 {
        const size = if (sizer.overrides.len > 0)
            sizer.overrides[self.style].fontSize(sizer.font_size)
        else
            sizer.font_size;
        return size * self.x_advance;
    }

    /// The working form, given this glyph's style.
    pub fn unpack(self: *const LineGlyph, style: *const ShapeStyle) ShapeGlyph {
        return .{
            .start = self.start,
            .end = self.end,
            .x_advance = self.x_advance,
            .y_advance = self.y_advance,
            .x_offset = self.x_offset,
            .y_offset = self.y_offset,
            .ascent = style.ascent,
            .descent = style.descent,
            .mono_width = style.mono_width,
            .font_id = style.font_id,
            .font_weight = style.font_weight,
            .glyph_id = self.glyph_id,
            .color_opt = style.color_opt,
            .metadata = style.metadata,
            .flags = style.flags,
            .metrics_opt = style.metrics_opt,
        };
    }
};

/// Font size for measuring stored glyphs. `overrides` is the line's style list
/// when any of its styles sets its own size, and empty otherwise.
pub const Sizer = struct {
    font_size: f32,
    overrides: []const ShapeStyle = &.{},
};

// LayoutGlyph, LayoutLine, DecorationSpan, Wrap, Align, Ellipsize,
// EllipsizeHeightLimit, and Hinting are canonical in `layout.zig` and
// re-exported at the top of this file.

pub fn freeLayoutLines(alloc: std.mem.Allocator, lines: []LayoutLine) void {
    for (lines) |*l| l.deinit();
    alloc.free(lines);
}

/// Underline/strikeout metrics with cosmic-text fallbacks, verbatim from
/// shape.rs:710-731: underline offset `-0.125`, thickness `1/14`; strikeout
/// offset `0.3`, thickness `1/14`; all-zero when `upem == 0`.
pub const DecorationMetricsResult = struct {
    underline: DecorationMetrics,
    strikethrough: DecorationMetrics,
    ascent: f32,
};

pub const DecoSpec = struct {
    offset: f32,
    thickness: f32,
};

pub fn decorationMetrics(
    underline_opt: ?DecoSpec,
    strikeout_opt: ?DecoSpec,
    units_per_em: f32,
    ascent_units: f32,
) DecorationMetricsResult {
    if (units_per_em == 0.0) {
        return .{ .underline = .{}, .strikethrough = .{}, .ascent = 0.0 };
    }
    return .{
        .underline = .{
            .offset = if (underline_opt) |d| d.offset / units_per_em else -0.125,
            .thickness = if (underline_opt) |d| d.thickness / units_per_em else 1.0 / 14.0,
        },
        .strikethrough = .{
            .offset = if (strikeout_opt) |d| d.offset / units_per_em else 0.3,
            .thickness = if (strikeout_opt) |d| d.thickness / units_per_em else 1.0 / 14.0,
        },
        .ascent = ascent_units / units_per_em,
    };
}

// ---------------------------------------------------------------------------
// Ellipsis span sentinel (shape.rs:733-773)
// ---------------------------------------------------------------------------

/// Span index marking the ellipsis range in `VlRange` (shape.rs:734).
pub const ELLIPSIS_SPAN: usize = std.math.maxInt(usize);

/// Shape the ellipsis (`U+2026`, falling back to `...` when unshapable) onto
/// the end of `out`, verbatim from shape.rs:736-773.
pub fn shapeEllipsis(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    buf: *ShapeBuffer,
    out: *std.ArrayList(ShapeGlyph),
    default_attrs: *const attrs_mod.AttrsOwned,
    shaping: Shaping,
    span_rtl: bool,
) ShapeError!void {
    const level: Level = if (span_rtl) LEVEL_RTL else LEVEL_LTR;
    // `AttrsList::new(attrs)` (shape.rs:742): fresh defaults, no spans.
    const owned = try default_attrs.clone_with(alloc);
    var single = attrs_mod.AttrsList.init_owned(alloc, owned);
    defer single.deinit();
    const before = out.items.len;
    try shapeWord(alloc, adapter, buf, out, "\u{2026}", &single, 0, 3, level, shaping);
    for (out.items[before..]) |g| {
        if (g.glyph_id != 0) return;
    }
    // Fall back to three ASCII periods (shape.rs:760-771).
    out.shrinkRetainingCapacity(before);
    try shapeWord(alloc, adapter, buf, out, "...", &single, 0, 3, level, shaping);
}

// ---------------------------------------------------------------------------
// ShapeWord (shape.rs:775-912)
// ---------------------------------------------------------------------------

/// A shaped word for word wrapping (shape.rs:775-780).
pub const ShapeWord = struct {
    blank: bool = true,
    /// This word's part of `ShapeLine.glyphs`.
    glyphs: []LineGlyph = &.{},

    /// Width in pixels via `LineGlyph.width` (shape.rs:904-911).
    pub fn width(self: *const ShapeWord, sizer: Sizer) f32 {
        var w: f32 = 0;
        for (self.glyphs) |*g| w += g.width(sizer);
        return w;
    }
};

/// Fast-path predicate, verbatim from shape.rs:844-854: simple ASCII with no
/// control characters except `\t`, plus attrs-compatibility across the range.
pub fn isSimpleAsciiWord(line: []const u8, word_range_start: usize, word_range_end: usize, attrs: *const AttrsList) bool {
    const word = line[word_range_start..word_range_end];
    if (word.len == 0) return false;
    for (word) |b| {
        if (b >= 0x80) return false;
        if (b < 0x20 or b == 0x7F) {
            if (b != '\t') return false;
        }
    }
    if (attrs.spans.items.len == 0) return true;
    const attrs_start = attrs.get_span(word_range_start);
    for (attrs.spans.items) |*s| {
        if (word_range_end <= s.start or s.end <= word_range_start) continue;
        if (!attrsCompatible(attrs_start, &s.attrs)) return false;
    }
    // Upstream `ae81b6e`: any uncovered gap falls back to `default_attrs`,
    // which must also be compatible with `attrs_start`.
    if (attrs.hasGap(word_range_start, word_range_end) and
        !attrsCompatible(attrs_start, &attrs.default_attrs))
    {
        return false;
    }
    return true;
}

/// Shape a word onto the end of `out` (shape.rs:821-902): fast path issues one run;
/// the slow path walks graphemes and splits on incompatible attrs.
pub fn shapeWord(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    buf: *ShapeBuffer,
    out: *std.ArrayList(ShapeGlyph),
    line: []const u8,
    attrs: *const AttrsList,
    word_start: usize,
    word_end: usize,
    level: Level,
    shaping: Shaping,
) ShapeError!void {
    const span_rtl = levelIsRtl(level);

    if (attrs.spans.items.len == 0 or isSimpleAsciiWord(line, word_start, word_end, attrs)) {
        try shaping.run(alloc, adapter, buf, out, line, attrs, word_start, word_end, span_rtl);
    } else {
        // Complex text path (shape.rs:865-898).
        var start_run = word_start;
        var cur: *const attrs_mod.AttrsOwned = &attrs.default_attrs;
        var cursor = GraphemeCursor{ .text = line, .pos = word_start, .end = word_end };
        while (cursor.next()) |abs_egc| {
            const egc_attrs = attrs.get_span(abs_egc);
            if (!attrsCompatible(cur, egc_attrs)) {
                try shaping.run(alloc, adapter, buf, out, line, attrs, start_run, abs_egc, span_rtl);
                start_run = abs_egc;
                cur = egc_attrs;
            }
        }
        if (start_run < word_end) {
            try shaping.run(alloc, adapter, buf, out, line, attrs, start_run, word_end, span_rtl);
        }
    }
}

// ---------------------------------------------------------------------------
// ShapeSpan (shape.rs:914-1212)
// ---------------------------------------------------------------------------

pub const DecoRange = struct {
    start: usize,
    end: usize,
    data: GlyphDecorationData,
};

/// A shaped span for bidirectional processing (shape.rs:914-923, `#511`).
pub const ShapeSpan = struct {
    level: Level = LEVEL_LTR,
    words: []ShapeWord = &.{},
    /// Byte range within the parent line covered by this span; used to resolve
    /// decoration ranges at layout time without reshaping (`#511`).
    byte_range: GlyphRange = .{ .start = 0, .end = 0 },

    pub fn deinitChildren(self: *ShapeSpan, alloc: std.mem.Allocator) void {
        if (self.words.len > 0) alloc.free(self.words);
        self.words = &.{};
    }

    /// Resolve decoration ranges for this span into `out`, returning the slice
    /// range appended to `out` (upstream `ShapeSpan::decorations_into`, `#511`).
    pub fn decorationsInto(
        self: *const ShapeSpan,
        alloc: std.mem.Allocator,
        adapter: ShapeAdapter,
        styles: []const ShapeStyle,
        attrs: *const AttrsList,
        out: *std.ArrayList(DecoRange),
    ) ShapeError!GlyphRange {
        const start_idx = out.items.len;
        const span_start = self.byte_range.start;
        const span_end = self.byte_range.end;
        if (span_start >= span_end) return .{ .start = start_idx, .end = start_idx };

        var any_decoration = attrs.default_attrs.text_decoration.has_decoration();
        if (!any_decoration) {
            for (attrs.spans.items) |*s| {
                const st = @max(s.start, span_start);
                const en = @min(s.end, span_end);
                if (st < en and s.attrs.text_decoration.has_decoration()) {
                    any_decoration = true;
                    break;
                }
            }
        }
        if (!any_decoration) return .{ .start = start_idx, .end = start_idx };

        // Primary font metrics from the first shaped glyph (Pango convention).
        var primary: ?ShapingFontMetrics = null;
        for (self.words) |*w| {
            if (w.glyphs.len > 0) {
                primary = adapter.fontMetrics(styles[w.glyphs[0].style].font_id);
                break;
            }
        }
        const pm = primary orelse return .{ .start = start_idx, .end = start_idx };
        const deco = decorationMetrics(
            pm.underline,
            pm.strikethrough,
            pm.units_per_em,
            pm.ascent_units,
        );
        const ul = deco.underline;
        const st_m = deco.strikethrough;
        const deco_ascent = if (pm.units_per_em > 0) deco.ascent else pm.ascent;
        var covered_end = span_start;
        for (attrs.spans.items) |*s| {
            const st = @max(s.start, span_start);
            const en = @min(s.end, span_end);
            if (st >= en) continue;
            if (covered_end < st and attrs.default_attrs.text_decoration.has_decoration()) {
                try out.append(alloc, .{ .start = covered_end, .end = st, .data = .{
                    .text_decoration = attrs.default_attrs.text_decoration,
                    .underline_metrics = ul,
                    .strikethrough_metrics = st_m,
                    .ascent = deco_ascent,
                } });
            }
            covered_end = en;
            if (s.attrs.text_decoration.has_decoration()) {
                try out.append(alloc, .{ .start = st, .end = en, .data = .{
                    .text_decoration = s.attrs.text_decoration,
                    .underline_metrics = ul,
                    .strikethrough_metrics = st_m,
                    .ascent = deco_ascent,
                } });
            }
        }
        if (covered_end < span_end and attrs.default_attrs.text_decoration.has_decoration()) {
            try out.append(alloc, .{ .start = covered_end, .end = span_end, .data = .{
                .text_decoration = attrs.default_attrs.text_decoration,
                .underline_metrics = ul,
                .strikethrough_metrics = st_m,
                .ascent = deco_ascent,
            } });
        }
        return .{ .start = start_idx, .end = out.items.len };
    }
};

/// One word split of a span: byte range plus the blank flag. Blank words are
/// always exactly one character (shape.rs:1087-1103).
pub const WordSplit = struct {
    start: usize,
    end: usize,
    blank: bool,
};

/// Punct-ligature probe, verbatim from shape.rs:995-1060: only ASCII
/// punctuation pairs are probed; a pair that shapes to fewer glyphs than
/// characters (or to substituted same-count glyphs) must not be split.
/// Returns `true` when the break must be skipped (keep the pair together).
pub fn probeKeepsPair(adapter: ShapeAdapter, font: FontId, c1: u21, c2: u21) bool {
    if (!isAsciiPunct(c1) or !isAsciiPunct(c2)) return false;
    const probe = adapter.probePair(font, c1, c2);
    // Fewer glyphs than chars: definitely a ligature (shape.rs:1033-1035).
    if (probe.count < 2) return true;
    // Same count but substituted ids: contextual alternate (shape.rs:1037-1056).
    if (probe.count == 2) {
        if (probe.shaped_ids[0] != probe.charmap_ids[0] or
            probe.shaped_ids[1] != probe.charmap_ids[1]) return true;
    }
    return false;
}

/// Split a span into words, verbatim from shape.rs:993-1105: iterate
/// UAX#14 line-break opportunities (via `unicode.zig`), probe punct pairs,
/// peel trailing blanks into per-character blank words. `span_abs_start` is
/// the span's start in `line`. Spans never contain hard breaks — those split
/// paragraphs upstream — so mandatory breaks only occur at eot.
pub fn splitSpanWords(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    font: FontId,
    span: []const u8,
    span_abs_start: usize,
    attrs: *const AttrsList,
) ShapeError![]WordSplit {
    var words: std.ArrayList(WordSplit) = .empty;
    errdefer words.deinit(alloc);

    // `BreakOpportunity.offset` is the byte index before which the break
    // sits, i.e. exactly the `end_lb` boundary used below; eot surfaces as
    // the trailing `span.len` mandatory break.
    var start_word: usize = 0;
    var it = unicode.lineBreakOpportunities(span);
    while (it.next()) |opportunity| {
        const end_lb = opportunity.offset;
        // Punct-ligature probe (shape.rs:995-1060).
        if (end_lb > 0 and end_lb < span.len) {
            const pre = decodeOneRev(span, end_lb);
            const post = decodeOne(span, end_lb).cp;
            if (isAsciiPunct(pre) and isAsciiPunct(post)) {
                // Probe with the font that actually renders this position:
                // upstream resolves `attrs_list.get_span(start_idx + end_lb)`
                // through `get_font_matches` before shaping the probe text,
                // while this port probed with the span primary and dropped
                // `attrs`. Probing the primary split pairs like `|>` whenever
                // the primary face lacked the contextual alternate the span's
                // own family carries (e.g. Inter's `|>` calt behind a Fira
                // Mono primary).
                const probe_attrs = attrs.get_span(span_abs_start + end_lb);
                const probe_font = adapter.fontFor(fontQueryFor(probe_attrs)) orelse font;
                if (probeKeepsPair(adapter, probe_font, pre, post)) continue;
            }
        }
        // Peel trailing blanks (shape.rs:1062-1073).
        var start_lb = end_lb;
        {
            var ri = end_lb;
            while (ri > start_word) {
                const d = decodeOneRevLen(span, ri);
                const is_ws = unicode.isWhitespace(d.cp);
                if (!is_ws) break;
                start_lb = ri - d.len;
                ri -= d.len;
            }
        }
        if (start_word < start_lb) {
            try words.append(alloc, .{
                .start = span_abs_start + start_word,
                .end = span_abs_start + start_lb,
                .blank = false,
            });
        }
        if (start_lb < end_lb) {
            var ci = start_lb;
            while (ci < end_lb) {
                const d = decodeOne(span, ci);
                try words.append(alloc, .{
                    .start = span_abs_start + ci,
                    .end = span_abs_start + ci + d.len,
                    .blank = true,
                });
                ci += d.len;
            }
        }
        start_word = end_lb;
    }
    return words.toOwnedSlice(alloc);
}

fn decodeOneRev(text: []const u8, end: usize) u21 {
    return decodeOneRevLen(text, end).cp;
}

fn decodeOneRevLen(text: []const u8, end: usize) Decoded {
    var s = end -| 1;
    // Walk back over continuation bytes (max 3).
    var n: usize = 0;
    while (s > 0 and n < 3 and (text[s] >> 6 == 0b10)) : (n += 1) {
        s -= 1;
    }
    const d = decodeOne(text, s);
    if (s + d.len != end) return .{ .cp = text[end - 1], .len = 1 };
    return d;
}

/// RTL reversals, verbatim from shape.rs:1107-1117: glyphs reverse in RTL
/// lines; words reverse when the span direction mismatches the line.
pub fn applySpanReversals(words: []ShapeWord, line_rtl: bool, span_rtl: bool) void {
    if (line_rtl) {
        for (words) |*w| std.mem.reverse(LineGlyph, w.glyphs);
    }
    if (line_rtl != span_rtl) {
        std.mem.reverse(ShapeWord, words);
    }
}

/// Append `out`'s glyphs to the line being built and empty it.
fn packWord(sa: std.mem.Allocator, buf: *ShapeBuffer) ShapeError!usize {
    const word = buf.word_glyphs.items;
    try buf.line_glyphs.ensureUnusedCapacity(sa, word.len);
    var style: ShapeStyle = undefined;
    var index: u32 = 0;
    for (word, 0..) |*g, i| {
        const next = g.style();
        if (i == 0 or !style.eql(&next)) {
            index = try ShapeStyle.intern(sa, &buf.line_styles, &next);
            style = next;
        }
        buf.line_glyphs.appendAssumeCapacity(g.pack(index));
    }
    buf.word_glyphs.clearRetainingCapacity();
    return word.len;
}

/// Build a span's words (shape.rs:963-1212), packing their glyphs onto
/// `buf.line_glyphs`. Only the length of each word's `glyphs` is set:
/// `ShapeLine.build` points them at the finished line.
fn buildSpan(
    alloc: std.mem.Allocator,
    adapter: ShapeAdapter,
    buf: *ShapeBuffer,
    line: []const u8,
    attrs: *const AttrsList,
    span_start: usize,
    span_end: usize,
    level: Level,
    shaping: Shaping,
) ShapeError!ShapeSpan {
    const span = line[span_start..span_end];
    const font = adapter.primaryFont();
    const splits = try splitSpanWords(alloc, adapter, font, span, span_start, attrs);
    defer alloc.free(splits);

    const sa = buf.scratchAlloc(alloc);
    const words = try alloc.alloc(ShapeWord, splits.len);
    errdefer alloc.free(words);
    for (splits, words) |sp, *word| {
        try shapeWord(sa, adapter, buf, &buf.word_glyphs, line, attrs, sp.start, sp.end, level, shaping);
        word.* = .{ .blank = sp.blank, .glyphs = undefined };
        word.glyphs.len = try packWord(sa, buf);
    }

    return .{
        .level = level,
        .words = words,
        .byte_range = .{ .start = span_start, .end = span_end },
    };
}

// ---------------------------------------------------------------------------
// ShapeLine::build + adjust_levels (shape.rs:1215-1530)
// ---------------------------------------------------------------------------

/// Base level for a line: forced direction wins, else the UAX#9 P2/P3
/// first-strong paragraph level from `unicode.zig` (shape.rs:1369-1376).
pub fn baseLevelForText(text: []const u8, direction: Direction) bool {
    const base: unicode.BaseDirection = switch (direction) {
        .auto => .auto,
        .left_to_right => .ltr,
        .right_to_left => .rtl,
    };
    return unicode.levelIsRtl(unicode.paragraphLevel(text, base));
}

pub const LevelRun = struct {
    start: usize,
    end: usize,
    level: Level,
};

/// Per-byte levels + classes for a line under a paragraph base level.
pub const LevelData = struct {
    levels: []Level,
    classes: []BidiClass,

    pub fn deinit(self: *LevelData, alloc: std.mem.Allocator) void {
        alloc.free(self.levels);
        alloc.free(self.classes);
    }
};

/// Resolve per-byte BiDi levels with `unicode.baseLevels` (UAX#9 X1-X8,
/// I1/I2, and L1) and pair them with per-byte `BidiClass` values for the
/// `adjustLevelsL1` consumers. `baseLevels` already applies L1, so the
/// `adjustLevelsL1` pass in `ShapeLine.build` is idempotent.
pub fn computeLevels(alloc: std.mem.Allocator, text: []const u8, para_rtl: bool) ShapeError!LevelData {
    const levels = try unicode.baseLevels(alloc, text, if (para_rtl) .rtl else .ltr);
    errdefer alloc.free(levels);
    const classes = try alloc.alloc(BidiClass, text.len);
    errdefer alloc.free(classes);
    var i: usize = 0;
    while (i < text.len) {
        const d = decodeOne(text, i);
        const cls = unicode.bidiClass(d.cp);
        var j: usize = 0;
        while (j < d.len) : (j += 1) {
            classes[i + j] = cls;
        }
        i += d.len;
    }
    return .{ .levels = levels, .classes = classes };
}

/// UAX#9 L1 whitespace reset, verbatim from `adjust_levels`
/// (shape.rs:1480-1530): trailing whitespace/isolates (and B/S runs) reset to
/// the paragraph level.
pub fn adjustLevelsL1(levels: []Level, classes: []const BidiClass, text: []const u8, para: Level) void {
    var reset_from: ?usize = 0;
    var reset_to: ?usize = null;
    var i: usize = 0;
    while (i < text.len) {
        const d = decodeOne(text, i);
        switch (classes[i]) {
            .lre, .rle, .lro, .rlo, .pdf, .bn => {},
            .b, .s => {
                if (reset_to) |to| {
                    // Defensive flush (upstream asserts this is unreachable).
                    if (reset_from) |from| {
                        if (from < to and to <= levels.len) {
                            for (levels[from..to]) |*l| l.* = para;
                        }
                    }
                    reset_from = null;
                    reset_to = null;
                }
                reset_to = i + d.len;
                if (reset_from == null) reset_from = i;
            },
            .ws, .fsi, .lri, .rli, .pdi => {
                if (reset_from == null) reset_from = i;
            },
            else => {
                reset_from = null;
            },
        }
        if (reset_from) |from| {
            if (reset_to) |to| {
                if (from <= to and to <= levels.len) {
                    for (levels[from..to]) |*l| l.* = para;
                }
                reset_from = null;
                reset_to = null;
            }
        }
        i += d.len;
    }
    if (reset_from) |from| {
        if (from <= levels.len) {
            for (levels[from..]) |*l| l.* = para;
        }
    }
}

/// Consecutive equal-level runs (shape.rs:1384-1423).
pub fn levelRuns(alloc: std.mem.Allocator, levels: []const Level, start: usize, end: usize) ShapeError![]LevelRun {
    var runs: std.ArrayList(LevelRun) = .empty;
    errdefer runs.deinit(alloc);
    if (start >= end) return runs.toOwnedSlice(alloc);
    var rs = start;
    var rlvl = levels[start];
    var i = start + 1;
    while (i < end) : (i += 1) {
        if (levels[i] != rlvl) {
            try runs.append(alloc, .{ .start = rs, .end = i, .level = rlvl });
            rs = i;
            rlvl = levels[i];
        }
    }
    try runs.append(alloc, .{ .start = rs, .end = end, .level = rlvl });
    return runs.toOwnedSlice(alloc);
}

/// A shaped line / paragraph (shape.rs:1215-1222).
pub const ShapeLine = struct {
    rtl: bool = false,
    spans: []ShapeSpan = &.{},
    metrics_opt: ?Metrics = null,
    ellipsis_span: ?ShapeSpan = null,
    /// Every glyph of the line, the ellipsis last. `ShapeWord.glyphs` are
    /// slices of this.
    glyphs: []LineGlyph = &.{},
    /// What `LineGlyph.style` indexes.
    styles: []ShapeStyle = &.{},

    /// For measuring this line's glyphs at `font_size`.
    pub fn sizer(self: *const ShapeLine, font_size: f32) Sizer {
        for (self.styles) |*s| {
            if (s.metrics_opt != null) return .{ .font_size = font_size, .overrides = self.styles };
        }
        return .{ .font_size = font_size };
    }

    pub fn deinit(self: *ShapeLine, alloc: std.mem.Allocator) void {
        for (self.spans) |*s| s.deinitChildren(alloc);
        if (self.spans.len > 0) alloc.free(self.spans);
        self.spans = &.{};
        if (self.ellipsis_span) |*e| {
            e.deinitChildren(alloc);
            self.ellipsis_span = null;
        }
        alloc.free(self.glyphs);
        self.glyphs = &.{};
        alloc.free(self.styles);
        self.styles = &.{};
    }

    /// Shape a line into spans (shape.rs:1348-1477): base direction, L1 level
    /// adjustment, level-run spans, tab floor stops, ellipsis pre-shaping.
    pub fn build(
        self: *ShapeLine,
        alloc: std.mem.Allocator,
        adapter: ShapeAdapter,
        buf: *ShapeBuffer,
        line: []const u8,
        attrs: *const AttrsList,
        shaping: Shaping,
        tab_width: u16,
        direction: Direction,
    ) ShapeError!void {
        self.deinit(alloc);
        if (line.len > std.math.maxInt(u32)) return error.LineTooLong;
        const sa = buf.scratchAlloc(alloc);
        buf.word_glyphs.clearRetainingCapacity();
        buf.line_glyphs.clearRetainingCapacity();
        buf.line_styles.clearRetainingCapacity();
        defer if (buf.line_glyphs.capacity * @sizeOf(LineGlyph) > ShapeBuffer.retained_line_bytes) {
            buf.line_glyphs.clearAndFree(sa);
        };

        const pure_ascii = blk: {
            for (line) |b| {
                if (b >= 0x80) break :blk false;
            }
            break :blk true;
        };
        const rtl = if (pure_ascii) (direction == .right_to_left) else baseLevelForText(line, direction);

        var spans: std.ArrayList(ShapeSpan) = .empty;
        errdefer {
            for (spans.items) |*s| s.deinitChildren(alloc);
            spans.deinit(alloc);
        }
        if (line.len > 0) {
            if (pure_ascii and !rtl) {
                // Pure-ASCII LTR fast path: single level-0 span, zero BiDi heap allocations.
                const span = try buildSpan(alloc, adapter, buf, line, attrs, 0, line.len, LEVEL_LTR, shaping);
                errdefer alloc.free(span.words);
                try spans.ensureTotalCapacityPrecise(alloc, 1);
                spans.appendAssumeCapacity(span);
            } else {
                var ld = try computeLevels(alloc, line, rtl);
                defer ld.deinit(alloc);
                adjustLevelsL1(ld.levels, ld.classes, line, if (rtl) LEVEL_RTL else LEVEL_LTR);
                const runs = try levelRuns(alloc, ld.levels, 0, line.len);
                defer alloc.free(runs);
                try spans.ensureTotalCapacityPrecise(alloc, runs.len);
                for (runs) |r| {
                    const span = try buildSpan(alloc, adapter, buf, line, attrs, r.start, r.end, r.level, shaping);
                    spans.appendAssumeCapacity(span);
                }
            }
        }

        // Ellipsis pre-shaping (shape.rs:1445-1473). Uses the first span's
        // attrs when spans exist even if ellipsizing at the end.
        const ea: *const attrs_mod.AttrsOwned = if (attrs.spans.items.len == 0) &attrs.default_attrs else attrs.get_span(0);
        try shapeEllipsis(sa, adapter, buf, &buf.word_glyphs, ea, shaping, rtl);
        const ellipsis_len = try packWord(sa, buf);
        const ewords = try alloc.alloc(ShapeWord, 1);
        errdefer alloc.free(ewords);

        // Exact copies: the allocator would keep the slack of a shrunk list.
        const glyphs = try alloc.dupe(LineGlyph, buf.line_glyphs.items);
        errdefer alloc.free(glyphs);
        const styles = try alloc.dupe(ShapeStyle, buf.line_styles.items);
        errdefer alloc.free(styles);
        self.spans = try spans.toOwnedSlice(alloc);
        self.glyphs = glyphs;
        self.styles = styles;

        var used: usize = 0;
        for (self.spans) |*span| {
            for (span.words) |*word| {
                const len = word.glyphs.len;
                word.glyphs = glyphs[used..][0..len];
                used += len;
            }
            applySpanReversals(span.words, rtl, levelIsRtl(span.level));
        }
        const ellipsis = glyphs[used..];
        std.debug.assert(ellipsis.len == ellipsis_len);
        if (rtl) std.mem.reverse(LineGlyph, ellipsis);
        ewords[0] = .{ .blank = false, .glyphs = ellipsis };
        // Placeholder level; the real level is set on the VlRange at layout
        // time (shape.rs:1461-1467).
        self.ellipsis_span = .{
            .level = if (rtl) LEVEL_RTL else LEVEL_LTR,
            .words = ewords,
            .byte_range = .{ .start = 0, .end = 0 },
        };

        // Tabs: floor to the next tab stop (shape.rs:1425-1439).
        var x: f32 = 0;
        for (self.spans) |*span| {
            for (span.words) |*word| {
                for (word.glyphs) |*glyph| {
                    const is_tab = line.len >= glyph.end and
                        glyph.end - glyph.start == 1 and
                        line[glyph.start] == '\t';
                    if (is_tab) {
                        const tab_adv = @as(f32, @floatFromInt(tab_width)) * glyph.x_advance;
                        if (tab_adv > 0) {
                            const stop = (@floor(x / tab_adv) + 1.0) * tab_adv;
                            glyph.x_advance = stop - x;
                        }
                    }
                    x += glyph.x_advance;
                }
            }
        }

        self.rtl = rtl;
        self.metrics_opt = if (attrs.default_attrs.metrics_opt) |m| m.to_metrics() else null;
    }

    /// Resolve layout-time decorations for every span into `buf`'s reusable
    /// scratch storage (upstream `ShapeLine::fill_span_decorations`, `#511`).
    pub fn fillSpanDecorations(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        adapter: ShapeAdapter,
        attrs: *const AttrsList,
        buf: *ShapeBuffer,
    ) ShapeError!void {
        const sa = buf.scratchAlloc(alloc);
        buf.span_decoration_data.clearRetainingCapacity();
        buf.span_decoration_offsets.clearRetainingCapacity();
        try buf.span_decoration_offsets.ensureTotalCapacity(sa, self.spans.len);
        for (self.spans) |*span| {
            const range = try span.decorationsInto(sa, adapter, self.styles, attrs, &buf.span_decoration_data);
            buf.span_decoration_offsets.appendAssumeCapacity(range);
        }
    }

    /// Words for a span index, honouring the ellipsis sentinel
    /// (shape.rs:2106-2117).
    pub fn getSpanWords(self: *const ShapeLine, span_index: usize) ShapeError![]ShapeWord {
        if (span_index == ELLIPSIS_SPAN) {
            if (self.ellipsis_span) |*e| return e.words;
            return error.EllipsisNotShaped;
        }
        return self.spans[span_index].words;
    }

    /// Width of the ellipsis at `font_size` (shape.rs:2186-2191).
    pub fn ellipsisW(self: *const ShapeLine, font_size: f32) f32 {
        if (self.ellipsis_span) |*e| {
            var w: f32 = 0;
            const sizer_ = self.sizer(font_size);
            for (e.words) |*word| w += word.width(sizer_);
            return w;
        }
        return 0;
    }

    /// Ellipsis `VlRange` at a BiDi level (shape.rs:2193-2201).
    pub fn ellipsisVlRange(level: Level) VlRange {
        return .{
            .span = ELLIPSIS_SPAN,
            .start = .{ .word = 0, .glyph = 0 },
            .end = .{ .word = 1, .glyph = 0 },
            .level = level,
        };
    }

    /// Ellipsis BiDi level from adjacent ranges, UAX#9 N1/N2 for neutrals
    /// (shape.rs:2203-2222).
    pub fn ellipsisLevelBetween(self: *const ShapeLine, before: ?*const VlRange, after: ?*const VlRange) Level {
        if (before) |a| {
            if (after) |b| {
                if (a.level == b.level) return a.level;
            } else {
                return a.level;
            }
        } else if (after) |b| {
            return b.level;
        }
        return if (self.rtl) LEVEL_RTL else LEVEL_LTR;
    }

    /// Max glyph end across non-ellipsis spans (shape.rs:2174-2184).
    pub fn maxByteOffset(self: *const ShapeLine) usize {
        var max: usize = 0;
        for (self.spans) |*span| {
            for (span.words) |*word| {
                for (word.glyphs) |*g| max = @max(max, g.end);
            }
        }
        return max;
    }

    fn byteRangeOfVlRange(self: *const ShapeLine, r: *const VlRange) ShapeError!?[2]usize {
        std.debug.assert(r.span != ELLIPSIS_SPAN);
        const words = try self.getSpanWords(r.span);
        var min_byte: usize = std.math.maxInt(usize);
        var max_byte: usize = 0;
        const end_word = r.end.word + @as(usize, if (r.end.glyph != 0) 1 else 0);
        var i = r.start.word;
        while (i < end_word and i < words.len) : (i += 1) {
            const word = &words[i];
            const a = if (i == r.start.word) r.start.glyph else 0;
            const b = if (i == r.end.word) r.end.glyph else word.glyphs.len;
            const lo = @min(a, word.glyphs.len);
            const hi = @min(b, word.glyphs.len);
            if (hi < lo) continue;
            for (word.glyphs[lo..hi]) |*g| {
                min_byte = @min(min_byte, g.start);
                max_byte = @max(max_byte, g.end);
            }
        }
        if (min_byte <= max_byte) return .{ min_byte, max_byte };
        return null;
    }

    /// Byte range replaced by the ellipsis (shape.rs:2144-2172).
    pub fn computeElidedByteRange(self: *const ShapeLine, vl: *const VisualLine, line_len: usize) ShapeError!?[2]usize {
        if (!vl.ellipsized) return null;
        var ellipsis_idx: ?usize = null;
        for (vl.ranges.items, 0..) |*r, i| {
            if (r.span == ELLIPSIS_SPAN) {
                ellipsis_idx = i;
                break;
            }
        }
        const ei = ellipsis_idx orelse return null;
        var before_end: usize = 0;
        var i: usize = ei;
        while (i > 0) {
            i -= 1;
            if (try self.byteRangeOfVlRange(&vl.ranges.items[i])) |br| {
                before_end = br[1];
                break;
            }
        }
        var after_start: usize = line_len;
        var j: usize = ei + 1;
        while (j < vl.ranges.items.len) : (j += 1) {
            if (try self.byteRangeOfVlRange(&vl.ranges.items[j])) |br| {
                after_start = br[0];
                break;
            }
        }
        return .{ before_end, after_start };
    }

    /// L2 visual reordering, verbatim from shape.rs:1532-1587. Each `VlRange`
    /// is its own element so reversal reorders even same-level neighbours.
    pub fn reorder(self: *const ShapeLine, alloc: std.mem.Allocator, ranges: []const VlRange) ShapeError![]Range {
        _ = self;
        const count = ranges.len;
        if (count == 0) return &.{};
        var elements: std.ArrayList(Range) = .empty;
        defer elements.deinit(alloc);
        for (0..count) |i| try elements.append(alloc, .{ .start = i, .end = i + 1 });

        var min_level = ranges[0].level;
        var max_level = ranges[0].level;
        for (ranges[1..]) |r| {
            min_level = @min(min_level, r.level);
            max_level = @max(max_level, r.level);
        }
        // Stop at the lowest odd level (shape.rs:1555-1556).
        if (min_level % 2 == 0) {
            if (min_level == std.math.maxInt(Level)) return error.LevelOverflow;
            min_level += 1;
        }
        while (max_level >= min_level) {
            var seq_start: usize = 0;
            while (seq_start < count) {
                if (ranges[elements.items[seq_start].start].level < max_level) {
                    seq_start += 1;
                    continue;
                }
                var seq_end = seq_start + 1;
                while (seq_end < count) {
                    if (ranges[elements.items[seq_end].start].level < max_level) break;
                    seq_end += 1;
                }
                std.mem.reverse(Range, elements.items[seq_start..seq_end]);
                seq_start = seq_end;
            }
            if (max_level == 0) break;
            max_level -= 1;
        }
        return elements.toOwnedSlice(alloc);
    }

    pub fn layout(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        font_size: f32,
        width_opt: ?f32,
        wrap: Wrap,
        align_opt: ?Align,
        match_mono_width: ?f32,
        hinting: Hinting,
    ) ShapeError![]LayoutLine {
        var buf = ShapeBuffer.init();
        defer buf.deinit(alloc);
        var out: std.ArrayList(LayoutLine) = .empty;
        defer out.deinit(alloc);
        try self.layoutToBuffer(alloc, &buf, font_size, width_opt, wrap, .{ .none = {} }, align_opt, &out, match_mono_width, hinting);
        return out.toOwnedSlice(alloc);
    }

    fn getGlyphStartEnd(
        word_len: usize,
        start: SpanWordGlyphPos,
        span_index: usize,
        word_idx: usize,
        congruent: bool,
    ) [2]usize {
        // Verbatim from shape.rs:1614-1631 (`direction` is unused upstream).
        if (span_index != start.span or word_idx != start.word) {
            return .{ 0, word_len };
        }
        if (congruent) return .{ start.glyph, word_len };
        return .{ 0, start.glyph };
    }

    fn fitGlyphs(
        word: *const ShapeWord,
        sizer_: Sizer,
        start: SpanWordGlyphPos,
        span_index: usize,
        word_idx: usize,
        congruent: bool,
        used: f32,
        available: f32,
        forward: bool,
    ) FitResult {
        // Verbatim from shape.rs:1633-1672.
        var w: f32 = 0;
        const se = getGlyphStartEnd(word.glyphs.len, start, span_index, word_idx, congruent);
        if (forward) {
            var glyph_end = se[0];
            var gi = se[0];
            while (gi < se[1]) : (gi += 1) {
                const g_w = word.glyphs[gi].width(sizer_);
                if (used + w + g_w > available) break;
                w += g_w;
                glyph_end = gi + 1;
            }
            return .{ .end = glyph_end, .w = w };
        } else {
            var glyph_end = word.glyphs.len;
            var gi = se[1];
            while (gi > se[0]) {
                gi -= 1;
                const g_w = word.glyphs[gi].width(sizer_);
                if (used + w + g_w > available) break;
                w += g_w;
                glyph_end = gi;
            }
            return .{ .end = glyph_end, .w = w };
        }
    }

    fn addToVisualLine(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        vl: *VisualLine,
        span_index: usize,
        start: WordGlyphPos,
        end: WordGlyphPos,
        width: f32,
        blanks: u32,
    ) ShapeError!void {
        // Verbatim from shape.rs:1674-1696.
        if (end.word == start.word and end.glyph == start.glyph) return;
        try vl.ranges.append(alloc, .{
            .span = span_index,
            .start = start,
            .end = end,
            .level = self.spans[span_index].level,
        });
        vl.w += width;
        vl.spaces += blanks;
    }

    fn remainingContentExceeds(
        spans: []const ShapeSpan,
        sizer_: Sizer,
        span_index: usize,
        word_idx: usize,
        word_count: usize,
        starting_word_index: usize,
        direction: LayoutDirection,
        congruent: bool,
        start_span: usize,
        span_count: usize,
        threshold: f32,
    ) bool {
        // Verbatim from shape.rs:1698-1742.
        var acc: f32 = 0;
        const lo: usize, const hi: usize = switch (direction) {
            .forward => if (congruent) .{ word_idx + 1, word_count } else .{ 0, word_idx },
            .backward => if (congruent) .{ starting_word_index, word_idx } else .{ word_idx + 1, word_count },
        };
        var wi = lo;
        while (wi < hi and wi < spans[span_index].words.len) : (wi += 1) {
            acc += spans[span_index].words[wi].width(sizer_);
            if (acc > threshold) return true;
        }
        const slo: usize, const shi: usize = switch (direction) {
            .forward => .{ span_index + 1, span_count },
            .backward => .{ start_span, span_index },
        };
        var si = slo;
        while (si < shi and si < spans.len) : (si += 1) {
            for (spans[si].words) |*w| {
                acc += w.width(sizer_);
                if (acc > threshold) return true;
            }
        }
        return false;
    }

    const IndexRangeIter = struct {
        lo: usize,
        hi: usize,
        forward: bool,

        fn init(lo: usize, hi: usize, forward: bool) @This() {
            return .{ .lo = lo, .hi = hi, .forward = forward };
        }

        fn next(self: *@This()) ?usize {
            if (self.lo >= self.hi) return null;
            if (self.forward) {
                const v = self.lo;
                self.lo += 1;
                return v;
            } else {
                self.hi -= 1;
                return self.hi;
            }
        }
    };

    /// Fit spans into one visual line, forward or backward (shape.rs:1744-1989).
    fn layoutSpans(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        vl: *VisualLine,
        spans: []const ShapeSpan,
        font_size: f32,
        start_opt: ?SpanWordGlyphPos,
        rtl: bool,
        width_opt: ?f32,
        ellipsize: Ellipsize,
        ellipsis_w: f32,
        direction: LayoutDirection,
    ) ShapeError!void {
        const check_ellipsizing = (ellipsize == .start or ellipsize == .end) and
            (width_opt != null and std.math.isFinite(width_opt.?));
        const max_width = width_opt orelse std.math.inf(f32);
        const span_count = spans.len;
        const sizer_ = self.sizer(font_size);
        var total_w: f32 = 0;
        const start = start_opt orelse SpanWordGlyphPos.ZERO;

        var span_iter = IndexRangeIter.init(start.span, spans.len, direction == .forward);

        outer: while (span_iter.next()) |span_index| {
            var word_range_width: f32 = 0;
            var blanks: u32 = 0;
            const span = &spans[span_index];
            const word_count = span.words.len;
            const starting_word_index = if (span_index == start.span) start.word else 0;
            const congruent = rtl == levelIsRtl(span.level);
            const word_forward = congruent == (direction == .forward);

            // Word visit order, verbatim from shape.rs:1797-1822 (stack-only, zero heap allocs).
            var word_iter: IndexRangeIter = switch (direction) {
                .forward => if (congruent)
                    IndexRangeIter.init(starting_word_index, word_count, true)
                else if (start_opt != null and span_index == start.span)
                    IndexRangeIter.init(0, start.word, false)
                else
                    IndexRangeIter.init(0, word_count, false),
                .backward => if (congruent)
                    IndexRangeIter.init(starting_word_index, word_count, false)
                else if (start_opt != null and span_index == start.span)
                    IndexRangeIter.init(0, if (start.glyph > 0) start.word + 1 else start.word, true)
                else
                    IndexRangeIter.init(0, word_count, true),
            };

            while (word_iter.next()) |word_idx| {
                const word = &span.words[word_idx];
                var word_width: f32 = 0;
                if (span_index == start.span and word_idx == start.word) {
                    const se = getGlyphStartEnd(word.glyphs.len, start, span_index, word_idx, congruent);
                    var gi = se[0];
                    while (gi < se[1]) : (gi += 1) word_width += word.glyphs[gi].width(sizer_);
                } else {
                    word_width = word.width(sizer_);
                }

                const overflowing = check_ellipsizing and
                    ((total_w + word_range_width + word_width > max_width) or
                        (remainingContentExceeds(spans, sizer_, span_index, word_idx, word_count, starting_word_index, direction, congruent, start.span, span_count, ellipsis_w) and
                            total_w + word_range_width + word_width + ellipsis_w > max_width));
                if (overflowing) {
                    const available = @max(max_width - ellipsis_w, 0.0);
                    const fit = fitGlyphs(word, sizer_, start, span_index, word_idx, congruent, total_w + word_range_width, available, word_forward);
                    if (word_forward) {
                        if (span_index == start.span and !congruent) {
                            try self.addToVisualLine(alloc, vl, span_index, .{ .word = 0, .glyph = 0 }, .{ .word = word_idx, .glyph = fit.end }, word_range_width + fit.w, blanks);
                        } else if (span_index == start.span) {
                            try self.addToVisualLine(alloc, vl, span_index, start.wordGlyphPos(), .{ .word = word_idx, .glyph = fit.end }, word_range_width + fit.w, blanks);
                        } else {
                            try self.addToVisualLine(alloc, vl, span_index, .{ .word = 0, .glyph = 0 }, .{ .word = word_idx, .glyph = fit.end }, word_range_width + fit.w, blanks);
                        }
                    } else {
                        // Verbatim cap for incongruent-forward continuations
                        // (shape.rs:1891-1905).
                        const range_end: WordGlyphPos = if (span_index == start.span and !congruent)
                            start.wordGlyphPos()
                        else
                            .{ .word = span.words.len, .glyph = 0 };
                        try self.addToVisualLine(alloc, vl, span_index, .{ .word = word_idx, .glyph = fit.end }, range_end, word_range_width + fit.w, blanks);
                    }
                    vl.ellipsized = true;
                    break :outer;
                }

                word_range_width += word_width;
                if (word.blank) blanks += 1;

                // Backward-only commit at the starting point (shape.rs:1925-1949).
                if (direction == .backward and word_idx == start.word and span_index == start.span) {
                    if (word_forward) {
                        try self.addToVisualLine(alloc, vl, span_index, .{ .word = 0, .glyph = 0 }, start.wordGlyphPos(), word_range_width, blanks);
                    } else {
                        try self.addToVisualLine(alloc, vl, span_index, start.wordGlyphPos(), .{ .word = span.words.len, .glyph = 0 }, word_range_width, blanks);
                    }
                    break :outer;
                }
            }

            total_w += word_range_width;
            // Tail commit, verbatim from shape.rs:1952-1983.
            if (congruent) {
                if (span_index == start.span) {
                    try self.addToVisualLine(alloc, vl, span_index, start.wordGlyphPos(), .{ .word = span.words.len, .glyph = 0 }, word_range_width, blanks);
                } else {
                    try self.addToVisualLine(alloc, vl, span_index, .{ .word = 0, .glyph = 0 }, .{ .word = span.words.len, .glyph = 0 }, word_range_width, blanks);
                }
            } else if (span_index == start.span and (start.word != 0 or start.glyph != 0)) {
                try self.addToVisualLine(alloc, vl, span_index, .{ .word = 0, .glyph = 0 }, start.wordGlyphPos(), word_range_width, blanks);
            } else {
                try self.addToVisualLine(alloc, vl, span_index, .{ .word = 0, .glyph = 0 }, .{ .word = span.words.len, .glyph = 0 }, word_range_width, blanks);
            }
        }

        if (direction == .backward) {
            std.mem.reverse(VlRange, vl.ranges.items);
        }
    }

    /// Middle ellipsization: forward half + backward half (shape.rs:1991-2104).
    fn layoutMiddle(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        vl: *VisualLine,
        spans: []const ShapeSpan,
        font_size: f32,
        start_opt: ?SpanWordGlyphPos,
        rtl: bool,
        width: f32,
        ellipsize: Ellipsize,
        ellipsis_w: f32,
    ) ShapeError!void {
        std.debug.assert(ellipsize == .middle);
        {
            var test_vl = VisualLine{};
            defer test_vl.deinit(alloc);
            try self.layoutSpans(alloc, &test_vl, spans, font_size, start_opt, rtl, width, .{ .end = .{ .lines = 1 } }, ellipsis_w, .forward);
            if (!test_vl.ellipsized and test_vl.w <= width) {
                // Fits without ellipsis (shape.rs:2018-2021).
                vl.ranges.clearRetainingCapacity();
                try vl.ranges.appendSlice(alloc, test_vl.ranges.items);
                vl.w = test_vl.w;
                vl.spaces = test_vl.spaces;
                vl.ellipsized = false;
                return;
            }
        }
        var first_half = VisualLine{};
        defer first_half.deinit(alloc);
        try self.layoutSpans(alloc, &first_half, spans, font_size, start_opt, rtl, width / 2.0, .{ .end = .{ .lines = 1 } }, 0, .forward);
        const overflowed = first_half.ellipsized;
        const last = if (first_half.ranges.items.len > 0) &first_half.ranges.items[first_half.ranges.items.len - 1] else null;
        if (last != null and overflowed) {
            const r = last.?;
            const congruent = rtl == levelIsRtl(self.spans[r.span].level);
            const resume_pos: SpanWordGlyphPos = if (congruent)
                .{ .span = r.span, .word = r.end.word, .glyph = r.end.glyph }
            else
                .{ .span = r.span, .word = r.start.word, .glyph = r.start.glyph };
            var second_half = VisualLine{};
            defer second_half.deinit(alloc);
            try self.layoutSpans(alloc, &second_half, spans, font_size, resume_pos, rtl, @max(width - first_half.w - ellipsis_w, 0.0), .{ .start = .{ .lines = 1 } }, 0, .backward);
            const lvl = self.ellipsisLevelBetween(last, if (second_half.ranges.items.len > 0) &second_half.ranges.items[0] else null);
            try vl.ranges.appendSlice(alloc, first_half.ranges.items);
            try vl.ranges.append(alloc, ellipsisVlRange(lvl));
            try vl.ranges.appendSlice(alloc, second_half.ranges.items);
            vl.ellipsized = true;
            vl.w = first_half.w + second_half.w + ellipsis_w;
            vl.spaces = first_half.spaces + second_half.spaces;
        } else if (last == null and overflowed and width > ellipsis_w) {
            // Only the ellipsis fits (shape.rs:2082-2095).
            try vl.ranges.append(alloc, ellipsisVlRange(if (self.rtl) LEVEL_RTL else LEVEL_LTR));
            vl.ellipsized = true;
            vl.w = ellipsis_w;
            vl.spaces = 0;
        } else {
            // Everything fit in the forward pass (shape.rs:2096-2103).
            vl.ranges.clearRetainingCapacity();
            try vl.ranges.appendSlice(alloc, first_half.ranges.items);
            vl.w = first_half.w;
            vl.spaces = first_half.spaces;
            vl.ellipsized = false;
        }
    }

    /// One visual line with ellipsis policy (shape.rs:2224-2302).
    fn layoutLine(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        vl: *VisualLine,
        spans: []const ShapeSpan,
        font_size: f32,
        start_opt: ?SpanWordGlyphPos,
        rtl: bool,
        width_opt: ?f32,
        ellipsize: Ellipsize,
    ) ShapeError!void {
        const ellipsis_w = self.ellipsisW(font_size);
        if (ellipsize == .start and width_opt != null) {
            try self.layoutSpans(alloc, vl, spans, font_size, start_opt, rtl, width_opt, ellipsize, ellipsis_w, .backward);
            if (vl.ellipsized) {
                const lvl = self.ellipsisLevelBetween(null, if (vl.ranges.items.len > 0) &vl.ranges.items[0] else null);
                try vl.ranges.insert(alloc, 0, ellipsisVlRange(lvl));
                vl.w += ellipsis_w;
            }
        } else if (ellipsize == .middle and width_opt != null) {
            try self.layoutMiddle(alloc, vl, spans, font_size, start_opt, rtl, width_opt.?, ellipsize, ellipsis_w);
        } else {
            try self.layoutSpans(alloc, vl, spans, font_size, start_opt, rtl, width_opt, ellipsize, ellipsis_w, .forward);
            if (vl.ellipsized) {
                const lvl = self.ellipsisLevelBetween(if (vl.ranges.items.len > 0) &vl.ranges.items[vl.ranges.items.len - 1] else null, null);
                try vl.ranges.append(alloc, ellipsisVlRange(lvl));
                vl.w += ellipsis_w;
            }
        }
        if (vl.ellipsized) {
            vl.elided_byte_range = try self.computeElidedByteRange(vl, self.maxByteOffset());
        }
    }

    /// Full wrap + align + justify engine (shape.rs:2304-3083).
    pub fn layoutToBuffer(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        buf: *ShapeBuffer,
        font_size: f32,
        width_opt: ?f32,
        wrap: Wrap,
        ellipsize: Ellipsize,
        align_opt: ?Align,
        out: *std.ArrayList(LayoutLine),
        match_mono_width: ?f32,
        hinting: Hinting,
    ) ShapeError!void {
        return self.layoutToBufferWithScratchAlloc(
            alloc,
            buf.scratchAlloc(alloc),
            buf,
            font_size,
            width_opt,
            wrap,
            ellipsize,
            align_opt,
            out,
            match_mono_width,
            hinting,
        );
    }

    /// Full wrap + align + justify engine with separate allocator for `buf`
    /// scratch pools so `FontSystem.shape_buffer` never mixes allocators with
    /// caller-owned `LayoutLine`s. Reuses both `VisualLine` capacity in `buf`
    /// and existing `LayoutLine.glyphs`/`decorations` capacity in `out`.
    pub fn layoutToBufferWithScratchAlloc(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        scratch_alloc: std.mem.Allocator,
        buf: *ShapeBuffer,
        font_size: f32,
        width_opt: ?f32,
        wrap: Wrap,
        ellipsize: Ellipsize,
        align_opt: ?Align,
        out: *std.ArrayList(LayoutLine),
        match_mono_width: ?f32,
        hinting: Hinting,
    ) ShapeError!void {
        // Recycle `buf.visual_lines` back into `buf.cached_visual_lines`,
        // keeping their `ranges` capacity alive across layouts.
        var visual_lines = buf.visual_lines;
        buf.visual_lines = .empty;
        defer buf.visual_lines = visual_lines;
        var cached = buf.cached_visual_lines;
        buf.cached_visual_lines = .empty;
        defer buf.cached_visual_lines = cached;
        for (visual_lines.items) |*l| {
            l.clear();
            cached.append(scratch_alloc, l.*) catch {
                l.deinit(scratch_alloc);
                continue;
            };
            l.ranges = .empty;
        }
        visual_lines.clearRetainingCapacity();

        // Recycle existing `out` glyph/decoration buffers locally using `alloc`
        // (never storing `alloc`-owned buffers inside `buf`, which may belong
        // to `FontSystem.allocator`).
        var glyph_pool: std.ArrayList(std.ArrayList(LayoutGlyph)) = .empty;
        defer {
            for (glyph_pool.items) |*g| g.deinit(alloc);
            glyph_pool.deinit(alloc);
        }
        var deco_pool: std.ArrayList(std.ArrayList(DecorationSpan)) = .empty;
        defer {
            for (deco_pool.items) |*d| d.deinit(alloc);
            deco_pool.deinit(alloc);
        }
        for (out.items) |*l| {
            if (l.styles) |styles| styles.release(alloc);
            l.styles = null;
            var g = l.glyphs;
            g.clearRetainingCapacity();
            glyph_pool.append(alloc, g) catch g.deinit(alloc);
            var d = l.decorations;
            d.clearRetainingCapacity();
            deco_pool.append(alloc, d) catch d.deinit(alloc);
        }
        out.clearRetainingCapacity();

        var current: VisualLine = if (cached.pop()) |vl| vl else .{};
        var current_owned = true;
        errdefer if (current_owned) current.deinit(scratch_alloc);

        if (wrap == .none) {
            try self.layoutLine(scratch_alloc, &current, self.spans, font_size, null, self.rtl, width_opt, ellipsize);
        } else {
            var total_h: f32 = 0;
            var total_n: usize = 0;
            // Only a `Lines` limit caps the line count; a `Height` limit is
            // enforced through `max_h_opt` alone (shape.rs:2354-2365).
            const max_n_opt: ?usize = switch (ellipsize) {
                .start, .middle, .end => |l| switch (l) {
                    .lines => l.maxLines(),
                    .height => null,
                },
                .none => null,
            };
            const max_h_opt: ?f32 = switch (ellipsize) {
                .start => |l| switch (l) {
                    .height => |h| h,
                    else => null,
                },
                .middle => |l| switch (l) {
                    .height => |h| h,
                    else => null,
                },
                .end => |l| switch (l) {
                    .height => |h| h,
                    else => null,
                },
                .none => null,
            };
            const sizer_ = self.sizer(font_size);
            const line_h = if (self.metrics_opt) |m| m.line_height else font_size;
            var ctx = EllipsizeCtx{
                .line = self,
                .alloc = scratch_alloc,
                .font_size = font_size,
                .width_opt = width_opt,
                .ellipsize = ellipsize,
                .max_n_opt = max_n_opt,
                .max_h_opt = max_h_opt,
                .line_h = line_h,
            };
            var broke_outer = false;
            if (try ctx.tryLastLine(&current, null, &total_n, &total_h)) {
                broke_outer = true;
            }
            if (!broke_outer) {
                outer: for (self.spans, 0..) |*span, span_index| {
                    var word_range_width: f32 = 0;
                    var width_before_last_blank: f32 = 0;
                    var blanks: u32 = 0;
                    if (self.rtl != levelIsRtl(span.level)) {
                        // Incongruent walk (shape.rs:2413-2598).
                        var fitting_start = WordGlyphPos{ .word = span.words.len, .glyph = 0 };
                        var ri = span.words.len;
                        while (ri > 0) {
                            ri -= 1;
                            const i = ri;
                            const word = &span.words[i];
                            const word_width = word.width(sizer_);
                            const limit = width_opt orelse std.math.inf(f32);
                            if (current.w + (word_range_width + word_width) <= limit or
                                (word.blank and current.w + word_range_width <= limit))
                            {
                                if (word.blank) {
                                    blanks += 1;
                                    width_before_last_blank = word_range_width;
                                }
                                word_range_width += word_width;
                            } else if (wrap == .glyph or
                                (wrap == .word_or_glyph and word_width > limit))
                            {
                                if (word_range_width > 0 and wrap == .word_or_glyph and word_width > limit) {
                                    try self.addToVisualLine(scratch_alloc, &current, span_index, .{ .word = i + 1, .glyph = 0 }, fitting_start, word_range_width, blanks);
                                    try pushVisualLine(scratch_alloc, &visual_lines, &cached, &current);
                                    blanks = 0;
                                    word_range_width = 0;
                                    fitting_start = .{ .word = i, .glyph = 0 };
                                    total_n += 1;
                                    total_h += line_h;
                                    if (try ctx.tryLastLine(&current, .{ .span = span_index, .word = fitting_start.word, .glyph = fitting_start.glyph }, &total_n, &total_h)) break :outer;
                                }
                                var gi = word.glyphs.len;
                                while (gi > 0) {
                                    gi -= 1;
                                    const gw = word.glyphs[gi].width(sizer_);
                                    if (current.w + (word_range_width + gw) <= limit) {
                                        word_range_width += gw;
                                    } else {
                                        try self.addToVisualLine(scratch_alloc, &current, span_index, .{ .word = i, .glyph = gi + 1 }, fitting_start, word_range_width, blanks);
                                        try pushVisualLine(scratch_alloc, &visual_lines, &cached, &current);
                                        blanks = 0;
                                        word_range_width = gw;
                                        fitting_start = .{ .word = i, .glyph = gi + 1 };
                                        total_n += 1;
                                        total_h += line_h;
                                        if (try ctx.tryLastLine(&current, .{ .span = span_index, .word = fitting_start.word, .glyph = fitting_start.glyph }, &total_n, &total_h)) break :outer;
                                    }
                                }
                            } else {
                                if (word_range_width > 0) {
                                    const trailing = (i + 1 < span.words.len) and span.words[i + 1].blank;
                                    if (trailing) {
                                        blanks -|= 1;
                                        try self.addToVisualLine(scratch_alloc, &current, span_index, .{ .word = i + 2, .glyph = 0 }, fitting_start, width_before_last_blank, blanks);
                                    } else {
                                        try self.addToVisualLine(scratch_alloc, &current, span_index, .{ .word = i + 1, .glyph = 0 }, fitting_start, word_range_width, blanks);
                                    }
                                }
                                if (current.ranges.items.len > 0) {
                                    try pushVisualLine(scratch_alloc, &visual_lines, &cached, &current);
                                    blanks = 0;
                                    total_n += 1;
                                    total_h += line_h;
                                    const resume_pos: WordGlyphPos = if (word.blank) .{ .word = i, .glyph = 0 } else .{ .word = i + 1, .glyph = 0 };
                                    if (try ctx.tryLastLine(&current, .{ .span = span_index, .word = resume_pos.word, .glyph = resume_pos.glyph }, &total_n, &total_h)) break :outer;
                                }
                                if (word.blank) {
                                    word_range_width = 0;
                                    fitting_start = .{ .word = i, .glyph = 0 };
                                } else {
                                    word_range_width = word_width;
                                    fitting_start = .{ .word = i + 1, .glyph = 0 };
                                }
                            }
                        }
                        try self.addToVisualLine(scratch_alloc, &current, span_index, .{ .word = 0, .glyph = 0 }, fitting_start, word_range_width, blanks);
                    } else {
                        // Congruent walk (shape.rs:2599-2776).
                        var fitting_start = WordGlyphPos{ .word = 0, .glyph = 0 };
                        for (span.words, 0..) |*word, i| {
                            const word_width = word.width(sizer_);
                            const limit = width_opt orelse std.math.inf(f32);
                            if (current.w + (word_range_width + word_width) <= limit or
                                (word.blank and current.w + word_range_width <= limit))
                            {
                                if (word.blank) {
                                    blanks += 1;
                                    width_before_last_blank = word_range_width;
                                }
                                word_range_width += word_width;
                            } else if (wrap == .glyph or
                                (wrap == .word_or_glyph and word_width > limit))
                            {
                                if (word_range_width > 0 and wrap == .word_or_glyph and word_width > limit) {
                                    try self.addToVisualLine(scratch_alloc, &current, span_index, fitting_start, .{ .word = i, .glyph = 0 }, word_range_width, blanks);
                                    try pushVisualLine(scratch_alloc, &visual_lines, &cached, &current);
                                    blanks = 0;
                                    word_range_width = 0;
                                    fitting_start = .{ .word = i, .glyph = 0 };
                                    total_n += 1;
                                    total_h += line_h;
                                    if (try ctx.tryLastLine(&current, .{ .span = span_index, .word = fitting_start.word, .glyph = fitting_start.glyph }, &total_n, &total_h)) break :outer;
                                }
                                for (word.glyphs, 0..) |*glyph, gi| {
                                    const gw = glyph.width(sizer_);
                                    if (current.w + (word_range_width + gw) <= limit) {
                                        word_range_width += gw;
                                    } else {
                                        try self.addToVisualLine(scratch_alloc, &current, span_index, fitting_start, .{ .word = i, .glyph = gi }, word_range_width, blanks);
                                        try pushVisualLine(scratch_alloc, &visual_lines, &cached, &current);
                                        blanks = 0;
                                        word_range_width = gw;
                                        fitting_start = .{ .word = i, .glyph = gi };
                                        total_n += 1;
                                        total_h += line_h;
                                        if (try ctx.tryLastLine(&current, .{ .span = span_index, .word = fitting_start.word, .glyph = fitting_start.glyph }, &total_n, &total_h)) break :outer;
                                    }
                                }
                            } else {
                                if (word_range_width > 0) {
                                    const trailing = i > 0 and span.words[i - 1].blank;
                                    if (trailing) {
                                        blanks -|= 1;
                                        try self.addToVisualLine(scratch_alloc, &current, span_index, fitting_start, .{ .word = i - 1, .glyph = 0 }, width_before_last_blank, blanks);
                                    } else {
                                        try self.addToVisualLine(scratch_alloc, &current, span_index, fitting_start, .{ .word = i, .glyph = 0 }, word_range_width, blanks);
                                    }
                                }
                                if (current.ranges.items.len > 0) {
                                    try pushVisualLine(scratch_alloc, &visual_lines, &cached, &current);
                                    blanks = 0;
                                    total_n += 1;
                                    total_h += line_h;
                                    // Upstream `c5d3205`: resume directly at word `i` without
                                    // dragging a dropped trailing blank onto the ellipsized last line.
                                    if (try ctx.tryLastLine(&current, .{ .span = span_index, .word = i, .glyph = 0 }, &total_n, &total_h)) break :outer;
                                }
                                if (word.blank) {
                                    word_range_width = 0;
                                    fitting_start = .{ .word = i + 1, .glyph = 0 };
                                } else {
                                    word_range_width = word_width;
                                    fitting_start = .{ .word = i, .glyph = 0 };
                                }
                            }
                        }
                        try self.addToVisualLine(scratch_alloc, &current, span_index, fitting_start, .{ .word = span.words.len, .glyph = 0 }, word_range_width, blanks);
                    }
                }
            }
        }

        if (current.ranges.items.len == 0) {
            current.clear();
            try cached.append(scratch_alloc, current);
            current_owned = false;
        } else {
            try visual_lines.append(scratch_alloc, current);
            current_owned = false;
        }

        // Emit LayoutLines (shape.rs:2788-3064).
        const alignment: Align = align_opt orelse if (self.rtl) .right else .left;
        var line_width: f32 = 0;
        if (width_opt) |w| {
            line_width = w;
        } else {
            for (visual_lines.items) |*vl| line_width = @max(line_width, vl.w);
        }
        const start_x: f32 = if (self.rtl) line_width else 0;
        const n_vl = visual_lines.items.len;
        // One layout style per shape style, shared by all the lines below.
        const styles: ?*layout_mod.GlyphStyles = if (self.styles.len > 0)
            try self.layoutStyles(alloc, font_size, match_mono_width)
        else
            null;
        defer if (styles) |st| st.release(alloc);
        try out.ensureTotalCapacityPrecise(alloc, n_vl);
        for (visual_lines.items, 0..) |*vl, index| {
            if (vl.ranges.items.len == 0) continue;
            // Fast path: single range or all level-0 ranges need no L2 reorder
            // heap allocation.
            const needs_reorder = vl.ranges.items.len > 1 and blk: {
                for (vl.ranges.items) |r| {
                    if (r.level != 0) break :blk true;
                }
                break :blk false;
            };
            const single_range = [_]Range{.{ .start = 0, .end = vl.ranges.items.len }};
            const heap_order: ?[]Range = if (needs_reorder) try self.reorder(alloc, vl.ranges.items) else null;
            defer if (heap_order) |ho| alloc.free(ho);
            const new_order: []const Range = heap_order orelse &single_range;
            {
                var ll = try self.emitLine(alloc, &glyph_pool, &deco_pool, .{
                    .vl = vl,
                    .index = index,
                    .n_vl = n_vl,
                    .new_order = new_order,
                    .font_size = font_size,
                    .line_width = line_width,
                    .start_x = start_x,
                    .alignment = alignment,
                    .match_mono_width = match_mono_width,
                    .hinting = hinting,
                    .styles = styles,
                    .span_deco_data = buf.span_decoration_data.items,
                    .span_deco_offsets = buf.span_decoration_offsets.items,
                });
                errdefer ll.deinit();
                try out.append(alloc, ll);
            }
        }

        // Empty lines still produce one line (shape.rs:3066-3076).
        if (out.items.len == 0) {
            try out.append(alloc, .{
                .w = 0,
                .max_ascent = 0,
                .max_descent = 0,
                .line_height_opt = if (self.metrics_opt) |m| m.line_height else null,
                .glyphs = .empty,
                .decorations = .empty,
                .allocator = alloc,
            });
        }
    }

    /// `ShapeStyle`s at a layout's font size, index for index
    /// (shape.rs:674-701, 2920-2945).
    fn layoutStyles(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        font_size: f32,
        match_mono_width: ?f32,
    ) ShapeError!*layout_mod.GlyphStyles {
        const styles = try layout_mod.GlyphStyles.create(alloc, self.styles.len);
        for (self.styles, styles.items()) |*from, *to| {
            const size = from.fontSize(font_size);
            var glyph_size = size;
            if (match_mono_width) |match_w| {
                const match_em = match_w / size;
                if (from.mono_width) |gw| {
                    if (gw != match_em) {
                        const factor = gw / match_em;
                        glyph_size = @max(@round(factor), 1.0) / factor * size;
                    }
                }
            }
            to.* = .{
                .font_size = glyph_size,
                .line_height_opt = if (from.metrics_opt) |m| m.line_height else null,
                .font_id = from.font_id,
                .font_weight = from.font_weight,
                .color_opt = from.color_opt,
                .metadata = from.metadata,
                .cache_key_flags = from.flags,
                .ascender = glyph_size * from.ascent,
                .descender = glyph_size * from.descent,
            };
        }
        return styles;
    }

    /// Glyphs a visual line will emit.
    fn countGlyphs(self: *const ShapeLine, vl: *const VisualLine) ShapeError!usize {
        var count: usize = 0;
        for (vl.ranges.items) |*r| {
            const words = try self.getSpanWords(r.span);
            const stop = @min(r.end.word + @as(usize, if (r.end.glyph != 0) 1 else 0), words.len);
            for (r.start.word..@max(stop, r.start.word)) |i| {
                const len = words[i].glyphs.len;
                const lo = if (i == r.start.word) @min(r.start.glyph, len) else 0;
                const hi = if (i == r.end.word) @min(r.end.glyph, len) else len;
                count += hi -| lo;
            }
        }
        return count;
    }

    /// Emit one `LayoutLine` from a visual line (shape.rs:2801-3063): L2
    /// reorder walk, align correction, justification expansion, mono/hint
    /// rounding, ellipsis fixups, decoration spans. Pops a glyph vec from the
    /// pool; on error all owned memory is freed (never silently dropped).
    fn emitLine(
        self: *const ShapeLine,
        alloc: std.mem.Allocator,
        glyph_pool: *std.ArrayList(std.ArrayList(LayoutGlyph)),
        deco_pool: *std.ArrayList(std.ArrayList(DecorationSpan)),
        args: EmitLineArgs,
    ) ShapeError!LayoutLine {
        var glyphs: std.ArrayList(LayoutGlyph) = if (glyph_pool.pop()) |g| g else .empty;
        errdefer glyphs.deinit(alloc);
        glyphs.clearRetainingCapacity();
        // Exactly what the line needs; recycled lists stay when close enough.
        const glyph_count = try self.countGlyphs(args.vl);
        if (glyphs.capacity > 2 * glyph_count + 16) glyphs.clearAndFree(alloc);
        try glyphs.ensureTotalCapacityPrecise(alloc, glyph_count);
        var decorations: std.ArrayList(DecorationSpan) = if (deco_pool.pop()) |d| d else .empty;
        errdefer decorations.deinit(alloc);
        decorations.clearRetainingCapacity();

        const vl = args.vl;
        var x = args.start_x;
        var y: f32 = 0;
        var max_ascent: f32 = 0;
        var max_descent: f32 = 0;
        var line_height_opt: ?f32 = null;
        const correction: f32 = switch (args.alignment) {
            .left => if (self.rtl) @max(args.line_width - vl.w, 0) else 0,
            .right => if (self.rtl) 0 else @max(args.line_width - vl.w, 0),
            .center => @max(args.line_width - vl.w, 0) / 2.0,
            .end => @max(args.line_width - vl.w, 0),
            .justified => 0,
        };
        if (self.rtl) {
            x -= correction;
        } else {
            x += correction;
        }
        if (args.hinting == .enabled) x = @round(x);
        // Justification expansion applies to blank words only, never the last
        // line (shape.rs:2851-2859).
        const justification: f32 = if (args.alignment == .justified and vl.spaces > 0 and args.index != args.n_vl - 1)
            (args.line_width - vl.w) / @as(f32, @floatFromInt(vl.spaces))
        else
            0;
        var emit = EmitCtx{
            .line = self,
            .vl = vl,
            .font_size = args.font_size,
            .match_mono_width = args.match_mono_width,
            .hinting = args.hinting,
            .justification = justification,
            .x = &x,
            .y = &y,
            .max_ascent = &max_ascent,
            .max_descent = &max_descent,
            .line_height_opt = &line_height_opt,
            .styles = if (args.styles) |st| st.items() else &.{},
            .glyphs = &glyphs,
            .decorations = &decorations,
            .span_deco_data = args.span_deco_data,
            .span_deco_offsets = args.span_deco_offsets,
            .alloc = alloc,
        };
        if (self.rtl) {
            var oi = args.new_order.len;
            while (oi > 0) {
                oi -= 1;
                try emit.processRange(args.new_order[oi]);
            }
        } else {
            for (args.new_order) |r| try emit.processRange(r);
        }
        return .{
            .w = if (args.alignment != .justified) vl.w else if (self.rtl) args.start_x - x else x,
            .max_ascent = max_ascent,
            .max_descent = max_descent,
            .line_height_opt = line_height_opt,
            .glyphs = glyphs,
            .decorations = decorations,
            .styles = if (args.styles) |st| st.retain() else null,
            .allocator = alloc,
        };
    }
};

const EmitLineArgs = struct {
    vl: *VisualLine,
    index: usize,
    n_vl: usize,
    new_order: []const Range,
    font_size: f32,
    line_width: f32,
    start_x: f32,
    alignment: Align,
    match_mono_width: ?f32,
    hinting: Hinting,
    styles: ?*layout_mod.GlyphStyles,
    span_deco_data: []const DecoRange = &.{},
    span_deco_offsets: []const GlyphRange = &.{},
};

const EllipsizeCtx = struct {
    line: *const ShapeLine,
    alloc: std.mem.Allocator,
    font_size: f32,
    width_opt: ?f32,
    ellipsize: Ellipsize,
    max_n_opt: ?usize,
    max_h_opt: ?f32,
    line_h: f32,

    /// `try_ellipsize_last_line` closure, verbatim from shape.rs:2370-2396:
    /// when the line cap (`Lines`, `max(1)`) or the height lookahead
    /// (`total + 2*lh > max`) trips, the remainder is laid out with ellipsis.
    fn tryLastLine(self: *EllipsizeCtx, vl: *VisualLine, start: ?SpanWordGlyphPos, n: *usize, total_h: *f32) ShapeError!bool {
        if (self.max_n_opt == n.* + 1) {
            try self.line.layoutLine(self.alloc, vl, self.line.spans, self.font_size, start, self.line.rtl, self.width_opt, self.ellipsize);
            return true;
        }
        if (self.max_h_opt) |max_h| {
            if (total_h.* + self.line_h * 2.0 > max_h) {
                try self.line.layoutLine(self.alloc, vl, self.line.spans, self.font_size, start, self.line.rtl, self.width_opt, self.ellipsize);
                return true;
            }
        }
        return false;
    }
};

const EmitCtx = struct {
    line: *const ShapeLine,
    vl: *VisualLine,
    font_size: f32,
    match_mono_width: ?f32,
    hinting: Hinting,
    justification: f32,
    x: *f32,
    y: *f32,
    max_ascent: *f32,
    max_descent: *f32,
    line_height_opt: *?f32,
    /// Index for index with `line.styles`.
    styles: []const layout_mod.GlyphStyle,
    glyphs: *std.ArrayList(LayoutGlyph),
    decorations: *std.ArrayList(DecorationSpan),
    span_deco_data: []const DecoRange,
    span_deco_offsets: []const GlyphRange,
    alloc: std.mem.Allocator,

    fn processRange(self: *EmitCtx, range: Range) ShapeError!void {
        // Verbatim glyph emission from shape.rs:2869-3011.
        var last_style: ?*const layout_mod.GlyphStyle = null;
        for (self.vl.ranges.items[range.start..range.end]) |*r| {
            const is_ellipsis = r.span == ELLIPSIS_SPAN;
            const span_words = try self.line.getSpanWords(r.span);
            const deco_spans: []const DecoRange = if (is_ellipsis or r.span >= self.span_deco_offsets.len)
                &.{}
            else blk: {
                const off = self.span_deco_offsets[r.span];
                break :blk self.span_deco_data[off.start..off.end];
            };
            var deco_cursor: usize = 0;
            const stop = r.end.word + @as(usize, if (r.end.glyph != 0) 1 else 0);
            var i = r.start.word;
            while (i < stop and i < span_words.len) : (i += 1) {
                const word = &span_words[i];
                const a = if (i == r.start.word) r.start.glyph else 0;
                const b = if (i == r.end.word) r.end.glyph else word.glyphs.len;
                const lo = @min(a, word.glyphs.len);
                const hi = @min(b, word.glyphs.len);
                if (hi <= lo and !(i == r.start.word and i == r.end.word and a == b)) {
                    if (hi < lo) continue;
                }
                for (word.glyphs[lo..hi]) |*glyph| {
                    const style = &self.styles[glyph.style];
                    if (style != last_style) {
                        last_style = style;
                        self.max_ascent.* = @max(self.max_ascent.*, style.ascender);
                        self.max_descent.* = @max(self.max_descent.*, style.descender);
                        if (style.line_height_opt) |lh| {
                            self.line_height_opt.* = @max(self.line_height_opt.* orelse lh, lh);
                        }
                    }
                    const glyph_size = style.font_size;
                    var x_adv = glyph_size * glyph.x_advance + if (word.blank) self.justification else 0;
                    if (self.match_mono_width) |match_w| {
                        const mem_w = match_w / self.line.styles[glyph.style].fontSize(self.font_size);
                        if (mem_w > 0) x_adv = @round(x_adv / mem_w) * mem_w;
                    }
                    if (self.hinting == .enabled) x_adv = @round(x_adv);
                    if (self.line.rtl) self.x.* -= x_adv;
                    const y_adv = glyph_size * glyph.y_advance;
                    var lg: LayoutGlyph = .{
                        .style = style,
                        .start = glyph.start,
                        .end = glyph.end,
                        .x = self.x.*,
                        .y = self.y.*,
                        .w = x_adv,
                        .x_offset = glyph.x_offset,
                        .y_offset = glyph.y_offset,
                        .glyph_id = glyph.glyph_id,
                        .level = r.level,
                    };
                    // Ellipsis glyphs point at the elision boundary
                    // (shape.rs:2950-2969).
                    if (is_ellipsis) {
                        if (self.vl.elided_byte_range) |eb| {
                            const boundary: u32 = @intCast(if (eb[0] == 0) eb[1] else eb[0]);
                            lg.start = boundary;
                            lg.end = boundary;
                        }
                    }
                    self.glyphs.appendAssumeCapacity(lg);
                    if (deco_cursor >= deco_spans.len or glyph.start < deco_spans[deco_cursor].start) {
                        deco_cursor = 0;
                    }
                    while (deco_cursor < deco_spans.len and deco_spans[deco_cursor].end <= glyph.start) {
                        deco_cursor += 1;
                    }
                    const match_deco: ?*const DecoRange = if (deco_cursor < deco_spans.len and glyph.start >= deco_spans[deco_cursor].start)
                        &deco_spans[deco_cursor]
                    else
                        null;
                    const gi = self.glyphs.items.len - 1;
                    // Upstream `da8115a` / `#511`: only extend an existing span
                    // when it immediately precedes this glyph (never bridge across
                    // an undecorated gap).
                    const extends = if (self.decorations.items.len > 0 and match_deco != null) blk: {
                        const last = &self.decorations.items[self.decorations.items.len - 1];
                        break :blk last.glyph_range.end == gi and std.meta.eql(last.data, match_deco.?.data);
                    } else false;
                    if (extends) {
                        self.decorations.items[self.decorations.items.len - 1].glyph_range.end = gi + 1;
                    } else if (match_deco) |md| {
                        try self.decorations.append(self.alloc, .{
                            .glyph_range = .{ .start = gi, .end = gi + 1 },
                            .data = md.data,
                            .color_opt = style.color_opt,
                            .font_size = style.font_size,
                        });
                    }
                    if (!self.line.rtl) self.x.* += x_adv;
                    self.y.* += y_adv;
                }
            }
        }
    }
};

fn pushVisualLine(
    alloc: std.mem.Allocator,
    visual_lines: *std.ArrayList(VisualLine),
    cached: *std.ArrayList(VisualLine),
    current: *VisualLine,
) ShapeError!void {
    try visual_lines.append(alloc, current.*);
    current.* = if (cached.pop()) |vl| vl else .{};
}

// ---------------------------------------------------------------------------
// Small position/range types (shape.rs:1224-1302)
// ---------------------------------------------------------------------------

pub const WordGlyphPos = struct {
    word: usize = 0,
    glyph: usize = 0,

    pub const ZERO: WordGlyphPos = .{};
};

pub const SpanWordGlyphPos = struct {
    span: usize = 0,
    word: usize = 0,
    glyph: usize = 0,

    pub const ZERO: SpanWordGlyphPos = .{};

    pub fn wordGlyphPos(self: SpanWordGlyphPos) WordGlyphPos {
        return .{ .word = self.word, .glyph = self.glyph };
    }
};

pub const LayoutDirection = enum {
    forward,
    backward,
};

pub const VlRange = struct {
    span: usize = 0,
    start: WordGlyphPos = .{},
    end: WordGlyphPos = .{},
    level: Level = LEVEL_LTR,
};

pub const Range = struct {
    start: usize,
    end: usize,
};

const FitResult = struct {
    end: usize,
    w: f32,
};

// ===========================================================================
// Tests
// ===========================================================================

/// Canonical default `AttrsList` for tests (caller deinits).
fn testAttrsList(alloc: std.mem.Allocator) !AttrsList {
    var defaults = Attrs.init(alloc);
    defer defaults.deinit();
    return AttrsList.init(alloc, &defaults);
}

/// Minimal shaped glyph for layout tests.
fn testGlyph(start: usize, end: usize, x_advance: f32) ShapeGlyph {
    return .{
        .start = start,
        .end = end,
        .x_advance = x_advance,
        .y_advance = 0,
        .x_offset = 0,
        .y_offset = 0,
        .ascent = 1,
        .descent = 0,
        .font_id = 1,
        .font_weight = Weight.normal,
        .glyph_id = 1,
    };
}

test "Shaping + Direction basics" {
    try std.testing.expectEqual(@as(?Level, null), Direction.auto.bidiLevel());
    try std.testing.expectEqual(@as(?Level, LEVEL_LTR), Direction.left_to_right.bidiLevel());
    try std.testing.expectEqual(@as(?Level, LEVEL_RTL), Direction.right_to_left.bidiLevel());
    try std.testing.expect(levelIsRtl(LEVEL_RTL));
    try std.testing.expect(!levelIsRtl(LEVEL_LTR));
}

test "RTL line takes its paragraph level from unicode.zig" {
    var backend = CharmapAdapter{};
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    // Hebrew alef-bet: first-strong P2 paragraph level is RTL.
    try line.build(std.testing.allocator, backend.adapter(), &buf, "\u{05D0}\u{05D1}", &attrs, .advanced, 4, .auto);
    try std.testing.expect(line.rtl);
    try std.testing.expectEqual(@as(usize, 1), line.spans.len);
    try std.testing.expectEqual(@as(Level, 1), line.spans[0].level);
}

test "ShapeWord fast path issues a single run" {
    var backend = CharmapAdapter{};
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    var word: std.ArrayList(ShapeGlyph) = .empty;
    defer word.deinit(std.testing.allocator);
    try shapeWord(std.testing.allocator, backend.adapter(), &buf, &word, "hello", &attrs, 0, 5, LEVEL_LTR, .advanced);
    try std.testing.expectEqual(@as(usize, 5), word.items.len);
    try std.testing.expectEqual(@as(usize, 1), backend.runs_shaped);
    try std.testing.expectEqual(@as(usize, 0), word.items[0].start);
    try std.testing.expectEqual(@as(usize, 4), word.items[4].start);
    try std.testing.expectEqual(@as(usize, 5), word.items[4].end);
}

test "ShapeWord slow path splits on incompatible attrs" {
    var backend = CharmapAdapter{};
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    var bold = Attrs.init(std.testing.allocator);
    defer bold.deinit();
    bold.weight = Weight.bold;
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    try attrs.add_span(2, 5, &bold);
    var word: std.ArrayList(ShapeGlyph) = .empty;
    defer word.deinit(std.testing.allocator);
    try shapeWord(std.testing.allocator, backend.adapter(), &buf, &word, "hello", &attrs, 0, 5, LEVEL_LTR, .advanced);
    try std.testing.expectEqual(@as(usize, 5), word.items.len);
    try std.testing.expectEqual(@as(usize, 2), backend.runs_shaped);
    try std.testing.expectEqual(Weight.normal, word.items[0].font_weight);
    try std.testing.expectEqual(Weight.bold, word.items[2].font_weight);
}

test "Span split separates trailing blanks per char" {
    var backend = CharmapAdapter{};
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    const splits = try splitSpanWords(std.testing.allocator, backend.adapter(), PRIMARY_FONT_ID, "日本語  ", 0, &attrs);
    defer std.testing.allocator.free(splits);
    // UAX#14 allows a break on both sides of ID (CJK) characters; trailing
    // blanks peel into separate one-character blank words.
    try std.testing.expectEqual(@as(usize, 5), splits.len);
    try std.testing.expect(!splits[0].blank);
    try std.testing.expect(!splits[1].blank);
    try std.testing.expect(!splits[2].blank);
    try std.testing.expect(splits[3].blank);
    try std.testing.expect(splits[4].blank);
    try std.testing.expectEqual(@as(usize, 1), splits[3].end - splits[3].start);
    try std.testing.expectEqual(@as(usize, 1), splits[4].end - splits[4].start);
    // Concatenation covers the input.
    try std.testing.expectEqual(@as(usize, 0), splits[0].start);
    try std.testing.expectEqual(@as(usize, 11), splits[4].end);
}

test "shape uses unicode.zig line breaks for CJK" {
    var backend = CharmapAdapter{};
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    const text = "日本語テキスト";
    const splits = try splitSpanWords(std.testing.allocator, backend.adapter(), PRIMARY_FONT_ID, text, 0, &attrs);
    defer std.testing.allocator.free(splits);
    // UAX#14 ID/ID breaks: one word per character, never one whole word.
    try std.testing.expect(splits.len > 1);
    try std.testing.expectEqual(text.len, splits[splits.len - 1].end);
    for (splits) |s| {
        try std.testing.expect(s.end > s.start);
        try std.testing.expect(s.end - s.start < text.len);
    }
}

test "Punct ligature probe keeps pair together" {
    var backend = CharmapAdapter{ .ligature_probe_count = 2 };
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    // No ligature: split allowed between '|' and '>'.
    const plain = try splitSpanWords(std.testing.allocator, backend.adapter(), PRIMARY_FONT_ID, "a|> b", 0, &attrs);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(plain.len > 1);

    backend.ligature_probe_count = 1; // shaper merges the pair
    const joined = try splitSpanWords(std.testing.allocator, backend.adapter(), PRIMARY_FONT_ID, "a|> b", 0, &attrs);
    defer std.testing.allocator.free(joined);
    // The break inside "|>" is skipped: fewer words than the split version.
    try std.testing.expect(joined.len < plain.len);
    // Non-punctuation pairs never probe: UAX#14 CJK breaks stay put.
    const words = try splitSpanWords(std.testing.allocator, backend.adapter(), PRIMARY_FONT_ID, "日本", 0, &attrs);
    defer std.testing.allocator.free(words);
    try std.testing.expectEqual(@as(usize, 2), words.len);
}

test "RTL reversals mirror shape.rs" {
    var glyphs = [_]LineGlyph{ testGlyph(0, 1, 1).pack(0), testGlyph(1, 2, 1).pack(0) };
    glyphs[1].glyph_id = 2;
    var words = [_]ShapeWord{
        .{ .blank = false, .glyphs = glyphs[0..1] },
        .{ .blank = false, .glyphs = glyphs[1..2] },
    };
    // Matching directions: no change.
    applySpanReversals(&words, false, false);
    try std.testing.expectEqual(@as(usize, 0), words[0].glyphs[0].start);
    // Mismatched span: words reverse.
    applySpanReversals(&words, false, true);
    try std.testing.expectEqual(@as(usize, 1), words[0].glyphs[0].start);
    // RTL line: glyphs reverse back and words reverse again.
    applySpanReversals(&words, true, true);
    try std.testing.expectEqual(@as(usize, 1), words[0].glyphs[0].start);
}

test "adjustLevelsL1 resets trailing whitespace to para level" {
    const text = "a  ";
    var levels = [_]Level{ 1, 1, 1 };
    const classes = [_]BidiClass{ .on, .ws, .ws };
    adjustLevelsL1(&levels, &classes, text, LEVEL_LTR);
    try std.testing.expectEqual(@as(Level, 1), levels[0]);
    try std.testing.expectEqual(@as(Level, LEVEL_LTR), levels[1]);
    try std.testing.expectEqual(@as(Level, LEVEL_LTR), levels[2]);
}

test "reorderL2 reverses odd runs verbatim" {
    var line = ShapeLine{};
    const ranges = [_]VlRange{
        .{ .level = 0 },
        .{ .level = 1 },
        .{ .level = 1 },
        .{ .level = 0 },
    };
    const order = try line.reorder(std.testing.allocator, &ranges);
    defer std.testing.allocator.free(order);
    try std.testing.expectEqual(@as(usize, 4), order.len);
    try std.testing.expectEqual(@as(usize, 0), order[0].start);
    try std.testing.expectEqual(@as(usize, 2), order[1].start);
    try std.testing.expectEqual(@as(usize, 1), order[2].start);
    try std.testing.expectEqual(@as(usize, 3), order[3].start);
}

test "tab stops use floor like shape.rs" {
    var backend = CharmapAdapter{ .advance_em = 10 };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    // 'a' (10px) then tab with tab_width=8 spaces of 10px => stop at 80.
    try line.build(std.testing.allocator, backend.adapter(), &buf, "a\tb", &attrs, .basic, 8, .left_to_right);
    var total: f32 = 0;
    var tab_adv: f32 = 0;
    for (line.spans) |*s| {
        for (s.words) |*w| {
            for (w.glyphs) |*g| {
                if (g.end - g.start == 1 and "a\tb"[g.start] == '\t') tab_adv = g.x_advance;
                total += g.x_advance;
            }
        }
    }
    try std.testing.expectEqual(@as(f32, 70), tab_adv);
    try std.testing.expectEqual(@as(f32, 90), total);
}

test "ellipsis levels follow N1/N2" {
    var line = ShapeLine{ .rtl = false };
    const l = VlRange{ .level = LEVEL_LTR };
    const r = VlRange{ .level = LEVEL_RTL };
    try std.testing.expectEqual(LEVEL_LTR, line.ellipsisLevelBetween(&l, &l));
    try std.testing.expectEqual(LEVEL_LTR, line.ellipsisLevelBetween(&l, null));
    try std.testing.expectEqual(LEVEL_RTL, line.ellipsisLevelBetween(null, &r));
    try std.testing.expectEqual(LEVEL_LTR, line.ellipsisLevelBetween(null, null));
    line.rtl = true;
    try std.testing.expectEqual(LEVEL_RTL, line.ellipsisLevelBetween(null, null));
    // Mismatched neighbours fall back to the line direction.
    line.rtl = false;
    try std.testing.expectEqual(LEVEL_LTR, line.ellipsisLevelBetween(&l, &r));
}

test "ellipsis Start prepends, End appends, Middle splits" {
    var backend = CharmapAdapter{ .advance_em = 1.0 };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    try line.build(std.testing.allocator, backend.adapter(), &buf, "aaaa bbbb cccc", &attrs, .basic, 4, .left_to_right);

    var vl_end = VisualLine{};
    defer vl_end.deinit(std.testing.allocator);
    try line.layoutLine(std.testing.allocator, &vl_end, line.spans, 10, null, false, 25, .{ .end = .{ .lines = 1 } });
    try std.testing.expect(vl_end.ellipsized);
    try std.testing.expectEqual(ELLIPSIS_SPAN, vl_end.ranges.items[vl_end.ranges.items.len - 1].span);

    var vl_start = VisualLine{};
    defer vl_start.deinit(std.testing.allocator);
    try line.layoutLine(std.testing.allocator, &vl_start, line.spans, 10, null, false, 25, .{ .start = .{ .lines = 1 } });
    try std.testing.expect(vl_start.ellipsized);
    try std.testing.expectEqual(ELLIPSIS_SPAN, vl_start.ranges.items[0].span);

    var vl_mid = VisualLine{};
    defer vl_mid.deinit(std.testing.allocator);
    try line.layoutLine(std.testing.allocator, &vl_mid, line.spans, 10, null, false, 60, .{ .middle = .{ .lines = 1 } });
    try std.testing.expect(vl_mid.ellipsized);
    var found_ellipsis = false;
    for (vl_mid.ranges.items, 0..) |rr, i| {
        if (rr.span == ELLIPSIS_SPAN) {
            found_ellipsis = true;
            try std.testing.expect(i > 0);
            try std.testing.expect(i + 1 < vl_mid.ranges.items.len);
        }
    }
    try std.testing.expect(found_ellipsis);
    // Elided byte range covers the seam.
    const elided = try line.computeElidedByteRange(&vl_end, line.maxByteOffset());
    try std.testing.expect(elided != null);
    try std.testing.expect(elided.?[0] <= elided.?[1]);
}

test "wrap stability: unbounded width then relayout matches" {
    var backend = CharmapAdapter{ .advance_em = 10 };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    try line.build(std.testing.allocator, backend.adapter(), &buf, "aaa bbb ccc ddd", &attrs, .basic, 4, .left_to_right);

    const full = try line.layout(std.testing.allocator, 10, null, .word, .left, null, .disabled);
    defer freeLayoutLines(std.testing.allocator, full);
    try std.testing.expectEqual(@as(usize, 1), full.len);
    const w = full[0].w;

    const relaid = try line.layout(std.testing.allocator, 10, w, .word, .left, null, .disabled);
    defer freeLayoutLines(std.testing.allocator, relaid);
    try std.testing.expectEqual(full.len, relaid.len);
    try std.testing.expectEqual(full[0].glyphs.items.len, relaid[0].glyphs.items.len);

    // Narrower width wraps into more lines covering the same glyphs.
    const narrow = try line.layout(std.testing.allocator, 10, 70, .word, .left, null, .disabled);
    defer freeLayoutLines(std.testing.allocator, narrow);
    try std.testing.expect(narrow.len > 1);
    var count: usize = 0;
    for (narrow) |*l| count += l.glyphs.items.len;
    // Trailing blanks are excluded from wrapped lines; every non-blank glyph stays.
    try std.testing.expect(count >= full[0].glyphs.items.len - narrow.len);
}

test "reusable ShapeBuffer does not leak cached visual lines" {
    const alloc = std.testing.allocator;
    var backend = CharmapAdapter{ .advance_em = 1 };
    var buf = ShapeBuffer.init();
    defer buf.deinit(alloc);
    var line = ShapeLine{};
    defer line.deinit(alloc);
    var attrs = try testAttrsList(alloc);
    defer attrs.deinit();
    try line.build(alloc, backend.adapter(), &buf, "one two three four five six seven eight", &attrs, .basic, 4, .left_to_right);

    var out: std.ArrayList(LayoutLine) = .empty;
    defer {
        for (out.items) |*l| l.deinit();
        out.deinit(alloc);
    }
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        // Reusing the scratch buffer across layouts previously leaked
        // `VisualLine.ranges` because the cached pool was cleared without
        // deinit; `std.testing.allocator` fails this test on that leak.
        try line.layoutToBuffer(alloc, &buf, 10, 40, .word, .{ .none = {} }, null, &out, null, .disabled);
    }
    try std.testing.expect(out.items.len > 0);
}

test "empty line yields one empty LayoutLine" {
    var backend = CharmapAdapter{};
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    _ = defaults.with_metrics(.{ .font_size = 12, .line_height = 15 });
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    try line.build(std.testing.allocator, backend.adapter(), &buf, "", &attrs, .basic, 4, .left_to_right);
    const lines = try line.layout(std.testing.allocator, 12, null, .word, .left, null, .disabled);
    defer freeLayoutLines(std.testing.allocator, lines);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqual(@as(usize, 0), lines[0].glyphs.items.len);
    try std.testing.expectEqual(@as(?f32, 15), lines[0].line_height_opt);
}

test "run key skips defaults, clamps and relativizes" {
    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    var plain = Attrs.init(std.testing.allocator);
    defer plain.deinit();
    var bold = Attrs.init(std.testing.allocator);
    defer bold.deinit();
    bold.weight = Weight.bold;
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    try attrs.add_span(0, 2, &plain); // matches defaults: skipped
    try attrs.add_span(2, 100, &bold); // clamped to the run
    try attrs.add_span(50, 60, &bold); // outside: dropped
    var key = try buildRunKey(std.testing.allocator, "abcdef", &attrs, 1, 5);
    defer key.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("bcde", key.text);
    try std.testing.expectEqual(hashAttrs(&attrs.default_attrs), key.default_hash);
    try std.testing.expectEqual(@as(usize, 1), key.spans.len);
    try std.testing.expectEqual(@as(usize, 1), key.spans[0].start);
    try std.testing.expectEqual(@as(usize, 4), key.spans[0].end);
}

test "rebaseGlyphs round-trips cache store/hit offsets" {
    var glyphs = [_]ShapeGlyph{testGlyph(3, 4, 1)};
    try rebaseGlyphs(&glyphs, -3); // store: strip run position
    try std.testing.expectEqual(@as(usize, 0), glyphs[0].start);
    try rebaseGlyphs(&glyphs, 3); // hit: restore run position
    try std.testing.expectEqual(@as(usize, 3), glyphs[0].start);
    try std.testing.expectError(error.GlyphUnderflow, rebaseGlyphs(&glyphs, -4));
}

test "decorationMetrics fallbacks match shape.rs" {
    const m = decorationMetrics(null, null, 1000, 800);
    try std.testing.expectEqual(@as(f32, -0.125), m.underline.offset);
    try std.testing.expectEqual(@as(f32, 1.0 / 14.0), m.underline.thickness);
    try std.testing.expectEqual(@as(f32, 0.3), m.strikethrough.offset);
    try std.testing.expectEqual(@as(f32, 1.0 / 14.0), m.strikethrough.thickness);
    try std.testing.expectEqual(@as(f32, 0.8), m.ascent);
    const zero = decorationMetrics(null, null, 0, 800);
    try std.testing.expectEqual(@as(f32, 0), zero.ascent);
    const custom = decorationMetrics(.{ .offset = -100, .thickness = 50 }, .{ .offset = 200, .thickness = 40 }, 1000, 800);
    try std.testing.expectEqual(@as(f32, -0.1), custom.underline.offset);
    try std.testing.expectEqual(@as(f32, 0.05), custom.underline.thickness);
    try std.testing.expectEqual(@as(f32, 0.2), custom.strikethrough.offset);
}

test "overrideFakeItalic sets the flag only for synthetic italics" {
    const none: CacheKeyFlags = .{};
    const some: CacheKeyFlags = .{ .bits = 0b110 };
    try std.testing.expect(FLAG_FAKE_ITALIC.eql(overrideFakeItalic(none, false, .italic)));
    try std.testing.expect(FLAG_FAKE_ITALIC.eql(overrideFakeItalic(none, false, .oblique)));
    try std.testing.expect(none.eql(overrideFakeItalic(none, true, .italic)));
    try std.testing.expect(none.eql(overrideFakeItalic(none, false, .normal)));
    const merged = overrideFakeItalic(some, false, .italic);
    try std.testing.expectEqual(@as(u32, 0b110 | 1), merged.bits);
}

test "advanced run cache hits skip shaping and rebase offsets (shape.rs run cache)" {
    const t = std.testing;
    var backend = CharmapAdapter{};
    var cache = ShapeRunCache.init(t.allocator);
    defer cache.deinit();
    backend.test_run_cache = &cache;
    const adapter = backend.adapter();
    var attrs_list = try testAttrsList(t.allocator);
    defer attrs_list.deinit();
    var buf = ShapeBuffer.init();
    defer buf.deinit(t.allocator);
    const line = "abc def";

    // First run: shapes, stores run-relative glyphs.
    var out1: std.ArrayList(ShapeGlyph) = .empty;
    defer out1.deinit(t.allocator);
    try Shaping.advanced.run(t.allocator, adapter, &buf, &out1, line, &attrs_list, 0, line.len, false);
    try t.expect(backend.runs_shaped > 0);
    try t.expectEqual(@as(usize, 1), cache.len());
    try t.expect(out1.items.len > 0);

    // Second identical run: cache hit — no new shape, identical glyphs.
    var out2: std.ArrayList(ShapeGlyph) = .empty;
    defer out2.deinit(t.allocator);
    const shaped_before = backend.runs_shaped;
    try Shaping.advanced.run(t.allocator, adapter, &buf, &out2, line, &attrs_list, 0, line.len, false);
    try t.expectEqual(shaped_before, backend.runs_shaped);
    try t.expectEqual(out1.items.len, out2.items.len);
    for (out1.items, out2.items) |a, b| {
        try t.expectEqual(a.start, b.start);
        try t.expectEqual(a.end, b.end);
        try t.expectEqual(a.glyph_id, b.glyph_id);
        try t.expectEqual(a.x_advance, b.x_advance);
    }

    // Same run text at a different absolute offset: hit rebases +offset.
    const shifted_line = "Xabc def";
    var out3: std.ArrayList(ShapeGlyph) = .empty;
    defer out3.deinit(t.allocator);
    try Shaping.advanced.run(t.allocator, adapter, &buf, &out3, shifted_line, &attrs_list, 1, shifted_line.len, false);
    try t.expectEqual(shaped_before, backend.runs_shaped);
    try t.expectEqual(out1.items.len, out3.items.len);
    for (out1.items, out3.items) |a, b| {
        try t.expectEqual(a.start + 1, b.start);
        try t.expectEqual(a.end + 1, b.end);
        try t.expectEqual(a.glyph_id, b.glyph_id);
    }

    // Cleared cache: the next identical run shapes again.
    cache.clear();
    try t.expectEqual(@as(usize, 0), cache.len());
    var out4: std.ArrayList(ShapeGlyph) = .empty;
    defer out4.deinit(t.allocator);
    try Shaping.advanced.run(t.allocator, adapter, &buf, &out4, line, &attrs_list, 0, line.len, false);
    try t.expect(backend.runs_shaped > shaped_before);
    try t.expectEqual(@as(usize, 1), cache.len());
}

test "shapeSkipBasic repatches missing glyphs via Sans/Mono" {
    var backend = CharmapAdapter{
        .primary_missing = &[_]u21{'é'},
        .repatch_missing = &.{},
        .monospaced_primary = false,
    };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    // Explicit family name drives the Basic Sans/Mono repatch.
    defaults.family = .{ .name = "Test Family" };
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try shapeSkip(std.testing.allocator, backend.adapter(), &glyphs, "aé", &attrs, 0, 3);
    try std.testing.expectEqual(@as(usize, 2), glyphs.items.len);
    try std.testing.expect(glyphs.items[0].glyph_id != 0);
    // 'é' was missing in primary but rep patched from the Sans fallback.
    try std.testing.expect(glyphs.items[1].glyph_id != 0);
    try std.testing.expectEqual(SANS_FALLBACK_ID, glyphs.items[1].font_id);
}

test "adjustGlyphEnds LTR and RTL mirror shape.rs" {
    const mk = struct {
        fn g(start: usize) ShapeGlyph {
            return testGlyph(start, 99, 1);
        }
    };
    var ltr = [_]ShapeGlyph{ mk.g(0), mk.g(1), mk.g(1) };
    adjustGlyphEnds(&ltr, false);
    try std.testing.expectEqual(@as(usize, 1), ltr[0].end);
    try std.testing.expectEqual(@as(usize, 99), ltr[1].end);
    try std.testing.expectEqual(@as(usize, 99), ltr[2].end);
    var rtl = [_]ShapeGlyph{ mk.g(1), mk.g(1), mk.g(0) };
    adjustGlyphEnds(&rtl, true);
    try std.testing.expectEqual(@as(usize, 99), rtl[0].end);
    try std.testing.expectEqual(@as(usize, 99), rtl[1].end);
    try std.testing.expectEqual(@as(usize, 1), rtl[2].end);
}

test "collectScripts skips Common/Inherited/Latin/Unknown exactly" {
    var scripts: std.ArrayList(Script) = .empty;
    defer scripts.deinit(std.testing.allocator);
    // Latin, space, digit (Common), combining mark (Inherited) skipped; Han kept.
    try collectScripts(&scripts, std.testing.allocator, "Hi 1\xcc\x81\xe4\xb8\xad", 0, 9);
    try std.testing.expectEqual(@as(usize, 1), scripts.items.len);
    try std.testing.expectEqual(Script.han, scripts.items[0]);
    scripts.clearRetainingCapacity();
    try collectScripts(&scripts, std.testing.allocator, "plain", 0, 5);
    try std.testing.expectEqual(@as(usize, 0), scripts.items.len);
}

test "spliceFallback replaces exactly the missing range" {
    var backend = CharmapAdapter{
        .primary_missing = &[_]u21{'世'},
        .fallback_missing = &.{},
        .advance_em = 10,
    };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    // 'a' shapes in primary, '世' falls back, 'b' shapes in primary.
    try shapeRun(std.testing.allocator, backend.adapter(), &buf, &glyphs, "a\xe4\xb8\x96b", &attrs, 0, 5, false);
    try std.testing.expectEqual(@as(usize, 3), glyphs.items.len);
    try std.testing.expectEqual(PRIMARY_FONT_ID, glyphs.items[0].font_id);
    try std.testing.expectEqual(FALLBACK_FONT_ID, glyphs.items[1].font_id);
    try std.testing.expect(glyphs.items[1].glyph_id != 0);
    try std.testing.expectEqual(PRIMARY_FONT_ID, glyphs.items[2].font_id);
}

test "shapeRun forwards the run's weight to the adapter before shaping" {
    var charmap = CharmapAdapter{};
    const Recorder = struct {
        var last_weight: u16 = 0;
        fn setWeight(ptr: *anyopaque, weight: u16) void {
            _ = ptr;
            last_weight = weight;
        }
    };
    // Copy the charmap vtable and intercept only `set_weight`, so the rest of
    // the run exercises the normal charmap path.
    var vt = charmap.adapter().vtable.*;
    vt.set_weight = Recorder.setWeight;
    const adapter = ShapeAdapter{ .ptr = &charmap, .vtable = &vt };

    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    var bold = Attrs.init(std.testing.allocator);
    defer bold.deinit();
    bold.weight = Weight.bold;
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    try attrs.add_span(0, 3, &bold);

    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try shapeRun(std.testing.allocator, adapter, &buf, &glyphs, "abc", &attrs, 0, 3, false);
    try std.testing.expectEqual(@as(u16, 700), Recorder.last_weight);
    try std.testing.expectEqual(@as(usize, 3), glyphs.items.len);
}

test "shapeRun retries the primary once when its first load fails" {
    var charmap = CharmapAdapter{};
    const Flaky = struct {
        var font_for_calls: usize = 0;
        var shape_calls: usize = 0;
        fn shapeRun(ptr: *anyopaque, alloc: std.mem.Allocator, font: FontId, text: []const u8, rtl: bool, features: []const Feature) ShapeError![]ShapedRunGlyph {
            shape_calls += 1;
            if (font == PRIMARY_FONT_ID) return error.FontUnavailable;
            return CharmapAdapter.charmapShapeRun(ptr, alloc, font, text, rtl, features);
        }
        fn fontFor(ptr: *anyopaque, query: FontQuery) ?FontId {
            _ = ptr;
            _ = query;
            font_for_calls += 1;
            // First resolution: the broken primary. Second (after the failure
            // was negatively cached): the healthy fallback.
            return if (font_for_calls == 1) PRIMARY_FONT_ID else FALLBACK_FONT_ID;
        }
    };
    Flaky.font_for_calls = 0;
    Flaky.shape_calls = 0;
    var vt = charmap.adapter().vtable.*;
    vt.shape_run = Flaky.shapeRun;
    vt.font_for = Flaky.fontFor;
    const adapter = ShapeAdapter{ .ptr = &charmap, .vtable = &vt };

    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try shapeRun(std.testing.allocator, adapter, &buf, &glyphs, "abc", &attrs, 0, 3, false);
    try std.testing.expectEqual(@as(usize, 3), glyphs.items.len);
    // One failed attempt plus one successful retry, exactly one re-resolve.
    try std.testing.expectEqual(@as(usize, 2), Flaky.font_for_calls);
    try std.testing.expectEqual(@as(usize, 2), Flaky.shape_calls);
    for (glyphs.items) |g| {
        try std.testing.expectEqual(FALLBACK_FONT_ID, g.font_id);
        try std.testing.expect(g.glyph_id != 0);
    }
}

test "shapeRun returns the primary error when no alternative exists" {
    var charmap = CharmapAdapter{};
    const NoAlt = struct {
        var shape_calls: usize = 0;
        fn shapeRun(ptr: *anyopaque, alloc: std.mem.Allocator, font: FontId, text: []const u8, rtl: bool, features: []const Feature) ShapeError![]ShapedRunGlyph {
            _ = ptr;
            _ = alloc;
            _ = font;
            _ = text;
            _ = rtl;
            _ = features;
            shape_calls += 1;
            return error.FontUnavailable;
        }
        fn fontFor(ptr: *anyopaque, query: FontQuery) ?FontId {
            _ = ptr;
            _ = query;
            // The resolver keeps returning the same (failed) id: there is no
            // alternative, so the run must fail after exactly one attempt.
            return PRIMARY_FONT_ID;
        }
    };
    NoAlt.shape_calls = 0;
    var vt = charmap.adapter().vtable.*;
    vt.shape_run = NoAlt.shapeRun;
    vt.font_for = NoAlt.fontFor;
    const adapter = ShapeAdapter{ .ptr = &charmap, .vtable = &vt };

    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.FontUnavailable,
        shapeRun(std.testing.allocator, adapter, &buf, &glyphs, "abc", &attrs, 0, 3, false),
    );
    try std.testing.expectEqual(@as(usize, 1), NoAlt.shape_calls);
    try std.testing.expectEqual(@as(usize, 0), glyphs.items.len);
}

test "shapeRun skips a FontUnavailable fallback and reaches the next" {
    var charmap = CharmapAdapter{ .primary_missing = &[_]u21{'世'} };
    const FlakyFallback = struct {
        var shape_calls: usize = 0;
        fn shapeRun(ptr: *anyopaque, alloc: std.mem.Allocator, font: FontId, text: []const u8, rtl: bool, features: []const Feature) ShapeError![]ShapedRunGlyph {
            shape_calls += 1;
            if (font == FALLBACK_FONT_ID) return error.FontUnavailable;
            return CharmapAdapter.charmapShapeRun(ptr, alloc, font, text, rtl, features);
        }
        fn fallbackFor(ptr: *anyopaque, query: FontQuery, script: Script, attempt: usize) ?FontId {
            _ = ptr;
            _ = query;
            _ = script;
            return switch (attempt) {
                0 => FALLBACK_FONT_ID,
                1 => SANS_FALLBACK_ID,
                else => null,
            };
        }
    };
    FlakyFallback.shape_calls = 0;
    var vt = charmap.adapter().vtable.*;
    vt.shape_run = FlakyFallback.shapeRun;
    vt.fallback_for = FlakyFallback.fallbackFor;
    const adapter = ShapeAdapter{ .ptr = &charmap, .vtable = &vt };

    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    // 'a' shapes in the primary, '世' falls back, 'b' shapes in the primary.
    try shapeRun(std.testing.allocator, adapter, &buf, &glyphs, "a\xe4\xb8\x96b", &attrs, 0, 5, false);
    try std.testing.expectEqual(@as(usize, 3), glyphs.items.len);
    try std.testing.expectEqual(PRIMARY_FONT_ID, glyphs.items[0].font_id);
    // Fallback 0 (id 2) failed to load; fallback 1 (id 10) covered the glyph.
    try std.testing.expectEqual(SANS_FALLBACK_ID, glyphs.items[1].font_id);
    try std.testing.expect(glyphs.items[1].glyph_id != 0);
    try std.testing.expectEqual(PRIMARY_FONT_ID, glyphs.items[2].font_id);
}

test "note_fallback reports splice coverage per fallback attempt" {
    const alloc = std.testing.allocator;
    var charmap = CharmapAdapter{ .primary_missing = &[_]u21{ 'x', 'y' } };
    const NoteLog = struct {
        var calls: usize = 0;
        var covered_true: usize = 0;
        var last_font: FontId = 0;
        var last_covered: bool = false;
        fn note(_: *anyopaque, query: FontQuery, script: Script, font: FontId, covered: bool) void {
            _ = query;
            _ = script;
            calls += 1;
            last_font = font;
            last_covered = covered;
            if (covered) covered_true += 1;
        }
    };
    NoteLog.calls = 0;
    NoteLog.covered_true = 0;
    // Copy the charmap vtable and intercept only `note_fallback`, so the rest
    // of the run exercises the normal charmap path (including the no-op case,
    // covered by every other test that leaves the hook unset).
    var vt = charmap.adapter().vtable.*;
    vt.note_fallback = NoteLog.note;
    const adapter = ShapeAdapter{ .ptr = &charmap, .vtable = &vt };

    var buf = ShapeBuffer.init();
    defer buf.deinit(alloc);
    var attrs = try testAttrsList(alloc);
    defer attrs.deinit();
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(alloc);

    // Both codepoints are missing in the primary and covered by fallback id 2:
    // exactly one covering attempt is reported.
    try shapeRun(alloc, adapter, &buf, &glyphs, "xy", &attrs, 0, 2, false);
    try std.testing.expectEqual(@as(usize, 1), NoteLog.calls);
    try std.testing.expectEqual(@as(usize, 1), NoteLog.covered_true);
    try std.testing.expectEqual(FALLBACK_FONT_ID, NoteLog.last_font);
    try std.testing.expect(NoteLog.last_covered);
    for (glyphs.items) |g| try std.testing.expectEqual(FALLBACK_FONT_ID, g.font_id);

    // The fallback now misses the same codepoints too: the hook still fires
    // with covered=false before the scan exits, so a backend can trust a
    // later exhaustion as a full zero-coverage scan.
    charmap.fallback_missing = &[_]u21{ 'x', 'y' };
    NoteLog.calls = 0;
    NoteLog.covered_true = 0;
    glyphs.clearRetainingCapacity();
    try shapeRun(alloc, adapter, &buf, &glyphs, "xy", &attrs, 0, 2, false);
    try std.testing.expectEqual(@as(usize, 1), NoteLog.calls);
    try std.testing.expectEqual(@as(usize, 0), NoteLog.covered_true);
    try std.testing.expect(!NoteLog.last_covered);
    for (glyphs.items) |g| {
        try std.testing.expectEqual(PRIMARY_FONT_ID, g.font_id);
        try std.testing.expectEqual(@as(u16, 0), g.glyph_id);
    }
}

test "ellipsis falls back to dots when U+2026 is missing" {
    // Basic shaping has no fallback splicing, so a missing ellipsis in the
    // primary font triggers the "..." fallback (shape.rs:759-773). (With
    // Advanced shaping the fallback font would splice U+2026 instead.)
    var backend = CharmapAdapter{ .primary_missing = &[_]u21{0x2026} };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    var glyphs: std.ArrayList(ShapeGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try shapeEllipsis(std.testing.allocator, backend.adapter(), &buf, &glyphs, &attrs.default_attrs, .basic, false);
    try std.testing.expectEqual(@as(usize, 3), glyphs.items.len);
}

test "fitGlyphs and remainingContentExceeds units" {
    const mk = struct {
        fn g(w: f32) LineGlyph {
            return testGlyph(0, 1, w).pack(0);
        }
    };
    const gs = [_]LineGlyph{ mk.g(0.5), mk.g(0.5), mk.g(0.5) };
    var word_storage = [_]ShapeWord{.{ .blank = false, .glyphs = @constCast(&gs) }};
    const word = &word_storage[0];
    const fit = ShapeLine.fitGlyphs(word, .{ .font_size = 10 }, .{}, 0, 0, true, 0, 10, true);
    // Two 5px glyphs fit in 10px.
    try std.testing.expectEqual(@as(usize, 2), fit.end);
    try std.testing.expectEqual(@as(f32, 10), fit.w);
    var span_storage = [_]ShapeSpan{.{ .level = LEVEL_LTR, .words = &word_storage }};
    // Remaining content after word 0 in a 1-word span: nothing exceeds.
    try std.testing.expect(!ShapeLine.remainingContentExceeds(&span_storage, .{ .font_size = 10 }, 0, 0, 1, 0, .forward, true, 0, 1, 0.1));
    // A second wide word makes the remainder exceed a tiny threshold.
    const gs2 = [_]LineGlyph{mk.g(2.0)};
    var words2 = [_]ShapeWord{ word_storage[0], .{ .blank = false, .glyphs = @constCast(&gs2) } };
    var spans2 = [_]ShapeSpan{.{ .level = LEVEL_LTR, .words = &words2 }};
    try std.testing.expect(ShapeLine.remainingContentExceeds(&spans2, .{ .font_size = 10 }, 0, 0, 2, 0, .forward, true, 0, 1, 1.0));
}

test "align and justify affect line widths" {
    var backend = CharmapAdapter{ .advance_em = 10 };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    try line.build(std.testing.allocator, backend.adapter(), &buf, "aa bb", &attrs, .basic, 4, .left_to_right);
    const left = try line.layout(std.testing.allocator, 10, null, .word, .left, null, .disabled);
    defer freeLayoutLines(std.testing.allocator, left);
    const justified = try line.layout(std.testing.allocator, 10, null, .word, .justified, null, .disabled);
    defer freeLayoutLines(std.testing.allocator, justified);
    try std.testing.expectEqual(@as(usize, 1), left.len);
    try std.testing.expectEqual(@as(f32, 500), left[0].w);
    // Justified single line keeps natural width (last line is not stretched).
    try std.testing.expectEqual(left[0].w, justified[0].w);
}

test "mono match and hinting round advances" {
    var backend = CharmapAdapter{ .advance_em = 0.55, .monospaced_primary = true };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var attrs = try testAttrsList(std.testing.allocator);
    defer attrs.deinit();
    try line.build(std.testing.allocator, backend.adapter(), &buf, "ab", &attrs, .basic, 4, .left_to_right);
    const hinted = try line.layout(std.testing.allocator, 10, null, .none, .left, 10.0, .enabled);
    defer freeLayoutLines(std.testing.allocator, hinted);
    try std.testing.expectEqual(@as(usize, 1), hinted.len);
    // 5.5px advances round to monospace 10px under hinting.
    for (hinted[0].glyphs.items) |gg| {
        try std.testing.expectEqual(@as(f32, 10.0), gg.w);
    }
}

test "line build and layout free everything when any allocation fails" {
    const run = struct {
        fn f(alloc: std.mem.Allocator, attrs: *const AttrsList) !void {
            var backend = CharmapAdapter{ .advance_em = 1 };
            var buf = ShapeBuffer.init();
            defer buf.deinit(alloc);
            var line = ShapeLine{};
            defer line.deinit(alloc);
            var out: std.ArrayList(LayoutLine) = .empty;
            defer {
                for (out.items) |*l| l.deinit();
                out.deinit(alloc);
            }
            // Twice, so the reuse paths fail as well.
            for ([_]f32{ 40, 70 }) |width| {
                try line.build(alloc, backend.adapter(), &buf, "one two \u{05D0}\u{05D1} three four", attrs, .basic, 4, .auto);
                try line.layoutToBuffer(alloc, &buf, 10, width, .word, .{ .none = {} }, null, &out, null, .disabled);
            }
        }
    }.f;
    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    var big = Attrs.init(std.testing.allocator);
    defer big.deinit();
    _ = big.with_metrics(.{ .font_size = 20, .line_height = 30 });
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    try attrs.add_span(4, 8, &big);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{&attrs});
}

test "a span's own font size changes its glyphs' widths and nothing else's" {
    var backend = CharmapAdapter{ .advance_em = 1 };
    var buf = ShapeBuffer.init();
    defer buf.deinit(std.testing.allocator);
    var line = ShapeLine{};
    defer line.deinit(std.testing.allocator);
    var defaults = Attrs.init(std.testing.allocator);
    defer defaults.deinit();
    var big = Attrs.init(std.testing.allocator);
    defer big.deinit();
    _ = big.with_metrics(.{ .font_size = 20, .line_height = 30 });
    var attrs = try AttrsList.init(std.testing.allocator, &defaults);
    defer attrs.deinit();
    try attrs.add_span(2, 4, &big);
    try line.build(std.testing.allocator, backend.adapter(), &buf, "a bb c", &attrs, .basic, 4, .left_to_right);
    const lines = try line.layout(std.testing.allocator, 10, 60, .word, .left, null, .disabled);
    defer freeLayoutLines(std.testing.allocator, lines);
    // "a bb" is 10 + 10 + 40, so "c" wraps.
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqual(@as(?f32, 30), lines[0].line_height_opt);
    try std.testing.expectEqual(@as(?f32, null), lines[1].line_height_opt);
    for (lines[0].glyphs.items, [_]f32{ 10, 10, 20, 20 }) |g, w| {
        try std.testing.expectEqual(w, g.w);
        try std.testing.expectEqual(w, g.style.font_size);
    }
    try std.testing.expectEqual(@as(f32, 10), lines[1].glyphs.items[0].w);
}
