# Spectrum curve renderer comparison

Build the standalone optimized harness from the repository root:

```sh
DEVELOPER_DIR=/Applications/Xcode-26.2.0.app/Contents/Developer python3 Tools/RtaCurveRendererBenchmark/build.py
```

Run `build/RtaCurveRendererBenchmark/RtaCurveRendererBenchmark.app/Contents/MacOS/RtaCurveRendererBenchmark`
with `canvas` or `metal`. Each run opens its own window, warms up for three
seconds, measures for twelve seconds, and exits. Run the two modes sequentially
with the window visible. `compare` shows stationary Canvas and Metal views together.

The harness compiles the production renderer, shaders, spectrum calculations,
and Canvas fallback. It supplies deterministic measurements every 60 ms and uses
the production channel palette. One channel exercises the FFT/bass blend;
multiple channels exercise the RTA contours. No USB device or app preferences
are involved.

Options:

- `RTA_BENCH_CHANNELS=8`: number of channels (1–16).
- `RTA_BENCH_SECONDS=20`: measurement duration.
- `no-glow`: disable glow in either renderer.
- `still`: stop changing the signal and disable interpolation.
- `snapshot`: write offscreen Canvas/Metal PNGs and exit. This uses ImageRenderer
  for Canvas and real Metal command encoding/readback for Metal.
- `RTA_BENCH_OUTPUT=/tmp/dspi-metal-curves`: snapshot destination (must exist).
- `RTA_BENCH_SCALE=2`: snapshot backing scale.

CPU is the benchmark process's user plus system time, expressed as a percentage
of one core. It includes signal generation and SwiftUI, but not WindowServer's
CPU. Callback rate is not a display presentation counter: Canvas can redraw
extra times on measurement updates. GPU command timing is available only for
Metal; the zero printed for Canvas means unmeasured. Snapshots should be visually
consistent, with small rasterisation/antialiasing differences; byte identity is
not expected between the two backends.
