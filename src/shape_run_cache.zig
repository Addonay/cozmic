//! Port of cosmic-text `shape_run_cache.rs` (49 lines).
//!
//! Key equality is canonical: entries keep `attrs.AttrsOwned` copies and
//! compare them with `AttrsOwned.eql`, mirroring
//! `ShapeRunKey { text, default_attrs, attrs_spans }`
//! (shape_run_cache.rs:9-13).
//!
//! A hit reproduces every field of the `shape.ShapeGlyph`s that went in, but
//! they are stored smaller: a document has thousands of entries and only a few
//! distinct default attrs and glyph styles, so those are kept once and shared.
//! This creates a mutual import with `shape.zig` (which needs this module for
//! the adapter seam); Zig resolves it because neither type depends on the
//! other at comptime.
//!
//! Verbatim semantics preserved from `ShapeRunCache`:
//! - `get` stamps the entry with the current age and returns it (`None` miss).
//! - `insert` stamps the entry with the current age (overwrites on key clash).
//! - `trim(keep)` retains entries with `age + keep >= now`, then bumps `now`.
//! - `clear` drops everything while keeping the backing allocation (used by
//!   cold-cache measurements and corpus resets; upstream has no equivalent).

const std = @import("std");
const attrs = @import("attrs.zig");

/// A shaped glyph as stored; `ShapeRunCache.unpack` restores the full one.
pub const CachedGlyph = shape.LineGlyph;
const shape = @import("shape.zig");
const ShapeGlyph = shape.ShapeGlyph;
const ShapeStyle = shape.ShapeStyle;

/// Borrowed non-default attrs span: run-relative range plus borrowed attrs.
/// Mirrors `(Range<usize>, &AttrsOwned)` in `ShapeRunKey` (shape_run_cache.rs:12).
pub const AttrSpan = struct {
    start: usize,
    end: usize,
    attrs: *const attrs.AttrsOwned,
};

/// Borrowed lookup key: run text, direction, default attrs, and non-default
/// spans.
///
/// Direction is part of the key, unlike upstream's `ShapeRunKey`
/// (shape_run_cache.rs:9-13). `shape_run_cached` receives `span_rtl` and HarfBuzz
/// returns visually reversed runs with descending cluster offsets for RTL, so a
/// key that ignored it could hand LTR output back for an RTL request. Upstream's
/// cache is default-off and inherits the same gap; here the cache is on by
/// default, which makes it reachable in normal use.
pub const KeyRef = struct {
    text: []const u8,
    default_attrs: *const attrs.AttrsOwned,
    spans: []const AttrSpan,
    /// Whether the run was shaped right-to-left.
    rtl: bool,

    pub fn hash(self: *const KeyRef) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(self.text);
        h.update(&[_]u8{@intFromBool(self.rtl)});
        self.default_attrs.hash(&h);
        const span_len: u64 = self.spans.len;
        h.update(std.mem.asBytes(&span_len));
        for (self.spans) |sp| {
            const st: u64 = sp.start;
            const en: u64 = sp.end;
            h.update(std.mem.asBytes(&st));
            h.update(std.mem.asBytes(&en));
            sp.attrs.hash(&h);
        }
        return h.final();
    }
};

/// One owned non-default span: run-relative range plus owned attrs.
const OwnedAttrSpan = struct {
    start: usize,
    end: usize,
    attrs: attrs.AttrsOwned,
};

/// End of an index list.
const none = std.math.maxInt(u32);

