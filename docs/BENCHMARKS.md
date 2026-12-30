# Benchmarks

All benches load only the vendored corpus in `tests/fonts` (Inter, Noto Sans
Arabic, Noto Sans Hebrew, FiraMono) with explicit family names; they never
touch system fonts, so every row is reproducible. They are compiled at
`-Dbench-optimize` (default `ReleaseFast`) independently of `-Doptimize`,
which still controls the app and tests.

## Running

```sh
zig build bench                      # full run, human-readable
zig build bench -- --quick           # smoke run: iters=3 warmup=1
COZMIC_BENCH_QUICK=1 zig build bench # same via environment
zig build bench -- --format json     # one JSON row per line
zig build bench -- --iter 10 --warmup 2
zig build bench-matched              # Zig half of the matched comparison
zig build bench-memory               # heap use per phase
zig build bench-extras               # features upstream does not have
python3 tools/bench_matched.py       # build + run both matched halves
zig build bench-compare              # cozmic vs cosmic-text criterion join
```

## Matched comparison (the like-for-like number)

`benches/matched.zig` and `benches/upstream/matched_probe.rs` do identical
work row for row with the same vendored fonts: 5 discarded warmups and 100
timed iterations, reporting the median. `tools/bench_matched.py` builds both,
runs them serially for five trials, and **fails unless glyph counts and
advance-width sums are identical** across engines, so the ratios compare equal
output. The raster rows compare image counts only, because FreeType and
swash produce different pixels.

Latest run: Ryzen 5 5625U, Linux x86-64, Zig 0.17.1, bundled HarfBuzz 14.1.0 /
FreeType 2.14.3, against cosmic-text `f9a7e68`. Below 1.00x cozmic is faster.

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

Reading it:

- **Cold layout** (a fresh buffer, run cache off) takes about half of
  upstream's time.
- **Warm run cache** is 11% to 31% ahead. Upstream has the same cache behind
  its default-off `shape-run-cache` feature, so those rows compare against a
  build with it enabled. Cozmic enables it by default and bounds it.
- **Resize** and **decoration** work on already shaped text, where smaller
  glyph records pay off directly.
- **Loading fonts** is a tie.
- **Uncached rasterizing** costs about 1.4 µs per Inter glyph against 2.5 µs.
  0.4.0 took 7.7 µs, because FreeType autohints fonts that ship no hinting and
  oversamples glyphs flagged as overlapping. Both are now off, as in swash;
  `Raster.autohint` and `Raster.smooth_overlaps` turn them back on. A font's own
  hinting program still runs in both engines, which is what the Fira Mono row
  measures.

Absolute times are not comparable with older tables, which were measured under
different machine conditions.

## Cozmic-only features (`bench-extras`)

`benches/extras.zig` times what upstream has no counterpart for, or ships only
behind its `vi` feature:

| Feature | Result |
|---|---:|
| COLRv1 color emoji at 64px, uncached | 76.1 µs |
| `edit.History` undo + redo of a line in a 100-line document | 0.99 µs |
| `Buffer.measure` over 11,446 laid-out glyphs | 2.73 µs |
| `SwashCache` after producing 60.7 MiB of glyph images | 28.7 MiB kept (32 MiB cap) |

Upstream shapes the same COLRv1 emoji but its image has no visible pixels
(`COLRV1` line of the probe), and its image cache has no size limit. The COLRv1
row needs Fedora's `google-noto-color-emoji-fonts` and is skipped without it.

## Memory

What one laid-out buffer keeps on the heap, from glibc's own accounting in both
engines, allocator overhead included (`HELD` rows of the matched run):

| Heap held | Glyphs | cozmic | cosmic-text | Memory vs cosmic-text |
|---|---:|---:|---:|---:|
| Latin paragraph ×100, laid out | 4,201 | 356 KiB | 1,491 KiB | **0.24x** |
| Moby Dick excerpt, laid out | 11,446 | 1,058 KiB | 4,333 KiB | **0.24x** |
| Moby Dick excerpt plus its run cache | 11,446 | 1,236 KiB | 5,022 KiB | **0.25x** |

Peak process RSS on the matched run, which also covers code, fonts and libc:
cozmic 7.8 MiB, cosmic-text 10.6 MiB.

What keeps it small:

