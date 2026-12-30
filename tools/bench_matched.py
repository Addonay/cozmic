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
    # Building the step also runs the Zig half once.
    subprocess.run(['zig', 'build', 'bench-matched'], cwd=ROOT, check=True, capture_output=True)
    probe = REF / 'src/bin/cozmic-matched.rs'
    created_dir = not probe.parent.exists()
    probe.parent.mkdir(exist_ok=True)
    probe.write_bytes((ROOT / 'benches/upstream/matched_probe.rs').read_bytes())
    cargo = ['cargo', 'build', '--quiet', '--release', '--bin', 'cozmic-matched']
    try:
        subprocess.run(cargo, cwd=REF, check=True)
        subprocess.run(cargo + ['--features', 'shape-run-cache', '--target-dir', 'target/run-cache'],
                       cwd=REF, check=True)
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
    return rows, rss, re.findall(r'COLRV1 .*', body)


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
    notes = []
    load_before = os.getloadavg()
    for trial in range(TRIALS):
        for engine in sorted(trials, reverse=trial % 2 == 1):
            if engine == 'cozmic':
                rows, peak, _ = run(zig, ROOT)
            else:
                rows, peak, notes = run(RUST, REF)
                rows |= run(RUST_WARM, REF)[0]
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
    out = ROOT / 'zig-out/bench-matched.json'
    out.parent.mkdir(exist_ok=True)
    out.write_text(json.dumps(dict(
        summary=summary, peak_rss_kib=rss, trials=trials, notes=notes,
        load_average=[load_before, os.getloadavg()]), indent=2) + '\n')
    print('| Workload | Count | cozmic | cosmic-text | cozmic / cosmic-text | Spread (max/min) |')
    print('|---|---:|---:|---:|---:|---:|')
    for r in summary:
        print(f"| {r['workload']} | {r['glyphs']:,} | {fmt(r['cozmic_ns'])} | {fmt(r['cosmic_ns'])} "
              f"| {r['ratio']:.2f}x | {r['spread']['cozmic']} / {r['spread']['cosmic-text']} |")
    print('\npeak RSS KiB (max):', {e: max(v) for e, v in rss.items()})
    print('load average:', load_before, os.getloadavg())
    print(*notes, sep='\n')


if __name__ == '__main__':
    main()
