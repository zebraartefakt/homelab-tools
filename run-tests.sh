#!/usr/bin/env bash
# Duenner Wrapper -- fuehrt alle tests/run-*-tests.sh-Runner nacheinander
# aus (siehe tests/run-tests.sh bzw. tests/run-failed-units-watcher-tests.sh
# fuer die eigentlichen Test-Runner) und ist insgesamt nur gruen, wenn JEDER
# einzelne Runner gruen war.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
status=0
for runner in "$DIR"/tests/run-*tests.sh; do
  bash "$runner" "$@" || status=1
done
exit "$status"
