#!/bin/zsh
set -euo pipefail
SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
exec python3 "$PROJECT_DIR/scripts/build-apps.py" --host-only --signing-identity -
