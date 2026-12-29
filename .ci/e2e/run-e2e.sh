#!/usr/bin/env bash
# Headless smoke test: fresh data dir -> launch a vanilla instance with an offline
# account under Xvfb -> pass when the game builds its texture atlases (rendering works).
# Usage: run-e2e.sh [mc_version] [timeout_secs]
# Env: LAUNCHER, JAVA, XVFB, CACHE (shared game-file cache), WORK (run dirs go here)
#      AUTO_JAVA=<mojang|adoptium|azul>  let the launcher download Java itself
#      EXPECT_JAVA=<major>               with AUTO_JAVA, the Java version it must pick
set -uo pipefail

MC_VERSION=${1:-1.21.1}
TIMEOUT=${2:-300}
LAUNCHER=${LAUNCHER:-polymc}
AUTO_JAVA=${AUTO_JAVA:-}
EXPECT_JAVA=${EXPECT_JAVA:-}
[ -z "$AUTO_JAVA" ] && JAVA=${JAVA:-$(command -v java)}
XVFB=${XVFB:-Xvfb}
CACHE=${CACHE:-$PWD/mc-cache}
WORK=${WORK:-$PWD/runs}
DISPLAY_NUM=${DISPLAY_NUM:-:97}
USER_NAME=E2ETester

mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXX")
DATA=$RUN/data
mkdir -p "$DATA/instances/e2e" "$CACHE"/{assets,libraries,meta,versions,cache}
for d in assets libraries meta versions cache; do ln -s "$CACHE/$d" "$DATA/$d"; done

cat > "$DATA/polymc.cfg" <<EOF
Language=en_US
IgnoreJavaWizard=true
MaxMemAlloc=2048
MinMemAlloc=512
EOF
if [ -n "$AUTO_JAVA" ]; then
  # no JavaPath, so a failed download has nothing to fall back to
  printf 'AutomaticJava=true\nAutomaticJavaProvider=%s\n' "$AUTO_JAVA" >> "$DATA/polymc.cfg"
else
  printf 'AutomaticJava=false\nJavaPath=%s\n' "$JAVA" >> "$DATA/polymc.cfg"
fi

# offline account, same shape MinecraftAccount::createOffline() saves
UUID=$(python3 -I -c "import hashlib,sys;h=bytearray(hashlib.md5(b'OfflinePlayer:'+sys.argv[1].encode()).digest());h[6]=h[6]&0x0f|0x30;h[8]=h[8]&0x3f|0x80;print(h.hex())" "$USER_NAME")
cat > "$DATA/accounts.json" <<EOF
{"formatVersion":3,"accounts":[{"type":"Offline","active":true,
 "ygg":{"token":"offline","iat":$(date +%s),"extra":{"userName":"$USER_NAME","clientToken":"$(tr -d - < /proc/sys/kernel/random/uuid)"}},
 "profile":{"id":"$UUID","name":"$USER_NAME","skin":{"id":"","url":"","variant":""},"capes":[]},
 "entitlement":{"ownsMinecraft":true,"canPlayMinecraft":true}}]}
EOF

printf 'InstanceType=OneSix\nname=e2e\n' > "$DATA/instances/e2e/instance.cfg"
cat > "$DATA/instances/e2e/mmc-pack.json" <<EOF
{"formatVersion":1,"components":[{"uid":"net.minecraft","version":"$MC_VERSION","important":true}]}
EOF

XVFB_PID=
if ! [ -e "/tmp/.X11-unix/X${DISPLAY_NUM#:}" ]; then
  "$XVFB" "$DISPLAY_NUM" -screen 0 1280x720x24 -nolisten tcp >"$RUN/xvfb.log" 2>&1 &
  XVFB_PID=$!
  for _ in $(seq 50); do [ -e "/tmp/.X11-unix/X${DISPLAY_NUM#:}" ] && break; sleep 0.1; done
fi

export DISPLAY=$DISPLAY_NUM LIBGL_ALWAYS_SOFTWARE=1 QT_QPA_PLATFORM=xcb
T0=$(date +%s.%N)
setsid "$LAUNCHER" --dir "$DATA" --launch e2e >"$RUN/launcher.out" 2>&1 &
LPID=$!

