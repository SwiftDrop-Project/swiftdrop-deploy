#!/bin/sh
# Safely resolves a single environment variable value using Docker Compose dotenv precedence
# WITHOUT sourcing or executing the env file in a shell.
#
# Precedence (matches Docker Compose):
#   1. Current exported shell environment variable (unless --file-only is passed)
#   2. Last matching assignment in <env-file> (supports spaces, angle brackets such as
#      MAIL_FROM=SwiftDrop <team@gmail.com>, single/double quotes, inline # comments, CRLF)
#
# Usage:
#   ./scripts/read-env-var.sh [--file-only] <env-file> <VAR_NAME>
#
# Exit codes:
#   0 = key resolved (value printed to stdout; may be empty)
#   1 = key not found
#   2 = invalid arguments or file missing

set -eu

FILE_ONLY=0
if [ "${1:-}" = "--file-only" ]; then
  FILE_ONLY=1
  shift
fi

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 [--file-only] <env-file> <VAR_NAME>" >&2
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

awk -v key="$KEY" -v file_only="$FILE_ONLY" '
BEGIN {
  if (file_only == 0 && (key in ENVIRON)) {
    printf "%s\n", ENVIRON[key]
    done = 1
    exit 0
  }
  done = 0
  found = 0
  val = ""
}
{
  line = $0
  sub(/\r$/, "", line)
  if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*#/) {
    next
  }
  sub(/^[[:space:]]+/, "", line)
  sub(/^export[[:space:]]+/, "", line)

  idx = index(line, "=")
  if (idx <= 1) {
    next
  }
  k = substr(line, 1, idx - 1)
  sub(/[[:space:]]+$/, "", k)
  if (k != key) {
    next
  }

  v = substr(line, idx + 1)
  sub(/^[[:space:]]+/, "", v)
  n = length(v)
  first = (n >= 1) ? substr(v, 1, 1) : ""

  if (first == "\"") {
    # Double-quoted dotenv value: unescape \\ and \" and ignore trailing # comments after closing quote
    out = ""
    closed = 0
    for (i = 2; i <= n; i++) {
      c = substr(v, i, 1)
      if (c == "\\" && i < n) {
        nxt = substr(v, i + 1, 1)
        if (nxt == "\"" || nxt == "\\") {
          out = out nxt
          i++
          continue
        }
      }
      if (c == "\"") {
        closed = 1
        break
      }
      out = out c
    }
    v = closed ? out : v
  } else if (first == "\x27") {
    # Single-quoted dotenv value: literal until closing single quote, ignore trailing # comments
    rest = substr(v, 2)
    q = index(rest, "\x27")
    v = (q > 0) ? substr(rest, 1, q - 1) : v
  } else {
    # Unquoted dotenv value: strip inline comment (# preceded by whitespace) and trailing whitespace
    sub(/[[:space:]]+#.*$/, "", v)
    sub(/[[:space:]]+$/, "", v)
  }

  val = v
  found = 1
}
END {
  if (done) {
    exit 0
  }
  if (!found) {
    exit 1
  }
  printf "%s\n", val
}
' "$ENV_FILE"