/// Values many entries share, stored once and reference counted. Entries hold
/// indices, which stay valid until the last reference goes.
fn Interned(comptime T: type) type {
    return struct {
        const Self = @This();
        const Item = struct { value: T, refs: u32 };

        items: std.ArrayList(Item) = .empty,
        /// Released indices, ready for reuse.
        free: std.ArrayList(u32) = .empty,
        last: u32 = 0,

        /// How many items a lookup compares before storing a duplicate, which
        /// keeps inserts O(1) when there are many distinct values.
        const window = 32;

        fn find(self: *Self, value: *const T) ?u32 {
            const items = self.items.items;
            if (self.last < items.len and items[self.last].refs > 0 and items[self.last].value.eql(value)) return self.last;
            var i = items.len;
            const stop = i -| window;
            while (i > stop) {
                i -= 1;
                if (items[i].refs > 0 and items[i].value.eql(value)) {
                    self.last = @intCast(i);
                    return self.last;
                }
            }
            return null;
        }

        /// Room for `count` more `put`s and for every index to be released.
        fn reserve(self: *Self, allocator: std.mem.Allocator, count: usize) !void {
            try self.items.ensureUnusedCapacity(allocator, count);
            try self.free.ensureTotalCapacity(allocator, self.items.items.len + count);
        }

        /// Store `value` with one reference; needs reserved room.
        fn put(self: *Self, value: T) u32 {
            const index: u32 = self.free.pop() orelse blk: {
                _ = self.items.addOneAssumeCapacity();
                break :blk @intCast(self.items.items.len - 1);
            };
            self.items.items[index] = .{ .value = value, .refs = 1 };
            self.last = index;
            return index;
        }

        /// Drop one reference; the value is returned when it was the last.
        fn release(self: *Self, index: u32) ?T {
            const item = &self.items.items[index];
            item.refs -= 1;
            if (item.refs > 0) return null;
            self.free.appendAssumeCapacity(index);
            return item.value;
        }

        fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.items.deinit(allocator);
            self.free.deinit(allocator);
        }
    };
}

/// One entry. Its glyphs and then its key text share one allocation.
const Slot = struct {
    hash: u64 = 0,
    age: u64 = 0,
    data: [*]align(@alignOf(CachedGlyph)) u8 = undefined,
    glyph_len: u32 = 0,
    text_len: u32 = 0,
    /// Owned; empty for runs in plain default attrs, which are most of them.
    spans: []OwnedAttrSpan = &.{},
    /// Index into `ShapeRunCache.attrs_pool`.
    default_attrs: u32 = 0,
    lru_prev: u32 = none,
    /// Next least recently used, or next free when not `occupied`.
    lru_next: u32 = none,
    rtl: bool = false,
    occupied: bool = false,

    fn dataLen(glyph_len: usize, text_len: usize) usize {
        return glyph_len * @sizeOf(CachedGlyph) + text_len;
    }

    fn glyphs(self: *const Slot) []CachedGlyph {
        const first: [*]CachedGlyph = @ptrCast(self.data);
        return first[0..self.glyph_len];
    }

    fn text(self: *const Slot) []u8 {
        return self.data[dataLen(self.glyph_len, 0)..][0..self.text_len];
    }

    /// Approximate retained bytes, charged against the cache's byte budget.
    fn bytes(self: *const Slot) usize {
        return @sizeOf(Slot) + dataLen(self.glyph_len, self.text_len) +
            self.spans.len * @sizeOf(OwnedAttrSpan);
    }

    fn matches(self: *const Slot, pool: *const Interned(attrs.AttrsOwned), key: *const KeyRef) bool {
        if (!std.mem.eql(u8, self.text(), key.text)) return false;
        if (self.rtl != key.rtl) return false;
        if (!pool.items.items[self.default_attrs].value.eql(key.default_attrs)) return false;
        if (self.spans.len != key.spans.len) return false;
        for (self.spans, key.spans) |*x, *y| {
            if (x.start != y.start or x.end != y.end) return false;
            if (!x.attrs.eql(y.attrs)) return false;
        }
        return true;
    }
};

const SlotIndexCtx = struct {
    slots: []const Slot,

    pub fn hash(ctx: @This(), slot_idx: u32) u64 {
        return ctx.slots[slot_idx].hash;
    }

    pub fn eql(ctx: @This(), a: u32, b: u32) bool {
        // `insert` looks its key up first, so two slots never hold equal keys.
        _ = ctx;
        return a == b;
    }
};

