#!/usr/bin/env bash
# Process-level ownership and fleet CLI controls, all in disposable homes.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-main-write)
test_main_write() {
  python3 "$ROOT/tests/main_write.py" "$TMP_ROOT" || fail "fleet write admission"
  pass "fleet writes require positive session ownership"
}
fm_test_run test_main_write
