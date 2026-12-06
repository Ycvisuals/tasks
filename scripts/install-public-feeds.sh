#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="$(command -v python3)"
DOMAIN="gui/$(id -u)"
LABEL="local.dot.progress.public-feeds"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
mkdir -p "$(dirname "$PLIST")"
"$PYTHON" - "$PLIST" "$ROOT" "$PYTHON" "$LABEL" <<'PY'
import os, plistlib, sys, tempfile
path,root,python,label=sys.argv[1:]
spec={'Label':label, 'ProgramArguments':['/bin/bash',root+'/scripts/update-public-feeds.sh',python],
      'RunAtLoad': True, 'StartCalendarInterval':{'Minute':0},
      'StandardOutPath':root+'/build/public-feeds.out.log','StandardErrorPath':root+'/build/public-feeds.err.log'}
with tempfile.NamedTemporaryFile(dir=os.path.dirname(path),delete=False) as dest:
    plistlib.dump(spec,dest)
os.replace(dest.name,path)
PY
/usr/bin/plutil -lint "$PLIST"
/bin/launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
/bin/launchctl bootstrap "$DOMAIN" "$PLIST"
/bin/launchctl print "$DOMAIN/$LABEL" | head -60
