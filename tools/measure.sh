#!/bin/zsh
# uso: measure.sh <rótulo> <desktop|video|idle> [segundos]
set -u
LABEL=$1; MODE=$2; SECS=${3:-30}
DIR=${0:A:h}; OUT=${TMPDIR:-/tmp}/tabletmonitor-results; mkdir -p $OUT
ADB=~/Library/Android/sdk/platform-tools/adb
if [[ $MODE != idle ]]; then
  open -a Safari "file://$DIR/load.html#$MODE"
  sleep 2
  osascript -e 'tell application "Safari" to activate' \
            -e 'tell application "Safari" to set bounds of front window to {0, 0, 1440, 900}' \
            -e 'tell application "Safari" to do JavaScript "location.reload()" in front document' >/dev/null 2>&1
fi
sleep 6   # aquecimento
LOGSTART=$(wc -l < /tmp/tabletmonitor.log)
$ADB logcat -c
sleep $SECS
tail -n +$((LOGSTART+1)) /tmp/tabletmonitor.log | grep STATS | sed 's/.*STATS //' > $OUT/$LABEL-$MODE-mac.txt
$ADB logcat -d -s TMStats | grep STATS | sed 's/.*STATS //' > $OUT/$LABEL-$MODE-tab.txt
[[ $MODE != idle ]] && osascript -e 'tell application "Safari" to close front window' >/dev/null 2>&1
python3 - "$OUT/$LABEL-$MODE-mac.txt" "$OUT/$LABEL-$MODE-tab.txt" <<'EOF'
import sys, statistics as st
def load(p):
    rows=[]
    for l in open(p):
        d={}
        for kv in l.split():
            k,v=kv.split('=')
            d[k]=v
        rows.append(d)
    return rows
for side,p in (('MAC',sys.argv[1]),('TABLET',sys.argv[2])):
    rows=load(p)
    if not rows: print(side,'sem dados'); continue
    out=[]
    for k in rows[0]:
        vals=rows[0][k]
        if '/' in vals:
            a=[float(r[k].split('/')[0]) for r in rows]; b=[float(r[k].split('/')[1]) for r in rows]
            out.append(f"{k}={st.mean(a):.1f}/{st.mean(b):.1f}")
        else:
            a=[float(r[k]) for r in rows]
            out.append(f"{k}={st.mean(a):.1f}" if k not in('drop','late','key') else f"{k}={sum(a):.0f}")
    print(f"{side} ({len(rows)} janelas): "+'  '.join(out))
EOF
