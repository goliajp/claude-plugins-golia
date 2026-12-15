# shellcheck shell=bash

window_clock_case() {
  local settled opened until out
  settled=$((NOW - NOW % 3600 + 3601))
  opened=$((settled - 2))
  until=$((opened + 3600))
  win_round
  ROTATION_NOW="$opened" run "$BIN/window.sh" open boundary --host mini --until +3600 >/dev/null
  expect_eq "window boundary: opened at $(fixture_utc_at "$opened")" "$?" "0"
  out=$(ROTATION_NOW="$settled" run "$BIN/window.sh" status boundary)
  expect_eq "window boundary: status at $(fixture_utc_at "$settled") preserves the full deadline" \
    "$out" "OPEN name=boundary host=mini until=$(fixture_utc_at "$until") overdue=no"
  expect_has "window boundary: the recorded epoch and UTC agree" "$(grep '"window.open"' "$EV")" \
    "\"until\":$until,\"untilAt\":\"$(fixture_utc_at "$until")\""
}
window_clock_case
