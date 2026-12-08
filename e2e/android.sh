#!/usr/bin/env bash
# PR #17407 Android e2e, controller side; runs inside android-emulator-runner. $1 = old|new (APK under test).
#  1. connect to the Windows host of job "host $1" (ID and password come encrypted to our key)
#  2. control: Display menu > Virtual display > "+" with keyboard granted: the option is saved, the host plugs in
#  3. reopen the dialog, the host's CM turns keyboard/mouse off, tap "+" in the dialog that is still open
#  4. force-stop, reconnect: the host plugs in what the saved option replays; read the count in the dialog
set -u
B=$1
OUT=$RUNNER_TEMP/ctl-out
mkdir -p "$OUT/shots" "$OUT/ui"
R=$GITHUB_REPOSITORY
RUN=$GITHUB_RUN_ID
PKG=com.carriez.flutter_hbb
UI="python3 -I $GITHUB_WORKSPACE/e2e/ui.py"
X=$RUNNER_TEMP/cur.xml
result() { echo "RESULT ctl-$B $1 = $2" | tee -a "$OUT/results.txt"; }
step() { echo; echo "===== $1  $(date -u +%FT%TZ)"; }
dump() {
  for _ in 1 2 3; do
    rm -f "$X"
    adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 && adb pull /sdcard/ui.xml "$X" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
N=0
shot() {
  N=$((N + 1))
  local f
  f=$(printf '%02d-%s' "$N" "$1")
  adb exec-out screencap -p > "$OUT/shots/$f.png"
  if dump; then cp "$X" "$OUT/ui/$f.xml"; $UI list "$X" > "$OUT/ui/$f.txt"; fi
}
tap() { adb shell input tap "$1" "$2"; }
wait_find() { # regex timeout
  local end=$(($(date +%s) + $2))
  while [ "$(date +%s)" -lt "$end" ]; do
    dump && $UI find "$X" "$1" && return 0
    sleep 2
  done
  return 1
}
wait_artifact() { # name timeout
  local end=$(($(date +%s) + $2)) id
  while [ "$(date +%s)" -lt "$end" ]; do
    id=$(gh api "repos/$R/actions/runs/$RUN/artifacts?name=$1" --jq '.artifacts[0].id // empty' 2>/dev/null)
    if [ -n "$id" ]; then echo "$id"; return 0; fi
    sleep 5
  done
  return 1
}
get_artifact() { # name dir timeout
  local id
  id=$(wait_artifact "$1" "$3") || return 1
  gh api "repos/$R/actions/artifacts/$id/zip" > "$RUNNER_TEMP/$1.zip" && mkdir -p "$2" && unzip -o -q "$RUNNER_TEMP/$1.zip" -d "$2"
}
vd_option() {
  local v
  v=$(adb shell "find /data/user/0/$PKG -name '$ID.toml' 2>/dev/null | head -1 | xargs grep -h '^virtual-display' 2>/dev/null" | tr -d '\r')
  echo "${v:-<unset>}"
}
# A host message box (e.g. a failed plug-in) would sit over the next taps.
dismiss_msgbox() {
  dump || return 0
  if $UI find "$X" 'Failed|driver|not support|Error' >/dev/null; then
    result "msgbox_$1" "$($UI list "$X" | grep -E 'Failed|driver|support|Error' | head -2 | tr '\n' ' ')"
    local xy
    if xy=$($UI find "$X" '^(OK|Close)$'); then tap $xy; else adb shell input keyevent 4; fi
    sleep 2
  fi
}

connect() { # label
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  sleep 12
  shot "launched-$1"
  local xy i
  for i in 1 2 3; do
    dump && xy=$($UI edit "$X" 0) && break
    # First start may show a notice or permission dialog over the connection page.
    if xy=$($UI find "$X" '^(OK|Allow|Accept|Agree|Continue|Got it|Wait)$'); then tap $xy; else adb shell input keyevent 4; fi
    sleep 3
    xy=''
  done
  if [ -z "$xy" ]; then shot "no-id-field-$1"; return 1; fi
  tap $xy
  sleep 1
  adb shell input keyevent KEYCODE_MOVE_END
  for i in $(seq 1 20); do adb shell input keyevent KEYCODE_DEL; done
  adb shell input text "$ID"
  sleep 1
  adb shell input keyevent 66
  local pw_done=''
  for i in $(seq 1 60); do
    sleep 3
    dump || continue
    if [ -z "$pw_done" ] && $UI find "$X" '[Pp]assword' >/dev/null && xy=$($UI edit "$X" 0); then
      shot "password-dialog-$1"
      tap $xy
      sleep 1
      adb shell input text "$PW"
      sleep 1
      if xy=$($UI find "$X" '^OK$'); then tap $xy; else adb shell input keyevent 66; fi
      pw_done=1
      continue
    fi
    if xy=$($UI find "$X" '^Retry$'); then shot "retry-$1-$i"; tap $xy; continue; fi
    if xy=$($UI find "$X" '^(Got it|Wait)$'); then tap $xy; continue; fi
    if $UI find "$X" 'log in first|Remote desktop is offline|ID does not exist|Key mismatch' >/dev/null; then
      shot "error-$1"; result "connect_error_$1" "$($UI list "$X" | grep -oE 'log in first|offline|does not exist|Key mismatch' | head -1)"
      return 1
    fi
    # Connected once the bottom bar's Display button is there and no dialog covers it.
    if $UI bottom "$X" 1 >/dev/null && ! $UI find "$X" '[Pp]assword|Connecting|Logging' >/dev/null; then
      result "password_entered_$1" "${pw_done:-no}"
      sleep 8
      shot "connected-$1"
      result "connected_$1" yes
      return 0
    fi
  done
  result "password_entered_$1" "${pw_done:-no}"
  shot "not-connected-$1"
  result "connected_$1" no
  return 1
}

VD=''
open_vd() { # label: Display menu > Virtual display; sets VD="count plus_x plus_y plus_enabled"
  VD=''
  local xy
  dump || return 1
  xy=$($UI bottom "$X" 1) || { shot "no-bottom-bar-$1"; return 1; }
  tap $xy
  if ! xy=$(wait_find '^Virtual display$' 15); then shot "no-vd-item-$1"; return 1; fi
  tap $xy
  sleep 3
  shot "vd-dialog-$1"
  VD=$($UI vd "$X") || { result "vd_row_$1" 'not found'; return 1; }
  result "vd_row_$1" "$VD"
}

step "install ($B)"
adb root >/dev/null 2>&1
adb wait-for-device
adb shell wm size
adb shell wm density
adb install -r -g "$GITHUB_WORKSPACE/apk/rustdesk-$B.apk" | tail -1
adb shell settings put secure immersive_mode_confirmations confirmed
# A launcher ANR dialog often follows the first boot; let it pass before the app starts.
sleep 30
dump && xy=$($UI find "$X" '^Wait$') && tap $xy

step "point the app at the test server"
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep 15
adb shell am force-stop "$PKG"
CFG=$(adb shell "find /data/user/0/$PKG -name 'RustDesk*.toml' 2>/dev/null | head -1" | tr -d '\r')
CFGDIR=$(dirname "${CFG:-/data/user/0/$PKG/app_flutter/RustDesk.toml}")
echo "config dir: $CFGDIR"
adb shell "ls -la $CFGDIR" || true
printf "[options]\ncustom-rendezvous-server = '%s:31116'\nrelay-server = '%s:31117'\nkey = '%s'\n" \
  "$RD_SERVER" "$RD_SERVER" "$RD_KEY" > "$RUNNER_TEMP/RustDesk2.toml"
adb push "$RUNNER_TEMP/RustDesk2.toml" "$CFGDIR/RustDesk2.toml" >/dev/null
OWNER=$(adb shell "stat -c %u:%g /data/user/0/$PKG" | tr -d '\r')
adb shell "mkdir -p $CFGDIR && chown $OWNER $CFGDIR/RustDesk2.toml && chmod 600 $CFGDIR/RustDesk2.toml && cat $CFGDIR/RustDesk2.toml"
adb logcat -c

step "host credentials"
if ! get_artifact "host-cred-$B" "$RUNNER_TEMP/cred" 1500; then result cred missing; exit 0; fi
base64 -d "$RUNNER_TEMP/cred/cred.b64" > "$RUNNER_TEMP/cred.bin"
openssl pkeyutl -decrypt -inkey "$RUNNER_TEMP/key/priv.pem" -pkeyopt rsa_padding_mode:oaep \
  -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 -in "$RUNNER_TEMP/cred.bin" -out "$RUNNER_TEMP/cred.txt"
ID=$(sed -n 1p "$RUNNER_TEMP/cred.txt" | tr -d '\r\n')
PW=$(sed -n 2p "$RUNNER_TEMP/cred.txt" | tr -d '\r\n')
echo "::add-mask::$PW"
rm -f "$RUNNER_TEMP/cred.txt"
result id_received "$([ -n "$ID" ] && echo yes || echo no)"

step "1. connect"
connect first || { adb logcat -d > "$OUT/logcat.txt"; exit 0; }
result vd_option_start "$(vd_option)"

step "2. control: + with keyboard/mouse on"
if open_vd control; then
  set -- $VD
  tap "$2" "$3"
  sleep 12
  dismiss_msgbox control
  shot after-control-plus
fi
result vd_option_after_control_plus "$(vd_option)"

step "3. reopen the dialog; the host turns keyboard/mouse off"
sleep 3
open_vd stale
result dialog_open_at "$(date +%s)"
if get_artifact "host-revoked-$B" "$RUNNER_TEMP/revoked" 600; then
  result revoked_at "$(tr -d '\r\n ' < "$RUNNER_TEMP/revoked/revoked.txt")"
  sleep 5
  shot after-revoke
  if [ -n "$VD" ] && dump && STALE=$($UI vd "$X"); then
    result stale_dialog_row "$STALE"
    set -- $STALE
    tap "$2" "$3"
    sleep 10
    dismiss_msgbox stale
    shot after-stale-plus
  else
    result stale_dialog_row 'not open'
  fi
else
  result revoked_at 'no signal from the host'
fi
result vd_option_after_stale_plus "$(vd_option)"
adb logcat -d | grep -iE 'Change permission|toggle_virtual|virtual.display' | tail -20 | sed 's/^/logcat: /'

step "4. reconnect: the saved option is replayed"
adb shell am force-stop "$PKG"
sleep 15
if connect again; then
  sleep 20
  dismiss_msgbox reconnect
  open_vd reconnect && result vd_count_after_reconnect "$(echo "$VD" | cut -d' ' -f1)"
  adb shell input keyevent 4
fi
result vd_option_end "$(vd_option)"
sleep 10
adb logcat -d > "$OUT/logcat.txt"
grep -iE 'Change permission|virtual' "$OUT/logcat.txt" | tail -30 | sed 's/^/logcat: /'
echo
cat "$OUT/results.txt"
