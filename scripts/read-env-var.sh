#!/bin/sh
# Safely extracts a single environment variable value from a Docker Compose dotenv file
# WITHOUT sourcing or executing the file in a shell.
# Handles spaces, angle brackets (e.g. MAIL_FROM=SwiftDrop <team@gmail.com>), quotes,
# comments, CRLF line endings, and takes the last matching assignment like Docker Compose.
#
# Usage:
#   ./scripts/read-env-var.sh <env-file> <VAR_NAME>
#
# Exit codes:
#   0 = key found (value printed to stdout; may be empty)
#   1 = key not found in file
#   2 = invalid arguments or file missing

set -eu

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <env-file> <VAR_NAME>" >&2
  exit 2
fi

ENV_FILE="$1"
KEY="$2"

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: Environment file '$ENV_FILE' not found." >&2
  exit 2
fi

case "$KEY" in
  ""|*[!a-zA-Z0-9_]*)
    echo "ERROR: Invalid variable name '$KEY'." >&2
    exit 2
    ;;
esac

awk -v key="$KEY" '
BEGIN {
  found = 0
  val = ""
}
{
  line = $0
  sub(/\r$/, "", line)
  # Skip blank lines and comment lines
  if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) {
    next
  }
  # Strip optional leading spaces and optional "export " prefix
  sub(/^[[:space:]]+/, "", line)
  sub(/^export[[:space:]]+/, "", line)

  idx = index(line, "=")
  if (idx <= 1) {
    next
  }
  k = substr(line, 1, idx - 1)
  sub(/[[:space:]]+$/, "", k)
  if (k == key) {
    v = substr(line, idx + 1)
    # Strip matching outer single or double quotes (Docker Compose dotenv semantics)
    n = length(v)
    if (n >= 2) {
      first = substr(v, 1, 1)
      last  = substr(v, n, 1)
      if ((first == "\"" && last == "\"") || (first == "\x27" && last == "\x27")) {
        v = substr(v, 2, n - 2)
      }
    }
    val = v
    found = 1
  }
}
END {
  if (!found) {
    exit 1
  }
  printf "%s\n", val
}
' "$ENV_FILE"
