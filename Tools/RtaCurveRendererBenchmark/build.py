#!/usr/bin/env python3
"""Standalone Canvas/Metal curve comparison using production sources.

DEVELOPER_DIR=/Applications/Xcode-26.2.0.app/Contents/Developer python3 Tools/RtaCurveRendererBenchmark/build.py
Run the resulting executable with canvas, metal, or compare; optional still/no-glow.
RTA_BENCH_SECONDS (default 12) and RTA_BENCH_CHANNELS (default 1) select the workload.
"""
from pathlib import Path
import plistlib
import subprocess
root = Path(__file__).resolve().parents[2]
out = root / 'build/RtaCurveRendererBenchmark'
app = out / 'RtaCurveRendererBenchmark.app'
binary = app / 'Contents/MacOS/RtaCurveRendererBenchmark'
binary.parent.mkdir(parents=True, exist_ok=True)
(app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'com.weeblabs.RtaCurveRendererBenchmark',
    'CFBundleExecutable': binary.name, 'CFBundleName': 'RtaCurveRendererBenchmark',
    'CFBundlePackageType': 'APPL', 'NSHighResolutionCapable': True,
}))
def section(text, start, end):
    return text[text.index(start):text.index(end, text.index(start))]
source = root / 'DSPi Console'
view = (source / 'SpectrumAnalyserView.swift').read_text()
graph = (source / 'GraphSpectrumOverlay.swift').read_text()
wire = (source / 'SpectrumAnalyser.swift').read_text()
# The harness has no USB or preferences. The small wire/config types are exact
# source extracts; drawing, shaders, smoothing and geometry are production code.
support = 'import SwiftUI\nimport Foundation\n'
support += section(wire, 'struct RtaConfig:', '// MARK: - Subscriptions')
support += section(view, 'struct RtaScale:', '/// Frequencies worth')
support += section(view, 'private struct RtaRenderingActiveKey:', '/// Watches the analyser')
support += section(view, 'final class RtaBarSmoother', '/// Turns the smoothing preference')
support += section(view, 'func rtaBandIsPopulated', '// MARK: - Third-octave bars')
support += graph[graph.index('struct RtaCurveBuilder'):]
# Force the production fallback for the Canvas baseline, with a callback counter.
canvas = section(graph, 'private struct GraphSpectrumCanvas', '// MARK: - Curve building')
canvas = canvas.replace('private struct GraphSpectrumCanvas', 'struct BenchmarkCanvas')
canvas = canvas.replace('if RtaMetalCurveResources.shared != nil {', 'if false {')
canvas = canvas.replace('return Canvas(rendersAsynchronously: true) { ctx, size in',
                        'return Canvas(rendersAsynchronously: true) { ctx, size in\n RtaCurveBenchmarkMetrics.frame()')
support += canvas
support += '''
struct GraphSpectrumOverlay {
    struct Channel: Equatable { let eq: Int; let rta: Int }
    struct Plan: Equatable { let tap: UInt8; let channels: [Channel]; let wantsBins: Bool }
}
func eqCurveColor(eqCh: Int, chOut1: Int) -> Color {
    return ChannelPalette.inputs[eqCh % ChannelPalette.inputs.count]
}
final class RtaEngine {
    struct Snapshot { var tap = RTA_TAP_OUTPUT; var status = RtaStatus() }
    struct Options { var fftOrder: UInt8 = 10 }
    var snapshot = Snapshot()
    var options = Options()
    var caps = RtaCaps()
    var bandCentresHz: [Double] = []
}
'''
(out / 'Support.swift').write_text(support)
(out / 'main.swift').write_text((Path(__file__).parent / 'Benchmark.swift').read_text())
files = ['Constants.swift', 'ChannelPalette.swift', 'RtaRenderCache.swift', 'RtaMetalBars.swift', 'RtaBarShaders.swift',
         'RtaMetalCurves.swift', 'RtaCurveShaders.swift']
subprocess.run(['xcrun', 'swiftc', '-O', '-D', 'RTA_CURVE_BENCHMARK', '-module-cache-path', str(out / 'ModuleCache'),
                str(out / 'main.swift'), str(out / 'Support.swift'), *[str(source / f) for f in files], '-o', str(binary)],
               cwd=root, check=True)
print(binary)
