#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OPEN62541_LIB="$ROOT_DIR/Dependencies/open62541/build/bin/libopen62541.a"
OPEN62541_INCLUDE="$ROOT_DIR/Dependencies/open62541/build"

if [ ! -f "$OPEN62541_LIB" ]; then
  echo "open62541 not found. Run ./setup_open62541.sh first."
  exit 1
fi

# mbedtls is required because open62541 is now built with encryption support.
MBEDTLS_DIR="$(brew --prefix mbedtls@3 2>/dev/null || echo /opt/homebrew/opt/mbedtls@3)/lib"

clang "$SCRIPT_DIR/mock_server.c" \
  -I"$OPEN62541_INCLUDE" \
  "$OPEN62541_LIB" \
  "$MBEDTLS_DIR/libmbedtls.a" \
  "$MBEDTLS_DIR/libmbedx509.a" \
  "$MBEDTLS_DIR/libmbedcrypto.a" \
  "$MBEDTLS_DIR/libeverest.a" \
  "$MBEDTLS_DIR/libp256m.a" \
  -o "$SCRIPT_DIR/mock_server" \
  -pthread -lm

echo "Built mock_server at $SCRIPT_DIR/mock_server"
