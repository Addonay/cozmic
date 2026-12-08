//! Port of cosmic-text `bidi_para.rs` (paragraph iterator).
//!
//! Implements the ASCII fast path from cosmic-text (no control characters
//! except `\n`, `\r`, `\t`) plus the full UAX#9 `BidiClass::B` paragraph-
//! separator set for complex text: LF (`\n`), CR (`\r`), FS (`0x1C`),
//! GS (`0x1D`), RS (`0x1E`), NEL (U+0085, UTF-8 `C2 85`), PS (U+2029,
//! UTF-8 `E2 80 A9`). `\r\n` is consumed as a single separator per UAX#9;
//! `\n\r` is two separators (LF followed by CR).

const std = @import("std");

/// Unicode BiDi embedding level, `u8`; even = LTR, odd = RTL.
pub const Level = u8;

/// LTR (default) embedding level, matching `unicode_bidi::Level::ltr()`.
pub fn ltrLevel() Level {
    return 0;
}

pub fn levelIsLtr(level: Level) bool {
    return level % 2 == 0;
}

/// Returns true when `text` qualifies for the ASCII fast path: pure ASCII
/// with no control characters except `\n`, `\r`, and `\t`.
pub fn isAsciiSimple(text: []const u8) bool {
    for (text) |b| {
        if (b < 0x80) {
            const is_control = (b < 0x20 or b == 0x7f);
            if (is_control and b != '\n' and b != '\r' and b != '\t') {
                return false;
            }
        } else {
            return false;
        }
    }
    return true;
}

/// Strip one trailing paragraph separator from a paragraph slice.
///
/// Callers split and consume separators, so this is a safety net for the
/// `\r` left behind by legacy `\n`-only splits plus the Unicode separators
/// a full `BidiInfo` port also strips. Only one separator is removed,
/// matching cosmic-text's single-`char_indices().next_back()` strip that
/// checks `BidiClass::B`.
fn stripTrailingSeparator(paragraph: []const u8) []const u8 {
    if (paragraph.len == 0) return paragraph;
    const last = paragraph[paragraph.len - 1];
    // Trailing CR, FS (0x1C), GS (0x1D), RS (0x1E) — UAX#9 BidiClass::B.
    if (last == '\r' or last == 0x1C or last == 0x1D or last == 0x1E) {
        return paragraph[0 .. paragraph.len - 1];
    }
    // U+0085 NEXT LINE (UTF-8: C2 85).
    if (paragraph.len >= 2 and
        paragraph[paragraph.len - 2] == 0xC2 and
        paragraph[paragraph.len - 1] == 0x85)
    {
        return paragraph[0 .. paragraph.len - 2];
    }
    // U+2029 PARAGRAPH SEPARATOR (UTF-8: E2 80 A9).
    if (paragraph.len >= 3 and
        paragraph[paragraph.len - 3] == 0xE2 and
        paragraph[paragraph.len - 2] == 0x80 and
        paragraph[paragraph.len - 1] == 0xA9)
    {
        return paragraph[0 .. paragraph.len - 3];
    }
    return paragraph;
}