const KeyRefAdapter = struct {
    slots: []const Slot,
    pool: *const Interned(attrs.AttrsOwned),
    key_hash: u64,

    pub fn hash(ctx: @This(), _: *const KeyRef) u64 {
        return ctx.key_hash;
    }

    pub fn eql(ctx: @This(), key: *const KeyRef, slot_idx: u32) bool {
        const slot = &ctx.slots[slot_idx];
        return slot.hash == ctx.key_hash and slot.matches(ctx.pool, key);
    }
};

/// O(1) HashMap + O(1) intrusive doubly-linked LRU shaped-run cache.
///
/// Lookups (`get`) are O(1) and allocation-free via borrowed `KeyRef`.
/// Evictions (`enforceBudget`) pop the LRU tail in O(1), and age-window
/// pruning (`trim`) runs in O(N) with zero memmoves.
pub const ShapeRunCache = struct {
    allocator: std.mem.Allocator,
    /// Monotonic clock. `get`/`insert` stamp entries with `now`; `trim`
    /// retains `entry.age + keep >= now` and then bumps `now` (shape_run_cache.rs:37-42).
    now: u64 = 0,
    slots: std.ArrayList(Slot) = .empty,
    index: std.HashMapUnmanaged(u32, void, SlotIndexCtx, 80) = .empty,
    live_count: usize = 0,
    free_head: u32 = none,
    attrs_pool: Interned(attrs.AttrsOwned) = .{},
    /// What `CachedGlyph.style` indexes; see `unpack`.
    style_pool: Interned(ShapeStyle) = .{},
    /// Intrusive LRU list: `lru_head` = most recently used, `lru_tail` = least recently used.
    lru_head: u32 = none,
    lru_tail: u32 = none,
    /// Sum of `Slot.bytes()` across occupied slots.
    bytes: usize = 0,
    /// Count and byte ceilings applied by `enforceBudget`. The count has to fit
    /// a real document's unique word runs (hello/moby carry 2-8k of them); the
    /// bytes bound documents of long unique runs, which the count does not.
    max_entries: usize = 16384,
    max_bytes: usize = 16 * 1024 * 1024,

    pub fn init(allocator: std.mem.Allocator) ShapeRunCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ShapeRunCache) void {
        self.clear();
        self.index.deinit(self.allocator);
        self.slots.deinit(self.allocator);
        self.attrs_pool.deinit(self.allocator);
        self.style_pool.deinit(self.allocator);
    }

    /// Drop every entry while keeping backing allocations.
    pub fn clear(self: *ShapeRunCache) void {
        for (self.slots.items) |*s| {
            if (s.occupied) self.freeContents(s);
        }
        self.slots.clearRetainingCapacity();
        self.index.clearRetainingCapacity();
        self.live_count = 0;
        self.free_head = none;
        self.lru_head = none;
        self.lru_tail = none;
        self.bytes = 0;
    }

    pub fn len(self: *const ShapeRunCache) usize {
        return self.live_count;
    }

    /// Approximate retained bytes across all entries.
    pub fn bytesUsed(self: *const ShapeRunCache) usize {
        return self.bytes;
    }

    pub fn currentAge(self: *const ShapeRunCache) u64 {
        return self.now;
    }

    fn unlinkLru(self: *ShapeRunCache, idx: u32) void {
        const s = &self.slots.items[idx];
        if (s.lru_prev != none) {
            self.slots.items[s.lru_prev].lru_next = s.lru_next;
        } else {
            self.lru_head = s.lru_next;
        }
        if (s.lru_next != none) {
            self.slots.items[s.lru_next].lru_prev = s.lru_prev;
        } else {
            self.lru_tail = s.lru_prev;
        }
        s.lru_prev = none;
        s.lru_next = none;
    }

    fn pushLruFront(self: *ShapeRunCache, idx: u32) void {
        const s = &self.slots.items[idx];
        s.lru_prev = none;
        s.lru_next = self.lru_head;
        if (self.lru_head != none) {
            self.slots.items[self.lru_head].lru_prev = idx;
        } else {
            self.lru_tail = idx;
        }
        self.lru_head = idx;
    }

    fn touchLru(self: *ShapeRunCache, idx: u32) void {
        if (self.lru_head == idx) return;
        self.unlinkLru(idx);
        self.pushLruFront(idx);
    }

    fn findSlot(self: *const ShapeRunCache, key: *const KeyRef, key_hash: u64) ?u32 {
        if (self.live_count == 0) return null;
        return self.index.getKeyAdapted(key, KeyRefAdapter{
            .slots = self.slots.items,
            .pool = &self.attrs_pool,
            .key_hash = key_hash,
        });
    }

    /// Get cache item in O(1), updating age and LRU position if found. The
    /// slice is borrowed until the next `insert`, `trim` or eviction.
    pub fn get(self: *ShapeRunCache, key: *const KeyRef) ?[]const CachedGlyph {
        if (self.live_count == 0) return null;
        const h = key.hash();
        const idx = self.findSlot(key, h) orelse return null;
        self.slots.items[idx].age = self.now;
        self.touchLru(idx);
        return self.slots.items[idx].glyphs();
    }

    /// The full form of a glyph from `get`.
    pub fn unpack(self: *const ShapeRunCache, glyph: *const CachedGlyph) ShapeGlyph {
        return glyph.unpack(&self.style_pool.items.items[glyph.style].value);
    }

    fn cloneSpans(self: *ShapeRunCache, spans: []const AttrSpan) ![]OwnedAttrSpan {
        const copy = try self.allocator.alloc(OwnedAttrSpan, spans.len);
        errdefer self.allocator.free(copy);
        var initialized: usize = 0;
        errdefer for (copy[0..initialized]) |*span| span.attrs.deinit();
        for (spans, copy) |*from, *to| {
            to.* = .{ .start = from.start, .end = from.end, .attrs = try from.attrs.clone_with(self.allocator) };
            initialized += 1;
        }
        return copy;
    }

    /// Insert cache item with current age, copying key and glyphs. Glyph
    /// offsets are run-relative. Replaces any existing entry for `key`.
    pub fn insert(self: *ShapeRunCache, key: *const KeyRef, glyphs: []const ShapeGlyph) !void {
        const h = key.hash();
        if (self.findSlot(key, h)) |idx| self.releaseSlot(idx);

        // Everything that can fail comes first; the rest only commits.
        const data = try self.allocator.alignedAlloc(
            u8,
            .of(CachedGlyph),
            // Never zero, so `data` is always a real allocation.
            @max(Slot.dataLen(glyphs.len, key.text.len), 1),
        );
        errdefer self.allocator.free(data);
        const spans = try self.cloneSpans(key.spans);
        errdefer {
            for (spans) |*span| span.attrs.deinit();
            self.allocator.free(spans);
        }
        var style_runs: usize = 0;
        for (glyphs, 0..) |*g, i| {
            if (i == 0 or !g.style().eql(&glyphs[i - 1].style())) style_runs += 1;
        }
        try self.style_pool.reserve(self.allocator, style_runs);
        try self.attrs_pool.reserve(self.allocator, 1);
        try self.index.ensureUnusedCapacityContext(self.allocator, 1, .{ .slots = self.slots.items });
        if (self.free_head == none) try self.slots.ensureUnusedCapacity(self.allocator, 1);
        const known_attrs = self.attrs_pool.find(key.default_attrs);
        const attrs_index = if (known_attrs) |i| blk: {
            self.attrs_pool.items.items[i].refs += 1;
            break :blk i;
        } else self.attrs_pool.put(try key.default_attrs.clone_with(self.allocator));

        const idx: u32 = if (self.free_head != none) blk: {
            const head = self.free_head;
            self.free_head = self.slots.items[head].lru_next;
            break :blk head;
        } else blk: {
            _ = self.slots.addOneAssumeCapacity();
            break :blk @intCast(self.slots.items.len - 1);
        };
        const s = &self.slots.items[idx];
        s.* = .{
            .hash = h,
            .age = self.now,
            .data = data.ptr,
            .glyph_len = @intCast(glyphs.len),
            .text_len = @intCast(key.text.len),
            .spans = spans,
            .default_attrs = attrs_index,
            .rtl = key.rtl,
            .occupied = true,
        };
        @memcpy(s.text(), key.text);
        var style: ShapeStyle = undefined;
        var style_index: u32 = 0;
        for (glyphs, s.glyphs(), 0..) |*g, *out, i| {
            const next = g.style();
            // One reference per run of equal styles, mirrored by
            // `freeContents`. A run that repeats the previous index cannot
            // happen: equal neighbours are one run.
            if (i == 0 or !next.eql(&style)) {
                if (self.style_pool.find(&next)) |found| {
                    self.style_pool.items.items[found].refs += 1;
                    style_index = found;
                } else {
                    style_index = self.style_pool.put(next);
                }
                style = next;
            }
            out.* = g.pack(style_index);
        }
        self.index.putAssumeCapacityNoClobberContext(idx, {}, .{ .slots = self.slots.items });
        self.pushLruFront(idx);
        self.live_count += 1;
        self.bytes += s.bytes();
    }

    /// Free what an occupied slot owns, leaving it unoccupied.
    fn freeContents(self: *ShapeRunCache, s: *Slot) void {
        var previous: u32 = none;
        for (s.glyphs()) |*g| {
            if (g.style != previous) _ = self.style_pool.release(g.style);
            previous = g.style;
        }
        if (self.attrs_pool.release(s.default_attrs)) |value| {
            var owned = value;
            owned.deinit();
        }
        for (s.spans) |*span| span.attrs.deinit();
        self.allocator.free(s.spans);
        self.allocator.free(s.data[0..@max(Slot.dataLen(s.glyph_len, s.text_len), 1)]);
        s.occupied = false;
    }

    fn releaseSlot(self: *ShapeRunCache, idx: u32) void {
        const removed = self.index.removeContext(idx, SlotIndexCtx{ .slots = self.slots.items });
        std.debug.assert(removed);
        self.unlinkLru(idx);
        const s = &self.slots.items[idx];
        self.bytes -= s.bytes();
        self.freeContents(s);
        s.lru_next = self.free_head;
        self.free_head = idx;
        self.live_count -= 1;
    }

    /// Evict least-recently-used entries in O(1) per eviction until both budgets hold.
    pub fn enforceBudget(self: *ShapeRunCache) void {
        while (self.live_count > 1 and
            (self.live_count > self.max_entries or self.bytes > self.max_bytes))
        {
            self.releaseSlot(self.lru_tail);
        }
    }

    /// Remove anything older than `keep` ages in O(N), then bump the clock.
    pub fn trim(self: *ShapeRunCache, keep: u64) void {
        var i: usize = 0;
        while (i < self.slots.items.len) : (i += 1) {
            const s = &self.slots.items[i];
            if (s.occupied and s.age + keep < self.now) {
                self.releaseSlot(@intCast(i));
            }
        }
        self.now += 1;
    }
};

