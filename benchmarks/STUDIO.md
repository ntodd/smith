# Studio preview measurements

The [benchmark](studio.exs) renders a 12-triangle box and a 12,380-triangle
keypad with three recessed buttons at 720 × 540. The two renderers share
the camera, tessellation settings, material colors and PNG encoder.
[Raw measurements](studio.csv) include the default raster baseline for
[performance tracking](https://github.com/ntodd/smith/issues/4).

## Reproduce

Use an OCEx build with `OCEx.Raytrace`. This run used
[the native PR commit](https://github.com/ntodd/ocex/commit/c6752d9e0e14ef060cba824367fd5d47645cbe4b).
For a local checkout at that revision, run from Smith with OCCT installed.

```sh
export OCEX_PATH=../ocex MIX_ENV=test MIX_BUILD_ROOT=_build/studio
export ERL_FLAGS='+S 4:4'
mix deps.get
mix compile
mix run --no-compile benchmarks/studio.exs 3 8 > studio.csv
```

Arguments select trials per preset and native threads per job. Images go
to `output/studio`. Repeat on the same machine before comparing changes.
The script checks the instrumented and paired PNGs against an ordinary
`Smith.Render.png/2` call on the same build. Cross-platform tests compare
silhouettes and color ranges since pixel rounding can vary.

## Results

Measured on an Apple M5 Max, arm64 macOS 27.3, 128 GiB RAM, Apple Clang 21,
OCCT 7.9.3, Elixir 1.20.4 and OTP 29.1.1. The CMake build used RelWithDebInfo.
Four BEAM schedulers and eight native threads per studio job were available.
The table shows independent medians of three warm trials in milliseconds
except peak memory. The blank raster stages run together in Elixir.

| Model | Mode | Scene | Pack | Build | Trace | Transport | PNG | Total | Peak helper MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Box | Raster | | | | | | | 141.47 | |
| Box | Draft | 0.46 | 0.006 | 0.003 | 9.22 | 3.23 | 37.11 | 50.12 | 2.91 |
| Box | Final | 0.47 | 0.006 | 0.003 | 70.87 | 3.86 | 36.28 | 111.46 | 2.89 |
| Keypad | Raster | | | | | | | 1338.35 | |
| Keypad | Draft | 28.06 | 1.34 | 1.63 | 120.11 | 4.37 | 28.12 | 184.97 | 6.70 |
| Keypad | Final | 26.34 | 0.83 | 1.67 | 1060.26 | 4.47 | 26.88 | 1120.88 | 6.66 |

Each source is evaluated once and each mode warmed up once. Timing starts
at the evaluated result and ends with the PNG in memory. Scene preparation
includes tessellation and fitting. Packing creates the binary request (863
or 328,448 bytes). Build includes decoding and tree construction. Transport
is the worker round trip less build and trace, including scheduling, startup,
pipes and exit. PNG includes scanline assembly, metadata and compression.
Peak is the child process's maximum resident size reported by `getrusage`.
It excludes the BEAM, OCCT in the parent and concurrent workers.

One pair of simultaneous calls per mode took 54 ms and 125 ms for the box
(draft and final), and 250 ms and 1,302 ms for the keypad. These are elapsed
times for both images together. OCEx rejects a third active job with
`:renderer_busy`. In this run PNG compression dominated the small draft,
while tracing took about 95% of the large final render. The latter spent
under 6 ms packing and transporting the scene.
