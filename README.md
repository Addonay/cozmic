# cozmic

Cozmic is a high-performance Zig text shaping, bidirectional layout, editing,
and glyph rasterization library ported from
[COSMIC Text](https://github.com/pop-os/cosmic-text).

The high-level engine is pure Zig with explicit allocators, ownership, error
handling, O(1) caches, and renderer-independent output. Shaping and
rasterization use HarfBuzz (including COLRv1 color paint) and FreeType
(outline decomposition, hinting, variable axes, and CBDT/sbix color bitmaps),
compiled from source into a trimmed static build by default so binaries depend
only on libc.

Cozmic is renderer- and toolkit-independent: it does not own native windows, OS
keycodes, clipboard services, or a GPU device.

## Highlights

- **Full COSMIC Text feature parity**: font selection/fallback (with locale-aware
  Han unification and platform fallback tables), OpenType shaping & `FontFeatures`,
  variable-weight `fvar`/`wght` and named-instance matching, full UAX #9 BiDi
  paragraphs & reordering, UAX #14 wrapping (`word`, `glyph`, `word_or_glyph`),
  start/middle/end ellipsizing (line & height limits), decoupled text
  decorations (underline/strikethrough styles that skip re-shaping on attribute
  edits), hit testing, caret/selection geometry, rich text, and full `Editor` with
  bounded `edit.History` undo/redo + save points.
- **Faster cold layout than upstream**: with identical glyphs and advance sums,
  cozmic lays out fresh text in **0.51x–0.65x** of COSMIC Text's time (~1.5x–2x
  faster). A bounded O(1) LRU `ShapeRunCache` is on by default and makes
  repeated text another 2–3x faster. Uncached glyph rasterizing is slower than
  upstream; see [Benchmarks](#benchmarks).
- **Low memory footprint**: memory-mapped shared `font_blob.Blob` handles per
  font file (zero prefault, shared across shaper and rasterizer), O(1) lookups,
  and a bounded 32 MiB `SwashCache` glyph image budget.

## License and attribution

Distributed under MIT OR Apache-2.0 (see [LICENSE-MIT](LICENSE-MIT) and
[LICENSE-APACHE](LICENSE-APACHE)). COSMIC Text is Copyright (c) 2022 System76.
The `src/harfbuzz/` and `src/freetype/` bindings are adapted from the
allyourcodebase Zig bindings (MIT; licenses in `src/harfbuzz/LICENSE` and
`src/freetype/LICENSE`). Bundled builds compile HarfBuzz (MIT), FreeType (FTL),
zlib (zlib), and libpng (libpng) from their release tarballs pinned in
`build.zig.zon`, and Unicode tables come from `ezi_code` (MIT).

## Examples

Run the included examples (present on both `main` and `dev`):

```sh
zig build run           # basic layout, wrapping, and Buffer.measure
zig build run-rich-text # rich text spans, FontFeatures, and DecorationSpan.xRange
zig build run-editor    # Editor + edit.History undo/redo, save points, selection
zig build run-raster    # FontSystem -> Buffer -> Raster -> SwashCache -> ASCII / PPM
zig build examples      # compile all example binaries
```

## Building & Testing

Requires Zig 0.17.0 or newer. First build fetches and compiles the bundled C
libraries statically (cached afterwards).

```sh
zig build test          # unit tests (plus ported upstream suites & binding drift gate on dev)
zig build bench         # cozmic benchmarks (-- --quick for a fast smoke run) [dev branch]
zig build bench-matched # matched cold-layout comparison [dev branch]
zig build bench-memory  # heap allocations & live KiB per phase [dev branch]
zig build bench-extras  # cozmic-only features [dev branch]
```

Build options:

- `-Dsystem-libs` (default `false`): load the host's HarfBuzz/FreeType shared
  libraries at runtime instead of bundling them. `cozmic.backendVersion`
  reports loaded versions and failure diagnostics.
- `-Dcolor-bitmaps` (default `true`): bundle zlib + libpng for PNG color bitmap
  emoji (CBDT/sbix). COLRv0/COLRv1 vector color glyphs work either way.
- `-Dvi`, `-Dsyntect` (default `false`): export experimental Vi and syntax
  editor modules (`vi.vi_enabled` / `syntect.syntect_enabled`).

## Benchmarks

Ryzen 5 5625U, Linux x86-64, Zig 0.17.1, bundled HarfBuzz 14.1.0 / FreeType
2.14.3, against cosmic-text `f9a7e68`. Layout rows produce identical glyph
counts and advance-width sums. Below 1.00x cozmic is faster.

| Workload | Count | cozmic | cosmic-text | Time vs cosmic-text |
|---|---:|---:|---:|---:|
| `Hello, world!` | 13 | 4.64 µs | 9.13 µs | **0.51x** |
| Latin paragraph ×100 | 4,201 | 1.34 ms | 2.51 ms | **0.53x** |
| Arabic phrase ×100 | 1,334 | 726 µs | 1.11 ms | **0.65x** |
| Mixed English/Arabic ×50 | 2,100 | 934 µs | 1.58 ms | **0.59x** |
| Moby Dick excerpt | 11,446 | 4.09 ms | 8.07 ms | **0.51x** |
| `Hello, world!`, run cache warm | 13 | 1.64 µs | 1.85 µs | 0.89x |
| Latin, run cache warm | 4,201 | 588 µs | 602 µs | 0.98x |
| Arabic, run cache warm | 1,334 | 261 µs | 236 µs | 1.11x |
| Mixed, run cache warm | 2,100 | 351 µs | 367 µs | 0.96x |
| Moby Dick, run cache warm | 11,446 | 1.95 ms | 2.40 ms | 0.81x |
| Resize (re-wrap shaped Latin) | 4,388 | 128 µs | 111 µs | 1.16x |
| Toggle an underline | 356 | 6.30 µs | 7.54 µs | 0.84x |
| Load 7 font files | 7 | 160 µs | 157 µs | 1.02x |
| Rasterize ASCII at 16px, uncached | 92 | 709 µs | 205 µs | 3.46x |
| Read those images from the cache | 92 | 1.64 µs | 1.33 µs | 1.23x |

The warm rows compare against upstream built with its default-off
`shape-run-cache` feature. FreeType hints and oversamples Inter where swash does
not, which is most of the uncached raster gap; each distinct glyph image pays
it once. `docs/BENCHMARKS.md` on `dev` has the method and the numbers for
cozmic-only features (COLRv1 emoji, undo history, bounded image cache).