/// Borrowed key holder for tests: owns a default `AttrsOwned` and hands out
/// `KeyRef`s borrowing it.
const TestKey = struct {
    default_attrs: attrs.AttrsOwned,

    fn init() !TestKey {
        var scratch = attrs.Attrs.init(std.testing.allocator);
        defer scratch.deinit();
        return .{
            .default_attrs = try attrs.AttrsOwned.from_attrs(std.testing.allocator, &scratch),
        };
    }

    fn deinit(self: *TestKey) void {
        self.default_attrs.deinit();
    }

    fn ref(self: *TestKey, text: []const u8, spans: []const AttrSpan) KeyRef {
        return .{ .text = text, .default_attrs = &self.default_attrs, .spans = spans, .rtl = false };
    }

    /// Mutable view for tests that need to vary one key field per call.
    fn refRtl(self: *TestKey, text: []const u8, spans: []const AttrSpan) KeyRef {
        return .{ .text = text, .default_attrs = &self.default_attrs, .spans = spans, .rtl = true };
    }
};

fn testGlyphs() [1]ShapeGlyph {
    return [_]ShapeGlyph{testGlyph(0, 5, 42, 0.6)};
}

/// Test glyph literal helper: fills the full `ShapeGlyph` fields the cache
/// takes, with the identity fields under test supplied explicitly.
fn testGlyph(start: usize, end: usize, glyph_id: u16, x_advance: f32) ShapeGlyph {
    return .{
        .start = start,
        .end = end,
        .x_advance = x_advance,
        .y_advance = 0,
        .x_offset = 0,
        .y_offset = 0,
        .ascent = 0,
        .descent = 0,
        .font_id = 0,
        .font_weight = attrs.Weight.normal,
        .glyph_id = glyph_id,
    };
}