/// Iterator over paragraphs in the input text.
///
/// Equivalent to `core::str::Lines` but follows `unicode-bidi` behaviour:
/// yields `[]const u8` slices with the trailing paragraph separator stripped.
/// An empty input yields zero paragraphs; a trailing newline does not produce
/// an extra empty paragraph; consecutive newlines yield empty paragraphs.
pub const BidiParagraphs = struct {
    text: []const u8,
    pos: usize,
    /// True when the input qualified for the ASCII fast path. Wired to choose
    /// the ASCII splitter vs the full `BidiClass::B` splitter below.
    fast_path: bool,

    pub fn init(text: []const u8) BidiParagraphs {
        return .{
            .text = text,
            .pos = 0,
            // No trailing empty paragraph when text ends with '\n':
            // iteration simply ends when pos reaches text.len.
            .fast_path = isAsciiSimple(text),
        };
    }

    pub fn next(self: *BidiParagraphs) ?[]const u8 {
        // Explicit branch: ASCII fast path vs full paragraph-separator path.
        // Both currently strip one trailing separator; only the separator set
        // differs (fast: CR/LF; full: CR/LF/VT/FF/NEL/PS).
        if (self.fast_path) {
            return self.nextAscii();
        } else {
            return self.nextFull();
        }
    }

    fn nextAscii(self: *BidiParagraphs) ?[]const u8 {
        if (self.pos >= self.text.len) return null;
        // Split on `\r` and `\n`; `\r\n` is a single separator per UAX#9,
        // while `\n\r` is two separators (LF followed by CR).
        var i = self.pos;
        while (i < self.text.len) {
            const b = self.text[i];
            if (b == '\r' or b == '\n') {
                const paragraph = self.text[self.pos..i];
                if (b == '\r' and i + 1 < self.text.len and self.text[i + 1] == '\n') {
                    self.pos = i + 2;
                } else {
                    self.pos = i + 1;
                }
                return stripTrailingSeparator(paragraph);
            }
            i += 1;
        }
        const paragraph = self.text[self.pos..];
        self.pos = self.text.len;
        return stripTrailingSeparator(paragraph);
    }

    fn nextFull(self: *BidiParagraphs) ?[]const u8 {
        if (self.pos >= self.text.len) return null;
        // Full UAX#9 `BidiClass::B` set: LF, CR, FS (0x1C), GS (0x1D),
        // RS (0x1E), NEL (U+0085), PS (U+2029). Only `\r\n` consumes two bytes.
        var i = self.pos;
        while (i < self.text.len) {
            const b = self.text[i];
            if (b == '\r' or b == '\n') {
                const paragraph = self.text[self.pos..i];
                if (b == '\r' and i + 1 < self.text.len and self.text[i + 1] == '\n') {
                    self.pos = i + 2;
                } else {
                    self.pos = i + 1;
                }
                return stripTrailingSeparator(paragraph);
            } else if (b == 0x1C or b == 0x1D or b == 0x1E) {
                const paragraph = self.text[self.pos..i];
                self.pos = i + 1;
                return stripTrailingSeparator(paragraph);
            } else if (b == 0xC2 and i + 1 < self.text.len and self.text[i + 1] == 0x85) {
                const paragraph = self.text[self.pos..i];
                self.pos = i + 2;
                return stripTrailingSeparator(paragraph);
            } else if (b == 0xE2 and i + 2 < self.text.len and self.text[i + 1] == 0x80 and self.text[i + 2] == 0xA9) {
                const paragraph = self.text[self.pos..i];
                self.pos = i + 3;
                return stripTrailingSeparator(paragraph);
            }
            i += 1;
        }
        const paragraph = self.text[self.pos..];
        self.pos = self.text.len;
        return stripTrailingSeparator(paragraph);
    }
};

fn collectForTest(text: []const u8, out: [][]const u8) usize {
    var it = BidiParagraphs.init(text);
    var n: usize = 0;
    while (it.next()) |p| {
        if (n >= out.len) break;
        out[n] = p;
        n += 1;
    }
    return n;
}

test "empty text yields no paragraphs" {
    var it = BidiParagraphs.init("");
    try std.testing.expect(it.next() == null);
}

test "single line without newline" {
    var it = BidiParagraphs.init("hello");
    const p = it.next();
    try std.testing.expect(p != null);
    try std.testing.expectEqualStrings("hello", p.?);
    try std.testing.expect(it.next() == null);
}