- **Small glyph records.** Font, size, color, metrics and metadata hardly ever
  change from one glyph to the next, so each paragraph stores them once per
  distinct style. That leaves 32 bytes per shaped glyph and 40 per laid out
  glyph; upstream's records carry everything and are over twice the size.
- **Exact allocations.** A paragraph's shaped glyphs are one block instead of
  one per word, and glyph lists are allocated at their final size. An allocator
  does not hand back the end of a block that was reserved too large.
- **A lean run cache.** An entry is one block of glyphs and text. The default
  attributes and styles, the same for almost every entry, are shared.
- **Bundled, trimmed C libraries.** A system HarfBuzz/FreeType drags in glib,
  pcre2, graphite2, brotli, libpng and zlib images (about 4.5 MiB of mappings
  in the old runtime-loaded build, 8.3 MiB peak RSS). The bundled build links
  only the HarfBuzz/FreeType code cozmic calls.
- **Memory-mapped fonts, shared.** Font files are mapped read-only and not
  prefaulted (`src/font_blob.zig`): only touched tables become resident,
  pages are shared with other processes and reclaimable. The shaper and the
  rasterizer hold the same refcounted blob instead of a heap copy each.
- **Metadata scanning maps instead of reading.** Registering a directory
  parses each file's header tables through a temporary mapping, so peak heap
  during registration is 5 KiB instead of the largest font file.

`zig build bench-memory` reports cozmic's own heap (counting allocator) on
the matched workload:

| Phase | Live | Peak | Allocs |
|---|---:|---:|---:|
| `tests/fonts` registered (7 faces, lazy) | 4 KiB | 5 KiB | 95 |
| Latin ×100 shaped + laid out (run cache on) | 456 KiB | 456 KiB | 738 |
| Arabic ×100 shaped + laid out (run cache on) | 285 KiB | 468 KiB | 776 |
| Latin ×100 shaped + laid out (run cache off) | 496 KiB | 524 KiB | 1,020 |

## Criterion join (`bench-compare`)

`tools/bench_compare.py` joins `zig build bench -- --format json` rows with
cosmic-text's criterion results. Apply `benches/upstream/fairness.patch` to the
`.reference/cosmic-text` checkout first so its benches use the same vendored
faces. Harness spans differ (upstream times `set_text` + shape on a reused
`Buffer`; cozmic times shape + `layoutRuns` on a fresh one), and upstream's
`FontSystem::new_with_fonts` still scans host fonts, so treat those ratios as
directional. The `loadFontSystem` row is not comparable across hosts at all.

## Parity rows vs warm run-cache rows

Standard rows **disable** the shaped-run cache so they compare like-for-like
with cosmic-text, whose `shape-run-cache` feature is default-off. Rows
suffixed `(run-cache warm)` enable it: the warmup pass fills the cache and the
timed iterations measure steady state — what an editor or frame loop pays
after the first render (typically 2–3x faster than cold).

The cache is **enabled by default for library consumers**. It lives on the
shaper backend, persists across buffers and frames, and lets the advanced path
skip shaping whenever the same run recurs; hits reproduce every glyph field
byte-for-byte (enforced by the image/wrap suites). The key covers run text,
direction, default attrs and every non-default span (including
`font_features`, `color_opt`, `letter_spacing_opt`). It is bounded by both a
16,384-entry cap and a 16 MiB retained-byte budget with LRU eviction; font
registration and raster-producer changes clear it.
`FontSystem.setRunCacheEnabled` / `clearRunCache` let tools flip semantics.

## Binary size

`zig build -Doptimize=ReleaseSmall` produces a 1.75 MB stripped `cozmic` demo
(the full Buffer pipeline, ezi-code Unicode tables and bundled HarfBuzz) whose
only shared-library dependency is libc. HarfBuzz accounted for about 0.78 MB of
it before its color and paint code was enabled for COLRv1, which added 0.17 MB;
libc++ for 8 KB, since only headers are used. The equivalent stripped
cosmic-text release probe is 1.69 MB.

A program that also rasterizes links FreeType: at most 0.40 MB (the
ReleaseSmall archive's total code), plus at most 0.14 MB for zlib + libpng
unless built with `-Dcolor-bitmaps=false`. A `-Dsystem-libs`
build is smaller on disk but loads about 2.2 MB of HarfBuzz/FreeType plus their
transitive dependencies at runtime.
