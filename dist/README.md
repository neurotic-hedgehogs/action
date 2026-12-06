# dist/ — the sealed engine wheel

The bundled wheel is a **native (Cython-compiled) `cp311` wheel built for Linux x86_64**
(the GitHub Actions runner). It is produced by `.github/workflows/release.yml` and committed
here — do NOT hand-build it on macOS/Windows (that wheel won't install on the runner).

Build locally only for testing: `bash scripts/build-wheel.sh` (tags the wheel for your OS).
