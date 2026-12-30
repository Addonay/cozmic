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
  cozmic lays out fresh text in **0.47x–0.56x** of COSMIC Text's time (~2x
  faster) and rasterizes glyphs in 0.42x–0.57x. A bounded O(1) LRU
  `ShapeRunCache` is on by default and makes repeated text another 2–3x faster;
  see [Benchmarks](#benchmarks).
- **Low memory footprint**: a laid-out buffer holds about a **quarter** of
  COSMIC Text's heap (~95 bytes per glyph against ~390). Fonts are
  memory-mapped shared `font_blob.Blob` handles (zero prefault, shared across
  shaper and rasterizer), and `SwashCache` glyph images have a 32 MiB budget.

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
| `Hello, world!` | 13 | 4.95 µs | 10.2 µs | **0.48x** |
| Latin paragraph ×100 | 4,201 | 1.35 ms | 2.80 ms | **0.48x** |
| Arabic phrase ×100 | 1,334 | 711 µs | 1.26 ms | **0.56x** |
| Mixed English/Arabic ×50 | 2,100 | 956 µs | 1.76 ms | **0.54x** |
| Moby Dick excerpt | 11,446 | 4.23 ms | 9.01 ms | **0.47x** |
| `Hello, world!`, run cache warm | 13 | 1.78 µs | 2.05 µs | 0.87x |
| Latin, run cache warm | 4,201 | 597 µs | 671 µs | 0.89x |
| Arabic, run cache warm | 1,334 | 209 µs | 264 µs | 0.79x |
| Mixed, run cache warm | 2,100 | 345 µs | 411 µs | 0.84x |
| Moby Dick, run cache warm | 11,446 | 1.86 ms | 2.69 ms | **0.69x** |
| Resize (re-wrap shaped Latin) | 4,388 | 81.2 µs | 124 µs | **0.66x** |
| Toggle an underline | 356 | 5.24 µs | 8.63 µs | **0.61x** |
| Load 7 font files | 7 | 180 µs | 173 µs | 1.04x |
| Rasterize Inter ASCII at 16px, uncached | 92 | 130 µs | 229 µs | **0.57x** |
| Read those images from the cache | 92 | 1.14 µs | 1.52 µs | 0.75x |
| Rasterize Fira Mono ASCII (hinted font) | 94 | 1.24 ms | 2.98 ms | **0.42x** |
| Read those images from the cache | 94 | 1.18 µs | 1.57 µs | 0.75x |

The warm rows compare against upstream built with its default-off
`shape-run-cache` feature.

| Heap held | Glyphs | cozmic | cosmic-text | Memory vs cosmic-text |
|---|---:|---:|---:|---:|
| Latin paragraph ×100, laid out | 4,201 | 356 KiB | 1,491 KiB | **0.24x** |
| Moby Dick excerpt, laid out | 11,446 | 1,058 KiB | 4,333 KiB | **0.24x** |
| Moby Dick excerpt plus its run cache | 11,446 | 1,236 KiB | 5,022 KiB | **0.25x** |

`docs/BENCHMARKS.md` on `dev` has the method and the numbers for
cozmic-only features (COLRv1 emoji, undo history, bounded image cache).
