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
output. The two raster rows compare image counts only, because FreeType and
swash produce different pixels.

Latest run: Ryzen 5 5625U, Linux x86-64, Zig 0.17.1, bundled HarfBuzz 14.1.0 /
FreeType 2.14.3, against cosmic-text `f9a7e68`. Below 1.00x cozmic is faster.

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

Reading it:

- **Cold layout** (a fresh buffer, run cache off) is where cozmic leads, at
  about half to two thirds of upstream's time.
- **Warm run cache** is close to a tie. Upstream has the same cache behind its
  default-off `shape-run-cache` feature, so those rows compare against a build
  with it enabled. Cozmic enables it by default and bounds it.
- **Resize** is slower: re-wrapping already shaped text costs about 16% more.
- **Uncached rasterizing** is slower, at about 7.7 µs per glyph against 2.2 µs.
  FreeType autohints Inter and oversamples glyphs flagged as overlapping;
  swash does neither. Each distinct glyph image pays this once, then comes
  from `SwashCache`.

Absolute times are not comparable with the 0.3.0 table, which was measured
under different machine conditions.

## Cozmic-only features (`bench-extras`)

`benches/extras.zig` times what upstream has no counterpart for, or ships only
behind its `vi` feature:

| Feature | Result |
|---|---:|
| COLRv1 color emoji at 64px, uncached | 73.9 µs |
| `edit.History` undo + redo of a line in a 100-line document | 1.01 µs |
| `Buffer.measure` over 11,446 laid-out glyphs | 2.70 µs |
| `SwashCache` after producing 60.7 MiB of glyph images | 28.7 MiB kept (32 MiB cap) |

Upstream shapes the same COLRv1 emoji but its image has no visible pixels
(`COLRV1` line of the probe), and its image cache has no size limit. The COLRv1
row needs Fedora's `google-noto-color-emoji-fonts` and is skipped without it.

## Memory

Peak process RSS on the matched run: cozmic 10.3 MiB, cosmic-text 10.2 MiB.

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
| `tests/fonts` registered (7 faces, lazy) | 4 KiB | 5 KiB | 95 |
| Latin ×100 shaped + laid out (run cache on) | 983 KiB | 983 KiB | 2,550 |
| Arabic ×100 shaped + laid out (run cache on) | 431 KiB | 983 KiB | 2,993 |
| Latin ×100 shaped + laid out (run cache off) | 1,071 KiB | 1,075 KiB | 5,035 |

The laid-out heap is dominated by per-glyph records (88-byte shaped glyph +
80-byte layout glyph), which match upstream's Rust structs field for field.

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
