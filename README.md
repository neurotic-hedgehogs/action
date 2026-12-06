# neurotic-hedgehogs/action

GitHub Action for the scape pipeline. Add to `.github/workflows/hedgehogs.yml`:

```yaml
name: hedgehogs
on: [pull_request]
permissions:
  contents: read        # the action only reads the repo
  pull-requests: write  # only so it can post the 🦔 comment
jobs:
  hedgehogs:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: neurotic-hedgehogs/action@v1
        with:
          app: app/main.py            # optional, auto-detected
          project_key: ${{ secrets.HEDGEHOGS_PROJECT_KEY }}
```

## What it does (all in your runner)

1. `nh scape build` — distills your FastAPI app into a local scape (`.hedgehogs/scape.json`).
2. `nh evolve --scape` — evolves regression probes against the scape, uploads the run.
3. `nh run --scape --pack hedgehogs/pack.json` — replays the previous pack, uploads verdicts.
4. Posts the 🦔 summary comment on the PR. Always exits 0.

## Trust properties

- The scape **never leaves your runner**. Only findings/metadata are POSTed to the dashboard.
- Fork PRs are skipped entirely (no secrets to untrusted code).
- The engine is bundled as a **native (Cython-compiled) wheel** in `dist/` — every module
  is a compiled `.so`, no Python source or bytecode ships. The engine source lives in a
  separate private repo. Built for Linux cp311 by `.github/workflows/release.yml`; run
  `scripts/build-wheel.sh` only to build a local-OS wheel for testing.
