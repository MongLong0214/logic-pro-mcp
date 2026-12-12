#!/bin/bash
# Set Logic's UI language, quit it WITHOUT saving, and relaunch it on the canonical fixture.
#
#   Scripts/observations/locale-switch.sh <locale>        e.g. ko-KR, zh-TW
#
# It never clicks. A dialog Logic raises is not this script's to answer: if Logic will not quit it says so
# and exits 4, and the person (or the unattended run, as a HOLD) deals with it. The one tool that ever
# pressed a dialog's default button here is the reason this file exists; a script that clicks "Don't
# Save" on the wrong sheet destroys somebody's project, and a language switch has no business near one.
#
# Exit: 6 another live run holds Logic; 0 Logic is up in <locale> on the fixture; 2 usage or no fixture; 3 the language could not be set;
#       4 Logic would not quit; 5 Logic did not come back with a window.
set -u
# Both the campaign precheck and every switch checkpoint use the same read-only probe.
no_dialog() {
  local pid rc observed final
  pid=$(pgrep -x UserNotificationCenter)
  rc=$?
  [ "$rc" = 1 ] && [ -z "$pid" ] && return 0
  if [ "$rc" = 0 ] && [[ "$pid" =~ ^[1-9][0-9]*$ ]] &&
     observed=$(osascript -e 'on run argv
    set wanted to (item 1 of argv) as integer
    tell application "System Events"
        if (unix id of every process whose name is "UserNotificationCenter") is not {wanted} then error "ambiguous service"
        set checkedProcess to first process whose unix id is wanted and name is "UserNotificationCenter"
        set n to count of windows of checkedProcess
        set actual to unix id of checkedProcess
        if (unix id of every process whose name is "UserNotificationCenter") is not {wanted} then error "service changed"
    end tell
    return (actual as text) & ":" & (n as text)
end run' "$pid") &&
     [ "$observed" = "$pid:0" ] &&
     final=$(pgrep -x UserNotificationCenter) && [ "$final" = "$pid" ]; then
    return 0
  fi
  echo "REFUSED: cannot exclude a system dialog"
  exit 4
}
if [ "$#" = 1 ] && [ "$1" = --check-notification-windows ]; then
  no_dialog
  exit 0
fi
LOCALE="${1:-}"
FIX="${LPM_LOCALE_FIXTURE:-$HOME/.hermes/cache/logic-cto/impl-logic13/R11/fixture/QualFixtureR11.logicx}"
case "$LOCALE" in
  en-US|ko-KR|ja-JP|de-DE|es-ES|fr-FR|it-IT|pt-BR|zh-CN|zh-TW) ;;
  *) echo "usage: $0 <en-US|ko-KR|ja-JP|de-DE|es-ES|fr-FR|it-IT|pt-BR|zh-CN|zh-TW>"; exit 2;;
esac
[ -d "$FIX" ] || { echo "PRECONDITION: fixture $FIX does not exist"; exit 2; }
# One live run at a time: refuse while another job holds Logic (the campaign hands its lock down).
HERE=$(cd "$(dirname "$0")" && pwd)
LOCK_TOKEN=$(python3 "$HERE/live_lock.py" acquire "locale-switch $LOCALE") || { echo "REFUSED: another live run holds Logic: $(python3 "$HERE/live_lock.py" holder)"; exit 6; }
trap 'python3 "$HERE/live_lock.py" release "$LOCK_TOKEN" >/dev/null 2>&1' EXIT
# Keep the document check and the quit in one script. A missing value, an unsaved project,
# another document, or an unreadable path means no permission to discard anything.
fixture_document() {
  osascript - "$FIX" "$1" <<'APPLESCRIPT'
on run argv
    set wanted to item 1 of argv
    set phase to item 2 of argv
    tell application id "com.apple.logic10"
        set n to count of documents
        if n > 1 then error "another project is open"
        if n = 1 then
            set actual to path of front document
            if actual is missing value then error "unknown project"
            considering case
                if actual is not wanted and actual is not (wanted & "/") then error "another project is open"
            end considering
        else if phase is "verify" then
            error "the fixture is not open"
        end if
        if phase is "quit" then quit saving no
    end tell
end run
APPLESCRIPT
}
no_dialog
pgrep -x "Logic Pro" >/dev/null
case "$?" in
  0)
    fixture_document quit || { echo "REFUSED: cannot safely quit Logic"; exit 4; }
    for _ in $(seq 1 60); do
      no_dialog
      pgrep -x "Logic Pro" >/dev/null
      [ "$?" = 1 ] && break
      sleep 1
    done
    pgrep -x "Logic Pro" >/dev/null
    [ "$?" = 1 ] || { echo "Logic did not quit - not clicking anything"; exit 4; }
    ;;
  1) ;;
  *) echo "REFUSED: could not check whether Logic is running"; exit 4 ;;
esac
no_dialog
defaults write com.apple.logic10 AppleLanguages -array "$LOCALE" || exit 3
PREF=$(defaults read com.apple.logic10 AppleLanguages) || exit 3
[ "$(printf '%s' "$PREF" | tr -d '[:space:]"')" = "($LOCALE)" ] || { echo "Language did not change"; exit 3; }
open -a "/Applications/Logic Pro.app" "$FIX" || exit 5
n=0
for _ in $(seq 1 60); do
  no_dialog
  n=$(osascript -e 'tell application "System Events" to tell process "Logic Pro" to get count of windows' 2>/dev/null || echo 0)
  [ "${n:-0}" -ge 1 ] 2>/dev/null && break
  sleep 2
done
sleep 10
no_dialog
[ "${n:-0}" -ge 1 ] 2>/dev/null && fixture_document verify || { echo "Fixture not verified"; exit 5; }
echo "LANG=$LOCALE"
