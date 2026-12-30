#!/usr/bin/env bash
set -euo pipefail
example="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$example/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/teaql-retail-swift.XXXXXXXX")"
trap 'result=$?; trap - EXIT; rm -rf -- "$work"; exit "$result"' EXIT
cd "$work"
node "$repo/scripts/verify-generated-fixtures.cjs"
swift run --package-path "$example" --scratch-path "${TEAQL_SWIFT_SCRATCH_PATH:-$work/build}" \
  --force-resolved-versions --jobs 4 RetailStatsFrom