test "trailing newline produces no extra paragraph" {
    var it = BidiParagraphs.init("a\n");
    try std.testing.expectEqualStrings("a", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "consecutive newlines yield empty paragraphs" {
    var it = BidiParagraphs.init("a\n\nb");
    try std.testing.expectEqualStrings("a", it.next().?);
    try std.testing.expectEqualStrings("", it.next().?);
    try std.testing.expectEqualStrings("b", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "CRLF strips trailing CR" {
    var it = BidiParagraphs.init("a\r\nb\r\n");
    try std.testing.expectEqualStrings("a", it.next().?);
    try std.testing.expectEqualStrings("b", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "ascii fast path detection" {
    try std.testing.expect(BidiParagraphs.init("plain\ttabs\r\n").fast_path);
    try std.testing.expect(!BidiParagraphs.init("héllo").fast_path);
    try std.testing.expect(!BidiParagraphs.init("a\x01b").fast_path);
}

test "ltr level concept" {
    try std.testing.expectEqual(@as(Level, 0), ltrLevel());
    try std.testing.expect(levelIsLtr(0));
    try std.testing.expect(!levelIsLtr(1));
    try std.testing.expect(levelIsLtr(2));
}

test "lone CR splits paragraphs" {
    // ASCII fast path (contains only allowed controls) splits lone `\r`.
    var it = BidiParagraphs.init("a\rb\rc");
    try std.testing.expect(it.fast_path);
    try std.testing.expectEqualStrings("a", it.next().?);
    try std.testing.expectEqualStrings("b", it.next().?);
    try std.testing.expectEqualStrings("c", it.next().?);
    try std.testing.expect(it.next() == null);

    // Trailing lone CR produces no extra paragraph.
    var it2 = BidiParagraphs.init("a\r");
    try std.testing.expectEqualStrings("a", it2.next().?);
    try std.testing.expect(it2.next() == null);
}

test "CRLF is single separator while LFCR is two" {
    var buf: [8][]const u8 = undefined;
    // `\r\n` is one separator, not two.
    {
        var it = BidiParagraphs.init("a\r\nb");
        try std.testing.expectEqualStrings("a", it.next().?);
        try std.testing.expectEqualStrings("b", it.next().?);
        try std.testing.expect(it.next() == null);
    }
    // `\n\r` is two separators per UAX#9 (LF then CR), yielding an empty paragraph.
    {
        var it = BidiParagraphs.init("a\n\rb");
        try std.testing.expectEqualStrings("a", it.next().?);
        try std.testing.expectEqualStrings("", it.next().?);
        try std.testing.expectEqualStrings("b", it.next().?);
        try std.testing.expect(it.next() == null);
    }
    _ = collectForTest("", &buf);
}

test "FS/GS/RS split paragraphs while VT/FF do not (UAX#9 BidiClass::B)" {
    var it = BidiParagraphs.init("a\x1Cb\x1Dc\x1Ed");
    try std.testing.expect(!it.fast_path);
    try std.testing.expectEqualStrings("a", it.next().?);
    try std.testing.expectEqualStrings("b", it.next().?);
    try std.testing.expectEqualStrings("c", it.next().?);
    try std.testing.expectEqualStrings("d", it.next().?);
    try std.testing.expect(it.next() == null);

    // VT (BidiClass::S) and FF (BidiClass::WS) are not BidiClass::B separators.
    var it2 = BidiParagraphs.init("a\x0Bb\x0Cc");
    try std.testing.expect(!it2.fast_path);
    try std.testing.expectEqualStrings("a\x0Bb\x0Cc", it2.next().?);
    try std.testing.expect(it2.next() == null);
}

test "NEL and PS split paragraphs (full path)" {
    // NEL U+0085 (C2 85), PS U+2029 (E2 80 A9).
    var it = BidiParagraphs.init("a\xc2\x85b\xe2\x80\xa9c");
    try std.testing.expect(!it.fast_path);
    try std.testing.expectEqualStrings("a", it.next().?);
    try std.testing.expectEqualStrings("b", it.next().?);
    try std.testing.expectEqualStrings("c", it.next().?);
    try std.testing.expect(it.next() == null);

    // Trailing NEL/PS produce no extra paragraph.
    var it2 = BidiParagraphs.init("a\xc2\x85");
    try std.testing.expectEqualStrings("a", it2.next().?);
    try std.testing.expect(it2.next() == null);
}

test "fast_path branches explicitly" {
    // Both paths produce the same result for plain `\n` text, but the branch
    // is explicit (`next` dispatches on `fast_path`).
    var ascii = BidiParagraphs.init("a\nb");
    try std.testing.expect(ascii.fast_path);
    try std.testing.expectEqualStrings("a", ascii.next().?);
    try std.testing.expectEqualStrings("b", ascii.next().?);

    var complex = BidiParagraphs.init("a\nb\xc3\xa9");
    try std.testing.expect(!complex.fast_path);
    try std.testing.expectEqualStrings("a", complex.next().?);
    try std.testing.expectEqualStrings("b\xc3\xa9", complex.next().?);
}
