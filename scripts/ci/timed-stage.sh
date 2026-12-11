#!/usr/bin/env bash
set -uo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <stage-name> <command> [args...]" >&2
  exit 2
fi

stage="$1"
shift
start_seconds=$SECONDS
printf '::group::%s\n' "$stage"

set +e
"$@"
status=$?
set -e

duration_seconds=$((SECONDS - start_seconds))
if [[ "$status" -eq 0 ]]; then
  result="success"
else
  result="failed (exit $status)"
fi
printf '::notice title=Experimental build duration::%s took %ss (%s)\n' "$stage" "$duration_seconds" "$result"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  printf '| %s | %ss | %s |\n' "$stage" "$duration_seconds" "$result" >> "$GITHUB_STEP_SUMMARY"
fi
printf '::endgroup::\n'
exit "$status"
