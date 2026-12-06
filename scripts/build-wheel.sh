#!/usr/bin/env bash
# Build the bundled engine wheel into dist/ with STRONG anti-extraction:
# every module is compiled by Cython to a native .so and the .py/.c sources are
# removed, so the shipped wheel contains no readable Python source or bytecode.
#
# PLATFORM: a native wheel is tagged for the exact OS + CPython it was built on
# (e.g. cp311-cp311-linux_x86_64). The Action runs on ubuntu-latest / Python 3.11,
# so the SHIPPED wheel MUST be built on Linux + 3.11 — use the release workflow
# (.github/workflows/release.yml, ubuntu-22.04). Building on macOS here produces a
# macos wheel that is fine for LOCAL testing but will NOT install on the runner.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$HERE/../../neurotic-hedgehogs"          # private engine repo (source)
OUT="$HERE/../dist"

PY="${PYTHON311:-python3.11}"
if ! "$PY" -c 'import sys; raise SystemExit(0 if sys.version_info[:2]==(3,11) else 1)' 2>/dev/null; then
  echo "error: need Python 3.11 (the runner's version) to build the engine wheel; set PYTHON311=/path/to/python3.11" >&2
  exit 1
fi
case "$(uname -s)" in
  Linux) : ;;
  *) echo "⚠️  building on $(uname -s): this wheel is for LOCAL testing only — the shipped wheel must be built on Linux (release.yml)." >&2 ;;
esac

BUILD="$(mktemp -d)"
BENV="$BUILD/venv"
"$PY" -m venv "$BENV"
"$BENV/bin/pip" install --quiet --upgrade pip setuptools wheel cython

# stage the engine source into an isolated build root
cp -r "$ENGINE/src/neurotic_hedgehogs" "$BUILD/"
cd "$BUILD"

# phase 1 — compile every .py to a native .so in place.
# EXCEPT record.py: it defines pytest hook functions and pluggy will not accept
# Cython-compiled callables as hooks — it must stay importable Python. It is only
# recorder plumbing (ASGI middleware + scape serialization), not core IP, so it
# ships as sourceless .pyc instead.
cat > _build.py <<'PY'
import glob, os
from setuptools import setup, Extension
from Cython.Build import cythonize
mods = [Extension(f[:-3].replace(os.sep, "."), [f])
        for f in glob.glob("neurotic_hedgehogs/**/*.py", recursive=True)
        if os.path.basename(f) != "record.py"]
setup(name="x", script_args=["build_ext", "--inplace"],
      ext_modules=cythonize(mods, language_level=3, quiet=True,
                            # annotation_typing OFF: Typer/Pydantic use annotations as
                            # metadata, not C types — leaving it on breaks their defaults
                            compiler_directives={"annotation_typing": False,
                                                 "always_allow_keywords": True}))
PY
"$BENV/bin/python" _build.py

# record.py → sourceless .pyc (stays loadable by pluggy, source not shipped)
"$BENV/bin/python" -c "import py_compile; py_compile.compile('neurotic_hedgehogs/record.py', cfile='neurotic_hedgehogs/record.pyc', doraise=True)"

# phase 2 — remove ALL source/intermediate; keep compiled .so + record.pyc
find neurotic_hedgehogs -name '*.py' -delete
find neurotic_hedgehogs -name '*.c' -delete
rm -f _build.py
VER="$(grep -E '^version' "$ENGINE/pyproject.toml" | head -1 | sed -E 's/.*"([^"]+)".*/\1/')"
VER="${VER:-0.1.0}"
cat > setup.py <<PY
from setuptools import setup, Distribution
class Bin(Distribution):
    def has_ext_modules(self): return True          # force a platform-tagged wheel
setup(name="neurotic-hedgehogs", version="$VER", distclass=Bin,
      packages=["neurotic_hedgehogs", "neurotic_hedgehogs.eval"],
      package_data={"neurotic_hedgehogs": ["*.so", "*.pyc"], "neurotic_hedgehogs.eval": ["*.so"]},
      include_package_data=True,
      entry_points={"console_scripts": ["nh = neurotic_hedgehogs.cli:app"],
                    "pytest11": ["neurotic_hedgehogs = neurotic_hedgehogs.record"]})
PY
"$BENV/bin/python" setup.py bdist_wheel >/dev/null 2>&1

WHEEL="$(ls dist/*.whl)"
# sanity: no readable Python source may leak (record.pyc is the only allowed bytecode)
if "$BENV/bin/python" - "$WHEEL" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
bad = [f for f in z.namelist()
       if f.endswith(".py") or (f.endswith(".pyc") and not f.endswith("record.pyc"))]
sys.exit(1 if bad else 0)
PY
then :
else echo "error: wheel leaks Python source/bytecode — sealing failed" >&2; exit 1; fi

mkdir -p "$OUT"
rm -f "$OUT"/neurotic_hedgehogs-*.whl
cp "$WHEEL" "$OUT/"
echo "built sealed engine wheel: $(basename "$WHEEL") → dist/ (native .so only, no source)"
