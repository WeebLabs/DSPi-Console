#!/usr/bin/env python3
"""Build a standalone Release benchmark using the production Metal renderer.

DEVELOPER_DIR must point at the Xcode used for the app (26.2 here).
Run the resulting executable with 'canvas' or 'metal'; optional 'still'.
RTA_BENCH_SECONDS and RTA_BENCH_CHANNELS control measurement duration/count.
"""
from pathlib import Path
import os
import plistlib
import subprocess

root = Path(__file__).resolve().parents[2]
out = root / 'build/RtaRendererBenchmark'
app = out / 'RtaRendererBenchmark.app'
resources = app / 'Contents/Resources'
binary = app / 'Contents/MacOS/RtaRendererBenchmark'
resources.mkdir(parents=True, exist_ok=True)
binary.parent.mkdir(parents=True, exist_ok=True)
(app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'com.weeblabs.RtaRendererBenchmark',
    'CFBundleExecutable': binary.name, 'CFBundleName': 'RtaRendererBenchmark',
    'CFBundlePackageType': 'APPL', 'NSHighResolutionCapable': True,
}))
source = (root / 'DSPi Console/SpectrumAnalyserView.swift').read_text()
start = source.index('final class RtaBarSmoother {')
end = source.index('/// The two filters one bars view needs', start)
(out / 'Smoother.swift').write_text('import Foundation\n' + source[start:end])
(out / 'main.swift').write_text((Path(__file__).parent / 'Benchmark.swift').read_text())
def run(*args):
    subprocess.run(args, check=True, cwd=root)
run('xcrun', 'swiftc', '-O', '-D', 'RTA_RENDER_BENCHMARK', '-module-cache-path', str(out / 'ModuleCache'),
    str(out / 'main.swift'), str(out / 'Smoother.swift'), str(root / 'DSPi Console/RtaMetalBars.swift'),
    str(root / 'DSPi Console/RtaBarShaders.swift'), '-o', str(binary))
print(binary)
