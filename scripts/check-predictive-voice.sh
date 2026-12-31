#!/usr/bin/env bash
# Replay speech through the debug app. The app records proposed dispatches instead of executing them.
set -euo pipefail
cd "$(dirname "$0")/.."
app=.build/Windwake.app/Contents/MacOS/Openfall
[[ -x "$app" ]] || { echo "Build Windwake with WINDWAKE_CONFIG=debug first." >&2; exit 1; }
# Do not launch the normal GUI if the bundle is a release build.
grep -aq -- '--predictive-check' "$app" || { echo "A debug build is required." >&2; exit 1; }
"$app" --predictive-check
"$app" --early-speech
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
record() {
  say -v Samantha --file-format=WAVE --data-format=LEI16@16000 -o "$work/$1.wav" "$2"
}
record open 'Open Calculator'
record correction 'Open Notes, actually open Calculator'
record cancel 'Open Notes, never mind'
"$app" --hear-wav --predictive --parakeet "$work/open.wav" "$work/correction.wav" "$work/cancel.wav" > "$work/events"
python3 - "$work/events" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.startswith('{')]
if len(rows) != 3:
    raise SystemExit('Expected three replay results')
for row in rows:
    actions = row['actions']
    expected = [] if row['file'] == 'cancel.wav' else [('open', 'Calculator')]
    if row['tasks'] or [(a['kind'], a['target']) for a in actions] != expected:
        raise SystemExit(f"Unexpected dispatch for {row['file']}: {actions}, {row['tasks']}")
    if actions:
        at = actions[0]['at']
        if row['file'] == 'open.wav' and (not row['finalTexts'] or at >= row['finalTexts'][-1]['at']):
            raise SystemExit('Expected a single app dispatch before the final transcript')
        print(f"{row['file']}: last word to dispatch {1000*(at-row['lastWord']):.0f} ms, "
              f"lead over final transcript {1000*(row['finalTexts'][-1]['at']-at):.0f} ms")
    else:
        print("Cancelled with no dispatch")
PY
