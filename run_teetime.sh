#!/bin/bash
# Eldorado CC tee time booker — weekly runner (launchd: com.teetime.weekly, Sun 5:57 AM).
# Logs in early, tries every 15s from 5:57:00 to 6:05:00, nonstop 5:59:55-6:01:00 (sheet opens ~6:00:02), books next Sunday.
# Logs to logs/teetime-YYYY-MM-DD_HHMMSS.log and emails the result.

set -eo pipefail

# Load credentials (ELDORADO_LOGIN/PASSWORD, GOOGLE_EMAIL/APP_PASSWORD, STOCKS_DIR)
source "$HOME/.bash_profile"

# Keep the Mac awake for the WHOLE script (booking + email). On 11/15 it slept at
# 06:00:16, the instant the booker exited, and the Gmail send hung on a dead socket.
# The guard also forces a full wake and waits for Wi-Fi: on 11/22 and 11/29 the
# job fired in a DarkWake with no IP and failed 41 logins (ERR_ADDRESS_INVALID).
# Reliability guard (see ~/stocks/job_guard.sh): force a full wake, stay awake,
# wait for a working network, watchdog after 60 min, iMessage alerts.
if [ -f "$HOME/stocks/job_guard.sh" ]; then
    source "$HOME/stocks/job_guard.sh"
    job_guard_start "TeeTime" 60 || exit 1
else
    echo "WARN: ~/stocks/job_guard.sh missing — running without wake/network/watchdog guard" >&2
    imessage_alert() { :; }
fi

# ── Mode ──────────────────────────────────────────────────────────────────────
# 0 = dry run (opens each slot, verifies, releases — never clicks Finish Booking)
# 1 = live booking
LIVE=1
RELEASE_TIME="05:57:00"   # start trying (tee sheet normally opens 06:00:00)
STOP_TIME="06:05:00"      # give up after this
POLL_INTERVAL=15          # seconds between tries while nothing is open
BURST="05:59:55-06:01:00" # check nonstop around the release (11/15 the sheet opened ~06:00:02)

# Text the "Sunday Funday Group" iMessage/RCS group when tee times are booked (LIVE runs only).
GROUP_TEXT=1                                            # 0 = don't text the group
GROUP_CHAT_ID="any;+;51d22c832a0449b598b7025c3554ef4c"  # Messages chat id of "Sunday Funday Group"

PROJECT_SUBDIR="TeeTime"

if [ -z "$STOCKS_DIR" ]; then
    echo "ERROR: STOCKS_DIR is not set. Add 'export STOCKS_DIR=...' to ~/.bash_profile." >&2
    exit 1
fi
ROOT_DIR="$STOCKS_DIR/$PROJECT_SUBDIR"
cd "$ROOT_DIR"

PY="/usr/bin/python3"
LOG_DIR="logs"
mkdir -p "$LOG_DIR"
TS="$(date '+%Y-%m-%d_%H%M%S')"
LOG_FILE="$LOG_DIR/teetime-${TS}.log"

# ── Email alert helper ────────────────────────────────────────────────────────
# Usage: send_alert "subject" "/path/to/body_file"
send_alert() {
    local subject="$1"
    local body_file="$2"
    "$PY" -c '
import os, sys, smtplib
from email.mime.text import MIMEText
user = os.environ.get("GOOGLE_EMAIL", "")
pw   = os.environ.get("GOOGLE_APP_PASSWORD", "")
if not (user and pw):
    print("send_alert: GOOGLE_EMAIL/GOOGLE_APP_PASSWORD not set — skipping", file=sys.stderr)
    sys.exit(0)
subject = sys.argv[1]
with open(sys.argv[2], "r") as f:
    body = f.read()
msg = MIMEText(body)
msg["Subject"] = subject
msg["From"]    = user
msg["To"]      = user
try:
    with smtplib.SMTP_SSL("smtp.gmail.com", 465, timeout=30) as s:
        s.login(user, pw)
        s.sendmail(user, [user], msg.as_string())
    print(f"alert sent: {subject}")
except Exception as e:
    print(f"alert email failed: {e}", file=sys.stderr)
' "$subject" "$body_file" 2>&1 | grep -v -i "urllib3\|warnings.warn" || true
}

# ── Group text helper ─────────────────────────────────────────────────────────
# Usage: group_text "message"   — sends to GROUP_CHAT_ID via Messages, 60s timeout.
group_text() {
    [ "$GROUP_TEXT" = "1" ] || { echo "group_text: disabled"; return 0; }
    /usr/bin/osascript - "$GROUP_CHAT_ID" "$1" >/dev/null 2>&1 <<'APPLESCRIPT' &
on run argv
    tell application "Messages" to send (item 2 of argv) to chat id (item 1 of argv)
end run
APPLESCRIPT
    local pid=$! i=0
    while kill -0 "$pid" 2>/dev/null && [ $i -lt 60 ]; do sleep 1; i=$((i+1)); done
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null; echo "group_text: timed out" >&2; return 1
    fi
    if wait "$pid"; then echo "group text sent: $1"; else echo "group_text: send failed" >&2; return 1; fi
}