cleanup() {
  kill -- -"$LPID" 2>/dev/null; sleep 1; kill -9 -- -"$LPID" 2>/dev/null
  [ -n "$XVFB_PID" ] && kill "$XVFB_PID" 2>/dev/null
}
trap cleanup EXIT

GAMELOG=$DATA/instances/e2e/.minecraft/logs/latest.log
# stage name | file | pattern (first match wins, stages recorded in any order)
STAGES=()
[ -n "$AUTO_JAVA" ] && STAGES+=("Java downloaded|$RUN/launcher.out|JavaRuntime::InstallTask.*succeeded")
STAGES+=(
  "files ready (meta+libs+assets)|$RUN/launcher.out|ScanModFolders.*succeeded"
  "game JVM up (Setting user)|$GAMELOG|Setting user:"
  "rendering (texture atlas built)|$GAMELOG|Created: .*(minecraft:textures/atlas|textures-atlas)"
)
declare -A T
elapsed() { awk -v a="$T0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}'; }

RESULT=FAIL; REASON="timeout after ${TIMEOUT}s"
END=$(( $(date +%s) + TIMEOUT ))
while (( $(date +%s) < END )); do
  for s in "${STAGES[@]}"; do
    IFS='|' read -r name file pat <<<"$s"
    [ -z "${T[$name]:-}" ] && [ -f "$file" ] && grep -qE "$pat" "$file" && T[$name]=$(elapsed)
  done
  # while the game runs, note which java binary it runs on
  if [ -z "${GAME_JAVA:-}" ] && [ -n "${T["game JVM up (Setting user)"]:-}" ]; then
    for pid in $(pgrep -g "$LPID"); do
      exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || continue
      [ "${exe##*/}" = java ] && GAME_JAVA=$exe && break
    done
  fi
  if [ -n "${T["rendering (texture atlas built)"]:-}" ]; then RESULT=PASS; REASON="game rendered"; break; fi
  if ! kill -0 "$LPID" 2>/dev/null; then REASON="launcher exited early"; break; fi
  # on a failed launch the launcher shows an error and stays open, so don't wait it out
  FAILED=$(grep -m1 -E 'Task "LaunchController\([^)]*\)" failed:' "$RUN/launcher.out" | sed -E 's/.*failed: *//')
  if [ -n "$FAILED" ]; then REASON="launch failed: $FAILED"; break; fi
  sleep 0.2
done

JAVA_LINE=
if [ -n "$AUTO_JAVA" ]; then
  PICKED=
  # "1.8.0_x" -> 8, "21.0.5" -> 21
  [ -n "${GAME_JAVA:-}" ] && PICKED=$("$GAME_JAVA" -version 2>&1 | grep -m1 -oE 'version "[0-9.]+' |
    sed -E 's/version "(1\.)?([0-9]+).*/\2/')
  JAVA_LINE="Java from $AUTO_JAVA: game ran on Java ${PICKED:-?} (${GAME_JAVA:-not seen}), expected ${EXPECT_JAVA:-any}"
  if [[ "${GAME_JAVA:-}" != "$(realpath "$DATA")/java/"* ]]; then
    RESULT=FAIL; REASON="game did not run on a downloaded Java"
  elif [ -n "$EXPECT_JAVA" ] && [ "$PICKED" != "$EXPECT_JAVA" ]; then
    RESULT=FAIL; REASON="game ran on Java $PICKED, expected $EXPECT_JAVA"
  fi
fi

{
  echo "### PolyMC → Minecraft $MC_VERSION: $RESULT ($REASON)"
  [ -n "$JAVA_LINE" ] && echo && echo "$JAVA_LINE"
  echo
  echo "| stage | seconds since launcher start |"
  echo "|---|---|"
  for s in "${STAGES[@]}"; do IFS='|' read -r name _ _ <<<"$s"; echo "| $name | ${T[$name]:--} |"; done
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
echo "run dir: $RUN"
echo "RUN_DIR=$RUN" >> "${GITHUB_ENV:-/dev/null}"
[ "$RESULT" = PASS ]
