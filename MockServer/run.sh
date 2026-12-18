#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ ! -x "$SCRIPT_DIR/mock_server" ]; then
  "$SCRIPT_DIR/build.sh"
fi

"$SCRIPT_DIR/mock_server"