test "get misses on empty cache" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    try std.testing.expect(c.get(&tk.ref("hello", &.{})) == null);
    try std.testing.expectEqual(@as(usize, 0), c.len());
}

test "insert then get hits and stamps age" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    const glyphs = testGlyphs();
    try c.insert(&tk.ref("hello", &.{}), &glyphs);
    try std.testing.expectEqual(@as(u64, 0), c.currentAge());
    const hit = c.get(&tk.ref("hello", &.{}));
    try std.testing.expect(hit != null);
    try std.testing.expectEqual(@as(usize, 1), hit.?.len);
    try std.testing.expectEqual(@as(u16, 42), hit.?[0].glyph_id);
    // Distinct text misses.
    try std.testing.expect(c.get(&tk.ref("world", &.{})) == null);
}

test "insert overwrites existing key" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    const g1 = [_]ShapeGlyph{testGlyph(0, 1, 1, 0.5)};
    const g2 = [_]ShapeGlyph{ testGlyph(0, 1, 2, 0.5), testGlyph(1, 2, 3, 0.5) };
    try c.insert(&tk.ref("ab", &.{}), &g1);
    try c.insert(&tk.ref("ab", &.{}), &g2);
    try std.testing.expectEqual(@as(usize, 1), c.len());
    const hit = c.get(&tk.ref("ab", &.{})).?;
    try std.testing.expectEqual(@as(usize, 2), hit.len);
    try std.testing.expectEqual(@as(u16, 2), hit[0].glyph_id);
}