ARGS=(--wait-until "$RELEASE_TIME" --stop-at "$STOP_TIME" --poll-interval "$POLL_INTERVAL" --burst "$BURST")
[ "$LIVE" = "1" ] && ARGS+=(--live)
ARGS+=("$@")   # extra args for manual testing, e.g. --date 2026-11-15
MODE_LABEL=$([ "$LIVE" = "1" ] && echo "LIVE" || echo "DRY RUN")

# ── Run (all output tee'd to log file) ────────────────────────────────────────
set +e
{
    echo "=========================================="
    echo "  Tee Time Booker ($MODE_LABEL) — $(date '+%Y-%m-%d %H:%M:%S')"
    echo "=========================================="
    # caffeinate: keep the Mac awake for the whole run (it idle-slept 05:57–06:14 on 11/8)
    /usr/bin/caffeinate -i -s "$PY" book_teetime.py "${ARGS[@]}"
} 2>&1 | grep --line-buffered -v -i "urllib3\|warnings.warn" | tee "$LOG_FILE"
rc=${PIPESTATUS[0]}
set -e

RESULT_LINE="$(grep 'RESULT' "$LOG_FILE" | tail -n 1 | sed 's/^\[[^]]*\] //' || true)"
REASON="$(grep 'REASON: ' "$LOG_FILE" | tail -n 1 | sed 's/^.*REASON: //' || true)"
[ -z "$REASON" ] && [ -z "$RESULT_LINE" ] && REASON="the booker stopped without a result (rc=$rc) — see the log below"
[ -z "$RESULT_LINE" ] && RESULT_LINE="no result (crashed — see log)"

# Booked tee times, one per line, e.g. "10:30 AM (confirmation ABC123)"
BOOKED_LIST="$(echo "$RESULT_LINE" | sed -n 's/.*slots -> //p' | sed 's/), /)\n/g; s/ AM, / AM\n/g; s/ PM, / PM\n/g')"
SLOT_COUNT="$(echo "$RESULT_LINE" | sed -n 's/.*: \([0-9]*\/[0-9]*\) slots.*/\1/p')"
TEE_DAY="$(echo "$RESULT_LINE" | sed -n 's/^RESULT ([^)]*) \([^:]*\):.*/\1/p')"

alert_body="/tmp/${PROJECT_SUBDIR}_$$.txt"
{
    if [ "$rc" -eq 0 ]; then
        echo "BOOKED $SLOT_COUNT tee times for $TEE_DAY:"
        echo "$BOOKED_LIST" | sed 's/^/  • /'
        if [ -n "$REASON" ]; then
            echo ""
            echo "Why not all of them: $REASON"
        fi
    else
        echo "NOT BOOKED${TEE_DAY:+ for $TEE_DAY}."
        echo ""
        echo "Why: $REASON"
    fi
    echo ""
    echo "$RESULT_LINE"
    echo ""
    echo "Timestamp: $(date)"
    echo "Log file:  $ROOT_DIR/$LOG_FILE"
    echo ""
    echo "─── Log ───"
    tail -n 40 "$LOG_FILE"
} > "$alert_body"

if [ "$rc" -eq 0 ] && [ "$LIVE" = "1" ] && [ -n "$BOOKED_LIST" ]; then
    TIMES="$(echo "$BOOKED_LIST" | sed 's/ (confirmation [^)]*)//' | paste -sd, - | sed 's/,/, /g')"
    group_text "⛳ Tee times booked for ${TEE_DAY%/*}: $TIMES" \
        || imessage_alert "⚠️ Tee times booked but the Sunday Funday group text failed"
fi

if [ "$rc" -eq 0 ]; then
    if [ -n "$REASON" ]; then
        send_alert "⚠️ Tee times PARTLY booked ($MODE_LABEL) $TEE_DAY: $SLOT_COUNT — $(echo "$BOOKED_LIST" | sed 's/ (confirmation [^)]*)//' | paste -sd, - | sed 's/,/, /g')" "$alert_body"
    else
        send_alert "✅ Tee times BOOKED ($MODE_LABEL) $TEE_DAY: $(echo "$BOOKED_LIST" | sed 's/ (confirmation [^)]*)//' | paste -sd, - | sed 's/,/, /g')" "$alert_body"
    fi
else
    imessage_alert "❌ Tee time booking FAILED ($MODE_LABEL, rc=$rc) — check logs"
    send_alert "❌ Tee times NOT booked ($MODE_LABEL)${TEE_DAY:+ $TEE_DAY} — $(echo "$REASON" | cut -c1-90)" "$alert_body"
fi
rm -f "$alert_body"
exit "$rc"
