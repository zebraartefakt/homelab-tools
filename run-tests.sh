#!/usr/bin/env bash
# Duenner Wrapper, siehe tests/run-tests.sh fuer den eigentlichen Test-Runner.
set -euo pipefail
exec "$(dirname "${BASH_SOURCE[0]}")/tests/run-tests.sh" "$@"