test "trim retains age+keep>=now then bumps clock" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    const g = [_]ShapeGlyph{testGlyph(0, 1, 9, 1.0)};
    try c.insert(&tk.ref("a", &.{}), &g); // stamped age 0, now 0
    c.trim(0); // 0+0>=0 retain; now -> 1
    try std.testing.expectEqual(@as(usize, 1), c.len());
    try std.testing.expectEqual(@as(u64, 1), c.currentAge());
    c.trim(0); // 0+0>=1 evict; now -> 2
    try std.testing.expectEqual(@as(usize, 0), c.len());
    try std.testing.expect(c.get(&tk.ref("a", &.{})) == null);
}

test "get refreshes entry so trim keeps it" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    const g = [_]ShapeGlyph{testGlyph(0, 1, 9, 1.0)};
    try c.insert(&tk.ref("a", &.{}), &g); // age 0
    c.trim(5); // retain; now -> 1
    _ = c.get(&tk.ref("a", &.{})); // bump entry to age 1
    c.trim(0); // 1+0>=1 retain; now -> 2
    try std.testing.expectEqual(@as(usize, 1), c.len());
    c.trim(0); // 1+0>=2 evict
    try std.testing.expectEqual(@as(usize, 0), c.len());
}

test "keys distinguish default attrs, spans, and compare by content" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    var tk_bold = try TestKey.init();
    defer tk_bold.deinit();
    tk_bold.default_attrs.weight = attrs.Weight.bold;
    // A separately-created, equal default attrs must still hit.
    var tk_same = try TestKey.init();
    defer tk_same.deinit();

    var span_scratch = attrs.Attrs.init(std.testing.allocator);
    defer span_scratch.deinit();
    span_scratch.weight = attrs.Weight.bold;
    var owned_span = try attrs.AttrsOwned.from_attrs(std.testing.allocator, &span_scratch);
    defer owned_span.deinit();
    const spans = [_]AttrSpan{.{ .start = 0, .end = 1, .attrs = &owned_span }};

    const g = [_]ShapeGlyph{testGlyph(0, 1, 1, 1.0)};
    try c.insert(&tk.ref("a", &.{}), &g);
    try std.testing.expect(c.get(&tk_bold.ref("a", &.{})) == null);
    try std.testing.expect(c.get(&tk.ref("a", &spans)) == null);
    try std.testing.expect(c.get(&tk_same.ref("a", &.{})) != null);
}

