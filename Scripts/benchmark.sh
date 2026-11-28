#!/bin/bash
#
# Run Ollin's GPU micro-benchmarks on THIS GPU and recommend per-tier quality values.
#
# Each one renders a representative scene across a sweep of its quality parameter, measures the
# true per-frame GPU time (vsync-independent, from command-buffer timestamps), and prints
# the count that holds 60/120 fps plus a suggested .performance/.default/.detail mapping.
# Run it on each machine you care about (Intel Mac, M-series, …) to tune the per-GPU values
# in MetalRenderer.resolveShadowSamples / resolveDofTaps / resolveSSAOSamples.
#
#   shadows — soft-shadow ray count (RT GPUs only; cube-fallback cost otherwise),
#             measured at the live window drawable resolution.
#   dof     — depth-of-field bokeh tap count, measured at the `.defocus` layer's canvas size.
#   ssao    — ambient-occlusion hemisphere sample count, measured at the
#             `.ambientOcclusion` layer's canvas size.
#   raymarch: raymarched-3D-SDF (drawSDF3D) camera-march step count, measured at the live
#             drawable (the fullscreen sphere-tracer runs in the main pass at the drawable).
#             Also what a field costs beside a traced shadow against a mapped one, and
#             what dividing a march into passes costs on a light field (1 to 16 passes).
#   lights  : what the per-tile light grid buys. A courtyard of lamps rendered with the
#             grid culling and with every tile taking every light, at a sweep of counts.
#   lightsets: what per-batch lighting costs and buys. A hall of rooms drawn as one light
#             set holding every lamp, and as one set per room, at the same geometry.
#   loops   : what a loop costs at each precision. A feedback layer in half float and in
#             single precision, bare, under a blur, and under a bloom, and a canvas kept
#             between frames at each precision; time a frame and memory. One process,
#             the GPU kept saturated (it prints its own table, not a tier mapping).
#
# Usage:
#   Scripts/benchmark.sh                 # all benchmarks at their default resolutions
#   Scripts/benchmark.sh dof             # just depth of field
#   Scripts/benchmark.sh ssao            # just ambient occlusion
#   Scripts/benchmark.sh raymarch        # just raymarched 3D SDF fields
#   Scripts/benchmark.sh shadows 1600    # just shadows at a specific square resolution
#   Scripts/benchmark.sh all 1600        # all at a resolution
#
set -euo pipefail
cd "$(dirname "$0")/.."
export OLLIN_BENCH=1

case "${1:-all}" in
  shadows)  filter="ShadowBenchmarkTests" ;;
  dof)      filter="DofBenchmarkTests" ;;
  ssao)     filter="SSAOBenchmarkTests" ;;
  ssr)      filter="SSRBenchmarkTests" ;;
  raymarch) filter="RaymarchBenchmarkTests" ;;
  instancing) filter="MeshInstanceBenchmarkTests" ;;
  field)    filter="MeshFieldBenchmarkTests" ;;
  strands)  filter="StrandBenchmarkTests" ;;
  ocean)    filter="OceanBenchmarkTests" ;;
  lights)   filter="ManyLightsBenchmarkTests" ;;
  lightsets) filter="LightSetBenchmarkTests" ;;
  loops)    filter="FeedbackPrecisionBenchmarkTests" ;;
  all)      filter="BenchmarkTests" ;;   # substring matches all suites
  *) echo "usage: $0 [all|shadows|dof|ssao|ssr|raymarch|instancing|field|strands|ocean|lights|lightsets|loops] [resolution]" >&2; exit 1 ;;
esac
[ "${2:-}" != "" ] && export OLLIN_BENCH_RES="$2"

# Run only the gated benchmark test(s); surface just their report blocks.
swift test --filter "$filter" 2>&1 | awk '/=== Ollin .*benchmark/,/=== end ===/'
