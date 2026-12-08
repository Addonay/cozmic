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
- **Faster than upstream**: on matched cold-layout benchmarks producing identical
  glyphs and advance sums (`run_cache` off), cozmic 0.3.0 runs in
  **0.45x–0.68x** of COSMIC Text's wall time (~1.5x–2.2x faster) with O(1)
  intrusive-LRU `ShapeRunCache`, zero-alloc borrowed HarfBuzz shaping, shared
  `FontSystem.shape_buffer` scratch pools, and ASCII/single-space fast paths.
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

Measured on Linux x86-64 (Zig 0.17.1, bundled HarfBuzz 14.1.0 / FreeType 2.14.3,
`run_cache` off, identical glyph counts and advance-width sums):

| Workload | Glyphs | cozmic 0.2.0 | cozmic 0.3.0 | vs 0.2.0 | cosmic-text (ref) | vs cosmic-text |
|---|---:|---:|---:|---:|---:|---:|
| `Hello, world!` | 13 | 10.7 µs | **7.5 µs** | **-29.5%** | 16.8 µs | **0.45x (2.2x faster)** |
| Latin paragraph ×100 | 4,201 | 3.33 ms | **2.36 ms** | **-29.3%** | 4.40 ms | **0.54x (1.9x faster)** |
| Arabic phrase ×100 | 1,334 | 1.73 ms | **1.24 ms** | **-28.5%** | 1.83 ms | **0.68x (1.5x faster)** |

With the default-on O(1) LRU `ShapeRunCache` warm (`zig build bench`), steady-state
layout is another 2.5–4.8x faster, and toggling text decorations without
re-shaping (`bench-decoration-toggle`) takes ~15 µs.