test "enforceBudget bounds the entry count during a cold burst" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    c.max_entries = 64;
    var tk = try TestKey.init();
    defer tk.deinit();
    const g = [_]ShapeGlyph{testGlyph(0, 1, 1, 0.5)};
    var text: [32]u8 = undefined;
    // Every insert shares one age, which is exactly the case the old
    // `trim(run_cache_max / 2)` policy failed to bound.
    for (0..17_000) |i| {
        try c.insert(&tk.ref(try std.fmt.bufPrint(&text, "run-{d}", .{i}), &.{}), &g);
        c.enforceBudget();
    }
    try std.testing.expect(c.len() <= 64);
    try std.testing.expectEqual(@as(usize, 64), c.len());
}

test "enforceBudget bounds retained bytes for long runs" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    // Entry budget deliberately generous so only the byte budget can fire.
    c.max_entries = 100_000;
    c.max_bytes = 256 * 1024;
    var tk = try TestKey.init();
    defer tk.deinit();

    var text: [4096]u8 = undefined;
    const long_run = text[0..4000];
    @memset(long_run, 'x');
    var glyphs: [512]ShapeGlyph = undefined;
    for (&glyphs, 0..) |*g, i| g.* = testGlyph(i, i + 1, 1, 0.5);

    for (0..200) |i| {
        // Unique key per iteration: same bytes, different leading digit.
        long_run[0] = @truncate('a' + @as(u8, @intCast(i % 26)));
        try c.insert(&tk.ref(long_run, &.{}), &glyphs);
        c.enforceBudget();
        try std.testing.expect(c.bytesUsed() <= c.max_bytes);
    }
    // A long-run working set must still be able to hold something.
    try std.testing.expect(c.len() >= 1);
    try std.testing.expect(c.len() < 200);
}

test "enforceBudget keeps a repeatedly used run resident" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    c.max_entries = 8;
    var tk = try TestKey.init();
    defer tk.deinit();
    var hot: [32]u8 = undefined;
    var cold: [32]u8 = undefined;
    const hot_text = try std.fmt.bufPrint(&hot, "hot", .{});
    const hot_glyphs = [_]ShapeGlyph{testGlyph(0, 3, 42, 0.5)};
    try c.insert(&tk.ref(hot_text, &.{}), &hot_glyphs);

    for (0..200) |i| {
        const cold_text = try std.fmt.bufPrint(&cold, "cold-{d}", .{i});
        try c.insert(&tk.ref(cold_text, &.{}), &hot_glyphs);
        c.enforceBudget();
        // Touching the hot run refreshes its recency, so it outranks the churn.
        _ = c.get(&tk.ref(hot_text, &.{}));
    }
    try std.testing.expect(c.len() <= 8);
    try std.testing.expect(c.get(&tk.ref(hot_text, &.{})) != null);
}

