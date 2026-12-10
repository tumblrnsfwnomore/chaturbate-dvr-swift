#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: ./scripts/audit-ocr-logs.sh [options]

Summarize detailed OCR logs without modifying application data.

Options:
  --days <n>       Number of calendar days to include, including today (default: 1)
  --log-dir <path> OCR log directory
                   (default: ~/Library/Application Support/ChaturbateDVR/logs)
  --since <iso>    Only include timestamps at or after this ISO 8601 value
  --session <id>   Audit one OCR session ID; by default the newest is selected
  --all-sessions   Include all tagged sessions and legacy untagged events
  -h, --help       Show this help
USAGE
}

DAYS=1
LOG_DIR="$HOME/Library/Application Support/ChaturbateDVR/logs"
SINCE=""
SESSION=""
ALL_SESSIONS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --days)
      DAYS="$2"
      shift 2
      ;;
    --log-dir)
      LOG_DIR="$2"
      shift 2
      ;;
    --since)
      SINCE="$2"
      shift 2
      ;;
    --session)
      SESSION="$2"
      shift 2
      ;;
    --all-sessions)
      ALL_SESSIONS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! [[ "$DAYS" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: --days must be a positive integer" >&2
  exit 2
fi

python3 - "$LOG_DIR" "$DAYS" "$SINCE" "$SESSION" "$ALL_SESSIONS" <<'PY'
import datetime as dt
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

log_dir = Path(sys.argv[1])
days = int(sys.argv[2])
since_text = sys.argv[3]
requested_session = sys.argv[4]
all_sessions = sys.argv[5] == "1"
today = dt.date.today()
cutoff = today - dt.timedelta(days=days - 1)
files = sorted(
    path for path in log_dir.glob("chaturbate-dvr-ocr-*.log")
    if (match := re.search(r"(\d{4}-\d{2}-\d{2})\.log$", path.name))
    and dt.date.fromisoformat(match.group(1)) >= cutoff
)

if not files:
    print(f"No OCR logs found in {log_dir} since {cutoff.isoformat()}.")
    raise SystemExit(0)

line_pattern = re.compile(
    r"^(?P<time>\d{2}:\d{2}:\d{2}\.\d+) \[OCR\] \[(?P<channel>[^\]]+)\] "
    r"(?:(?:version=(?P<version>\d+) session=(?P<session>[A-Za-z0-9-]+) )?)(?P<message>.*)$"
)
events = []
try:
    since = dt.datetime.fromisoformat(since_text) if since_text else None
except ValueError:
    print(f"Invalid --since value: {since_text}", file=sys.stderr)
    raise SystemExit(2)

for path in files:
    date_match = re.search(r"(\d{4}-\d{2}-\d{2})\.log$", path.name)
    event_date = dt.date.fromisoformat(date_match.group(1))
    for line in path.read_text(errors="replace").splitlines():
        match = line_pattern.match(line)
        if not match:
            continue
        event_time = dt.datetime.fromisoformat(
            f"{event_date.isoformat()}T{match.group('time')}"
        )
        if since and event_time < since:
            continue
        events.append((event_time, match))

sessions = [
    (event_time, match.group("session"))
    for event_time, match in events
    if match.group("session")
]
selected_session = requested_session or (
    max(sessions, default=(None, None))[1] if sessions and not all_sessions else None
)
if requested_session and requested_session not in {value for _, value in sessions}:
    print(f"No OCR events found for session {requested_session}.")
    raise SystemExit(1)

ignored_sessions = 0
metrics = defaultdict(lambda: {
    "started": 0,
    "completed": 0,
    "elapsed": [],
    "matched": 0,
    "skipped": 0,
    "timeouts": 0,
    "failures": 0,
    "circuit_opens": 0,
    "template_saves": 0,
    "template_matches": 0,
})

for event_time, match in events:
    session = match.group("session")
    if selected_session and session != selected_session:
        ignored_sessions += 1
        continue
    channel = match.group("channel")
    message = match.group("message")
    row = metrics[channel]
    if message.startswith("started "):
        row["started"] += 1
    elif message.startswith("completed "):
        row["completed"] += 1
        elapsed = re.search(r"elapsed_ms=(\d+)", message)
        if elapsed:
            row["elapsed"].append(int(elapsed.group(1)))
        row["matched"] += int("matched=true" in message)
    elif message.startswith("skipped "):
        row["skipped"] += 1
    elif message.startswith("timeout "):
        row["timeouts"] += 1
    elif message.startswith("failed "):
        row["failures"] += 1
    elif message.startswith("circuit-open "):
        row["circuit_opens"] += 1
    elif message.startswith("template-saved "):
        row["template_saves"] += 1
    elif message.startswith("template-match "):
        row["template_matches"] += 1

scope = f"session {selected_session}" if selected_session else "all sessions"
print(f"OCR audit: {cutoff.isoformat()} through {today.isoformat()} ({scope}, {len(files)} log files)")
if ignored_sessions:
    print(f"Ignored {ignored_sessions} events from other sessions.")
print()
print(
    "channel".ljust(28),
    "run", "done", "avg", "p95", "max", "match", "skip", "timeout", "fail",
    "circuit", "template",
)
print("-" * 105)

all_elapsed = []
total_skipped = 0
for channel in sorted(metrics):
    row = metrics[channel]
    elapsed = sorted(row["elapsed"])
    all_elapsed.extend(elapsed)
    total_skipped += row["skipped"]
    average = statistics.mean(elapsed) if elapsed else 0
    p95 = elapsed[max(0, int(len(elapsed) * 0.95) - 1)] if elapsed else 0
    maximum = max(elapsed, default=0)
    print(
        channel[:27].ljust(28),
        str(row["started"]).rjust(3),
        str(row["completed"]).rjust(4),
        f"{average:5.0f}ms",
        f"{p95:5d}ms",
        f"{maximum:5d}ms",
        str(row["matched"]).rjust(5),
        str(row["skipped"]).rjust(4),
        str(row["timeouts"]).rjust(7),
        str(row["failures"]).rjust(4),
        str(row["circuit_opens"]).rjust(7),
        f"{row['template_saves']}/{row['template_matches']}".rjust(8),
    )

attempts = sum(row["started"] for row in metrics.values()) + total_skipped
skip_rate = total_skipped / attempts if attempts else 0
timeouts = sum(row["timeouts"] for row in metrics.values())
failures = sum(row["failures"] for row in metrics.values())
max_elapsed = max(all_elapsed, default=0)

print()
print(
    f"Totals: attempts={attempts}, completions={sum(row['completed'] for row in metrics.values())}, "
    f"skip_rate={skip_rate:.1%}, timeouts={timeouts}, failures={failures}, "
    f"max_elapsed={max_elapsed}ms"
)
if timeouts or failures:
    print("Recommendation: keep 1 OCR slot; investigate failures before increasing concurrency.")
elif skip_rate >= 0.10 and attempts >= 100:
    print("Recommendation: consider 2 OCR slots; sustained contention is at least 10%.")
elif skip_rate >= 0.05 and attempts >= 100:
    print("Recommendation: keep monitoring; contention is elevated but not yet sustained at the 10% threshold.")
else:
    print("Recommendation: keep 1 OCR slot; contention and reliability are within bounds.")
PY
