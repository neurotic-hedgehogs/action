#!/usr/bin/env bash
# neurotic-hedgehogs pipeline — runs entirely in the customer's runner.
# The scape never leaves the runner; only the run bundle (findings/metadata)
# is POSTed to the dashboard.
set -uo pipefail

# Defense-in-depth: never run under pull_request_target (fork code + base secrets).
if [ "${GITHUB_EVENT_NAME:-}" = "pull_request_target" ]; then
  echo "🦔 refusing to run on pull_request_target (would expose the project key to fork code). Use pull_request." >&2
  exit 1
fi

APP="${NH_APP:-}"
CONFIG="${NH_CONFIG:-hedgehogs.json}"
SEED="${NH_SEED:-0}"
API_URL="${NH_API_URL:-https://neurotic-hedgehogs.com}"
WORK=.hedgehogs
mkdir -p "$WORK" hedgehogs runs/latest

# Bound every heavy step so a pathological app/test can't hang CI (coreutils `timeout`,
# present on GitHub runners; a no-op locally if unavailable).
if command -v timeout >/dev/null 2>&1; then TO="timeout ${NH_TIMEOUT:-900}"; else TO=""; fi

# patch api_url into a working copy of the config (personas/logins preserved)
if [ -f "$CONFIG" ]; then
  python - "$CONFIG" "$WORK/config.json" "$API_URL" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
cfg["api_url"] = sys.argv[3]
cfg.setdefault("upload", True)
json.dump(cfg, open(sys.argv[2], "w"))
PY
  CONFIG="$WORK/config.json"
fi

# --- resolve app path (auto-detect; optional — only the fallback build needs it) ---
if [ -z "$APP" ]; then
  for cand in app/main.py app.py main.py src/main.py; do
    [ -f "$cand" ] && APP="$cand" && break
  done
fi

# --- acquire the scape ---------------------------------------------------------------
# Headline path: record a scape from the customer's EXISTING tests (no extra boot, no
# writes beyond what their tests already do). Fallback: a read-only in-process build.
SCAPE="$WORK/scape.json"
rm -f "$SCAPE"

TEST_CMD="${NH_TEST_COMMAND:-}"
if [ -z "$TEST_CMD" ] && { [ -f conftest.py ] || [ -d tests ] || ls test_*.py >/dev/null 2>&1; }; then
  # `python -m pytest` (not bare `pytest`) so a packaged app (`app/` + `tests/`) imports —
  # python -m puts the repo root on sys.path; bare pytest does not, which silently breaks
  # `from app.main import app` and records an empty scape.
  TEST_CMD="python -m pytest -q"   # auto-detected a pytest suite
fi

TEST_WARN=""
if [ -n "$TEST_CMD" ]; then
  echo "🦔 recording a scape from your tests: $TEST_CMD"
  # the engine's pytest plugin records every TestClient request when NH_SCAPE_RECORD=1
  TEST_RC=0
  NH_SCAPE_RECORD=1 NH_SCAPE_OUT="$SCAPE" NH_SCAPE_CONFIG="$CONFIG" $TO $TEST_CMD || TEST_RC=$?
  # A failing test command means the recorded scape may be PARTIAL — surface it instead of silently
  # treating the recording as authoritative (we still don't block the build).
  if [ "$TEST_RC" -ne 0 ]; then
    TEST_WARN="Your test command (\`$TEST_CMD\`) exited non-zero (code $TEST_RC) — the recorded scape may be partial, so findings could be incomplete."
    echo "🦔 WARNING: $TEST_WARN" >&2
  fi
  # A scape with no transitions means the tests exercised no requests (e.g. a collection/
  # import error, or the recorder isn't wired) — discard it so we don't "succeed" with an empty
  # scape; the build fallback below then runs instead of evolving on nothing.
  if [ -s "$SCAPE" ] && ! python -c "import json,sys; sys.exit(0 if json.load(open('$SCAPE')).get('transitions') else 1)" 2>/dev/null; then
    echo "🦔 recorded scape has no transitions (did the tests run? check for import/collection errors) — falling back to a build" >&2
    rm -f "$SCAPE"
  fi
fi

if [ ! -s "$SCAPE" ]; then
  # fallback: build in-process over ASGI. Honors allow_writes in hedgehogs.json
  # (default false = read-only, zero DB writes).
  if [ -z "$APP" ] || [ ! -f "$APP" ]; then
    # No scape AND no Python app to build from. For a non-pytest stack this usually means the
    # recorder isn't wired — don't just exit 0 with a buried stderr line (a silent green check
    # that found nothing); write a visible PR comment so the customer knows the run was empty.
    if [ -n "$TEST_CMD" ]; then
      MSG="Your tests ran (\`$TEST_CMD\`) but **recorded no requests** — is the NH recorder wired into your test suite? See your stack's integration README. ${TEST_WARN}"
    else
      MSG="No scape was produced — add pytest tests, set \`test_command\`, or set \`app\` in your config."
    fi
    echo "🦔 $MSG" >&2
    { echo "### 🦔 neurotic-hedgehogs"; echo; echo "⚠️ $MSG"; echo;
      echo "_The check still passed — neurotic-hedgehogs never blocks your build._"; } > "$WORK/PR_COMMENT.md"
    exit 0   # never fail the customer's build
  fi
  echo "🦔 building a scape in-process (app=$APP)"
  $TO nh scape build --app "$APP" --config "$CONFIG" --out "$SCAPE" || exit 0
fi

# --- fresh evolution on this PR's scape (uploads the run) ---
$TO nh evolve --config "$CONFIG" --scape "$SCAPE" \
    --pack "$WORK/pack-pr.json" --seed "$SEED" --out runs/latest 2>&1 | tee "$WORK/evolve.log" || true

