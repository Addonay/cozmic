#!/usr/bin/env python3
"""Matched cozmic vs cosmic-text benchmark.

`benches/matched.zig` and `benches/upstream/matched_probe.rs` do the same work
with the same vendored fonts: 5 discarded warmups + 100 timed iterations per
row, reporting the median. Glyph counts and advance-width sums must be
identical across engines or the run fails, so the timings compare equal work.
(`raster_*` rows compare image counts only; the rasterizers differ.)

    python3 tools/bench_matched.py             # build both halves, then run
    python3 tools/bench_matched.py --no-build  # reuse the last builds

The upstream half is built twice: with default features, and with
`shape-run-cache` for the `_warm` rows. Engines run serially, alternating which
goes first, for five trials. Prints a Markdown table and writes
zig-out/bench-matched.json (every trial, peak RSS, load average).
"""
import argparse
import json
import os
import re
import statistics
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REF = ROOT / '.reference/cosmic-text'
TRIALS = 5
RUST = REF / 'target/release/cozmic-matched'
RUST_WARM = REF / 'target/run-cache/release/cozmic-matched'


def build():
    probe = REF / 'src/bin/cozmic-matched.rs'
    created_dir = not probe.parent.exists()
    probe.parent.mkdir(exist_ok=True)
    probe.write_bytes((ROOT / 'benches/upstream/matched_probe.rs').read_bytes())
    cargo = ['cargo', 'build', '--quiet', '--release', '--bin', 'cozmic-matched']
    try:
        # Building the Zig step also runs that half once.
        builds = [subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.DEVNULL) for cmd, cwd in [
            (['zig', 'build', 'bench-matched'], ROOT),
            (cargo, REF),
            (cargo + ['--features', 'shape-run-cache', '--target-dir', 'target/run-cache'], REF),
        ]]
        if any([b.wait() for b in builds]):
            raise SystemExit('a build failed')
    finally:
        # Leave the reference checkout clean so `git pull` keeps working.
        probe.unlink()
        if created_dir:
            probe.parent.rmdir()


def run(binary, cwd):
    out = subprocess.run(['/usr/bin/time', '-v', str(binary)], cwd=cwd, text=True,
                         capture_output=True, check=True)
    body = out.stdout + out.stderr
    rss = int(re.search(r'Maximum resident set size \(kbytes\): (\d+)', body)[1])
    rows = {name: dict(median_ns=int(ns), glyphs=int(glyphs), width_sum=float(width))
            for name, ns, glyphs, width in re.findall(
                r'MATCHED (\w+) median_ns=(\d+) glyphs=(\d+) width_sum=([\d.]+)', body)}
    held = {name: dict(bytes=int(size), glyphs=int(glyphs)) for name, size, glyphs in
            re.findall(r'HELD (\w+) bytes=(\d+) glyphs=(\d+)', body)}
    return rows, rss, re.findall(r'COLRV1 .*', body), held


def fmt(ns):
    return f'{ns / 1e6:.2f} ms' if ns >= 1e6 else f'{ns / 1e3:.2f} µs'


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--no-build', action='store_true')
    if not parser.parse_args().no_build:
        build()
    zig = max((ROOT / '.zig-cache/o').glob('*/bench-matched'), key=lambda p: p.stat().st_mtime)
    trials = {'cozmic': [], 'cosmic-text': []}
    rss = {'cozmic': [], 'cosmic-text': []}
    held = {'cozmic': {}, 'cosmic-text': {}}  # deterministic, so the last trial's
    notes = []
    load_before = os.getloadavg()
    for trial in range(TRIALS):
        for engine in sorted(trials, reverse=trial % 2 == 1):
            if engine == 'cozmic':
                rows, peak, _, held[engine] = run(zig, ROOT)
            else:
                rows, peak, notes, cold = run(RUST, REF)
                warm_rows, _, _, warm = run(RUST_WARM, REF)
                rows |= warm_rows
                held[engine] = cold | warm
            trials[engine].append(rows)
            rss[engine].append(peak)
    summary = []
    for name in trials['cozmic'][0]:
        for key in ['glyphs', 'width_sum']:
            values = {e: {t[name][key] for t in got} for e, got in trials.items()}
            if values['cozmic'] != values['cosmic-text']:
                raise SystemExit(f'{name}: {key} differs between engines: {values}')
        times = {e: [t[name]['median_ns'] for t in got] for e, got in trials.items()}
        z, c = (statistics.median(times[e]) for e in ['cozmic', 'cosmic-text'])
        summary.append(dict(workload=name, glyphs=trials['cozmic'][0][name]['glyphs'],
                            cozmic_ns=z, cosmic_ns=c, ratio=round(z / c, 3),
                            spread={e: round(max(v) / min(v), 2) for e, v in times.items()}))
    memory = []
    for name, z in held['cozmic'].items():
        c = held['cosmic-text'][name]
        if z['glyphs'] != c['glyphs']:
            raise SystemExit(f'held {name}: glyph count differs: {z} {c}')
        memory.append(dict(held=name, glyphs=z['glyphs'], cozmic_bytes=z['bytes'],
                           cosmic_bytes=c['bytes'], ratio=round(z['bytes'] / c['bytes'], 3)))
    out = ROOT / 'zig-out/bench-matched.json'
    out.parent.mkdir(exist_ok=True)
    out.write_text(json.dumps(dict(
        summary=summary, memory=memory, peak_rss_kib=rss, trials=trials, notes=notes,
        load_average=[load_before, os.getloadavg()]), indent=2) + '\n')
    print('| Workload | Count | cozmic | cosmic-text | cozmic / cosmic-text | Spread (max/min) |')
    print('|---|---:|---:|---:|---:|---:|')
    for r in summary:
        print(f"| {r['workload']} | {r['glyphs']:,} | {fmt(r['cozmic_ns'])} | {fmt(r['cosmic_ns'])} "
              f"| {r['ratio']:.2f}x | {r['spread']['cozmic']} / {r['spread']['cosmic-text']} |")
    print('\n| Held in memory | Glyphs | cozmic | cosmic-text | cozmic / cosmic-text |')
    print('|---|---:|---:|---:|---:|')
    for r in memory:
        print(f"| {r['held']} | {r['glyphs']:,} | {r['cozmic_bytes'] / 1024:,.0f} KiB "
              f"| {r['cosmic_bytes'] / 1024:,.0f} KiB | {r['ratio']:.2f}x |")
    print('\npeak RSS KiB (max):', {e: max(v) for e, v in rss.items()})
    print('load average:', load_before, os.getloadavg())
    print(*notes, sep='\n')


if __name__ == '__main__':
    main()
