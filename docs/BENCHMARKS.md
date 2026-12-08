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
zig build bench-compare              # cozmic vs cosmic-text criterion join
```

## Matched comparison (the like-for-like number)

`benches/matched.zig` and `benches/upstream/matched_probe.rs` do identical
work: a fresh `Buffer` per iteration, word wrap at 80px, the Inter face, run
cache off, 5 discarded warmups and 100 timed iterations. `tools/bench_matched.py`
runs both serially three times and **fails unless glyph counts and advance-width
sums are identical** across engines, so the ratios compare equal output.

Latest run: Linux x86-64, Zig 0.17.1, bundled HarfBuzz 14.1.0 / FreeType 2.14.3
(matched cold-layout runs with run cache off, identical glyph counts and
advance-width sums):

| Workload | Glyphs | cozmic 0.2.0 | cozmic 0.3.0 | vs 0.2.0 | cosmic-text (ref) | vs cosmic-text |
|---|---:|---:|---:|---:|---:|---:|
| `Hello, world!` | 13 | 10.7 µs | **7.5 µs** | **-29.5%** | 16.8 µs | **0.45x (2.2x faster)** |
| Latin paragraph ×100 | 4,201 | 3.33 ms | **2.36 ms** | **-29.3%** | 4.40 ms | **0.54x (1.9x faster)** |
| Arabic phrase ×100 | 1,334 | 1.73 ms | **1.24 ms** | **-28.5%** | 1.83 ms | **0.68x (1.5x faster)** |

With the default-on O(1) LRU shaped-run cache warm (`zig build bench`), steady-state
layout drops another 2.5–4.8x (`small` ~2.5 µs, `hello-mixed` 11.6k glyphs ~3.6 ms,
`arabic` ~0.16 ms), and toggling text decorations without reshaping
(`bench-decoration-toggle`) takes ~15 µs.

## Memory

Peak process RSS on the matched run: cozmic 5.3 MiB, cosmic-text 5.3 MiB.
Of cozmic's, 1.3 MiB is heap; cosmic-text's heap is 1.7 MiB.

What keeps it small:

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
| `tests/fonts` registered (7 faces, lazy) | 4 KiB | 5 KiB | 93 |
| Latin ×100 shaped + laid out (run cache on) | 983 KiB | 983 KiB | 2,548 |
| Arabic ×100 shaped + laid out (run cache on) | 431 KiB | 983 KiB | 2,991 |
| Latin ×100 shaped + laid out (run cache off) | 1,071 KiB | 1,075 KiB | 5,033 *(was 13,386)* |

The laid-out heap is dominated by per-glyph records (88-byte shaped glyph +
80-byte layout glyph), which match upstream's Rust structs field for field.

To reproduce, see the build steps at the top of `tools/bench_matched.py`.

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
after the first render (typically 2–4x faster than cold).

The cache is **enabled by default for library consumers**. It lives on the
shaper backend, persists across buffers and frames, and lets the advanced path
skip shaping whenever the same run recurs; hits reproduce every glyph field
byte-for-byte (enforced by the image/wrap suites). The key covers run text,
direction, default attrs and every non-default span (including
`font_features`, `color_opt`, `letter_spacing_opt`). It is bounded by both a
16,384-entry cap and a 64 MiB retained-byte budget with LRU eviction; font
registration and raster-producer changes clear it.
`FontSystem.setRunCacheEnabled` / `clearRunCache` let tools flip semantics.

## Binary size

`zig build -Doptimize=ReleaseSmall` produces a 1.72 MB stripped `cozmic` demo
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