test "byte accounting stays consistent across insert, trim and clear" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    const g = [_]ShapeGlyph{testGlyph(0, 1, 1, 0.5)};
    try std.testing.expectEqual(@as(usize, 0), c.bytesUsed());
    try c.insert(&tk.ref("a", &.{}), &g);
    const one = c.bytesUsed();
    try std.testing.expect(one > 0);
    // Overwriting the same key must not double-count.
    try c.insert(&tk.ref("a", &.{}), &g);
    try std.testing.expectEqual(one, c.bytesUsed());
    try c.insert(&tk.ref("b", &.{}), &g);
    try std.testing.expectEqual(2 * one, c.bytesUsed());
    c.trim(0);
    c.trim(0); // evicts both, age 0 < now 2
    try std.testing.expectEqual(@as(usize, 0), c.bytesUsed());
    try c.insert(&tk.ref("c", &.{}), &g);
    try std.testing.expectEqual(one, c.bytesUsed());
    c.clear();
    try std.testing.expectEqual(@as(usize, 0), c.bytesUsed());
}

test "keys distinguish shaping direction" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();

    const ltr = [_]ShapeGlyph{testGlyph(0, 1, 7, 1.0)};
    const rtl = [_]ShapeGlyph{testGlyph(0, 1, 9, 1.0)};
    try c.insert(&tk.ref("abc", &.{}), &ltr);
    try c.insert(&tk.refRtl("abc", &.{}), &rtl);
    try std.testing.expectEqual(@as(usize, 2), c.len());

    try std.testing.expectEqual(@as(u16, 7), c.get(&tk.ref("abc", &.{})).?[0].glyph_id);
    try std.testing.expectEqual(@as(u16, 9), c.get(&tk.refRtl("abc", &.{})).?[0].glyph_id);
    // An LTR insert must not be found under an RTL lookup.
    var tk2 = try TestKey.init();
    defer tk2.deinit();
    try std.testing.expect(c.get(&tk2.refRtl("zzz", &.{})) == null);
}

test "entries share default attrs and styles, freed with the last one" {
    var c = ShapeRunCache.init(std.testing.allocator);
    defer c.deinit();
    var tk = try TestKey.init();
    defer tk.deinit();
    // Styles alternate, so one entry references each of them twice.
    var glyphs = [_]ShapeGlyph{ testGlyph(0, 1, 1, 1), testGlyph(1, 2, 2, 1), testGlyph(2, 3, 3, 1), testGlyph(3, 4, 4, 1) };
    glyphs[1].metadata = 7;
    glyphs[3].metadata = 7;
    try c.insert(&tk.ref("a", &.{}), &glyphs);
    try c.insert(&tk.ref("b", &.{}), &glyphs);
    try std.testing.expectEqual(@as(usize, 1), c.attrs_pool.items.items.len);
    try std.testing.expectEqual(@as(usize, 2), c.style_pool.items.items.len);

    // Every field survives the round trip, through a replacement as well.
    try c.insert(&tk.ref("b", &.{}), &glyphs);
    const stored = c.get(&tk.ref("b", &.{})).?;
    for (glyphs, stored) |want, *got| try std.testing.expectEqualDeep(want, c.unpack(got));

    c.trim(0);
    c.trim(0);
    try std.testing.expectEqual(@as(usize, 0), c.len());
    try std.testing.expectEqual(@as(usize, 2), c.style_pool.free.items.len);
    // Released places are reused, not added to.
    try c.insert(&tk.ref("c", &.{}), &glyphs);
    try std.testing.expectEqual(@as(usize, 2), c.style_pool.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), c.attrs_pool.items.items.len);
}

test "insert leaves the cache consistent when allocation fails" {
    var tk = try TestKey.init();
    defer tk.deinit();
    const glyphs = testGlyphs();
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        var c = ShapeRunCache.init(failing.allocator());
        defer c.deinit();
        c.insert(&tk.ref("a", &.{}), &glyphs) catch {
            try std.testing.expectEqual(@as(usize, 0), c.len());
            try std.testing.expectEqual(@as(usize, 0), c.bytesUsed());
            continue;
        };
        try std.testing.expectEqual(@as(usize, 1), c.len());
        break;
    }
}