# --- surface-3: merge flagship access-control findings from the record-path live sweep ---
# The stateless scape can't represent create-then-cross-access, so record.finalize() runs an
# in-process live sweep (Tier 2: needs personas + allow_writes) and drops a sidecar next to the
# scape. Merge its verified BOLA/IDOR/BFLA findings into the PR comment + local findings; emit a
# visible note either way (never a silent gap). NB: these are merged post-evolve, so they appear
# in the PR comment and local findings.jsonl; dashboard upload of them is a follow-up.
FLAGSHIP_NOTE=""
FLAG_SIDE="$SCAPE.flagship.jsonl"; FLAG_NOTE="$SCAPE.flagship.note"
if [ -s "$FLAG_SIDE" ]; then
  cat "$FLAG_SIDE" >> runs/latest/findings.jsonl 2>/dev/null || true
  NFLAG=$(grep -c . "$FLAG_SIDE" 2>/dev/null || echo 0)
  FLAGSHIP_NOTE="🔒 **Live access-control sweep:** ${NFLAG} verified BOLA/IDOR/BFLA finding(s) the stateless scape can't reach."
elif [ -f "$FLAG_NOTE" ]; then
  FLAGSHIP_NOTE="🔒 **Access-control (BOLA/IDOR/BFLA):** $(cat "$FLAG_NOTE")"
fi

# capture the dashboard run URL the upload printed → action outputs + the PR comment
DASH_URL=$(grep -oE 'https?://[^ ]+/dashboard/runs/[A-Za-z0-9-]+' "$WORK/evolve.log" | head -1 || true)
RUN_ID=$(printf '%s' "$DASH_URL" | grep -oE '[A-Za-z0-9-]+$' || true)
if [ -n "${GITHUB_OUTPUT:-}" ] && [ -n "$DASH_URL" ]; then
  echo "run_id=$RUN_ID" >> "$GITHUB_OUTPUT"
  echo "dashboard_url=$DASH_URL" >> "$GITHUB_OUTPUT"
fi

# billing notice (HTTP 402 / run declined) → tell the customer why the run is missing
BILLING_RAW=$(grep -oE 'BILLING_NOTICE:: .*' "$WORK/evolve.log" | head -1 | sed 's/BILLING_NOTICE:: //' || true)
BILLING_MSG=""; BILLING_URL=""
if [ -n "$BILLING_RAW" ]; then
  BILLING_MSG="${BILLING_RAW% :: *}"
  BILLING_URL="${BILLING_RAW##* :: }"
  [ "$BILLING_URL" = "$BILLING_MSG" ] && BILLING_URL=""
fi

# --- replay the previous pack on this PR's scape (uploads verdicts) ---
PREV=hedgehogs/pack.json
[ -f "$PREV" ] || PREV="$WORK/pack-pr.json"
$TO nh run --config "$CONFIG" --scape "$SCAPE" --pack "$PREV" --out runs/replay || true

# --- compose the PR comment ---
python - "$WORK" runs/latest runs/replay "${DASH_URL:-}" "${BILLING_MSG:-}" "${BILLING_URL:-}" "${FLAGSHIP_NOTE:-}" > "$WORK/PR_COMMENT.md" <<'PY'
import json, sys, collections
from pathlib import Path
work, ev_out, rp_out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
dash_url = sys.argv[4] if len(sys.argv) > 4 else ""
billing_msg = sys.argv[5] if len(sys.argv) > 5 else ""
billing_url = sys.argv[6] if len(sys.argv) > 6 else ""
flagship_note = sys.argv[7] if len(sys.argv) > 7 else ""
def metrics(p):
    f = p / "metrics.json"
    return json.load(open(f)) if f.exists() else {}
ev, rp = metrics(ev_out), metrics(rp_out)
findings = [json.loads(l) for l in open(ev_out / "findings.jsonl")] if (ev_out / "findings.jsonl").exists() else []
verdicts = rp.get("verdicts", [])
tally = collections.Counter(v["verdict"] for v in verdicts)
by_class = collections.Counter(f["cls"] for f in findings if f.get("verified"))
lines = ["### 🦔 neurotic-hedgehogs",
         "",
         f"**Pack replay on this PR's scape:** {tally.get('confirmed',0)} confirmed · "
         f"{tally.get('changed',0)} changed · {tally.get('stale',0)} stale",
         f"**Fresh evolution:** {len([f for f in findings if f.get('verified')])} verified findings (simulated tier)",
         ""]
if by_class:
    lines += ["| class | count |", "|---|---|"] + [f"| {c} | {n} |" for c, n in by_class.most_common(8)] + [""]
if flagship_note:
    lines += [flagship_note, ""]
lines += ["⚠️ Findings are **simulated (scape)** — the app was distilled in this runner; nothing was sent to our servers except these findings."]
if billing_msg:
    notice = f"> 💳 **This run was not saved to your dashboard.** {billing_msg}"
    if billing_url:
        notice += f" [Manage billing →]({billing_url})"
    lines += [notice, "", "_The check still passed — neurotic-hedgehogs never blocks your build._"]
elif dash_url:
    lines += [f"**Dashboard:** {dash_url}"]
else:
    lines += ["Dashboard: see the run link in the workflow summary."]
print("\n".join(lines))
PY

if [ -n "${HEDGEHOGS_PROJECT_KEY:-}" ]; then
  echo "🦔 done — scape stayed local; findings uploaded to the dashboard."
else
  echo "🦔 done — scape stayed local; no project key set, so nothing was uploaded."
fi
