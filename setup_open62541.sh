#!/bin/bash

# iOPCPlayer - open62541 Setup Script
# Downloads open62541 and builds it as a static arm64 library for macOS,
# linked against Homebrew's mbedtls@3 for OPC UA encryption.
#
# The deployment target matches the Xcode project (MACOSX_DEPLOYMENT_TARGET
# = 26.0). A library built for a newer macOS than the app's deployment target
# triggers linker warnings and can break the app on macOS 26, so the result is
# verified with vtool before the script reports success.

set -euo pipefail

OPEN62541_VERSION="1.4.13"
DEPLOYMENT_TARGET="26.0"
ARCHITECTURE="arm64"

# Picked up by every compiler invocation, also outside of CMake.
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPS_DIR="$SCRIPT_DIR/Dependencies"
LIBRARY="$DEPS_DIR/open62541/build/bin/libopen62541.a"

# Helpers

# Returns success if version $1 <= version $2 (numeric, up to three parts).
version_le() {
    local IFS=.
    local -a a=($1) b=($2)
    local i x y
    for i in 0 1 2; do
        x="${a[i]:-0}"
        y="${b[i]:-0}"
        if (( 10#$x < 10#$y )); then return 0; fi
        if (( 10#$x > 10#$y )); then return 1; fi
    done
    return 0
}

# Prints the highest minimum macOS version (LC_BUILD_VERSION minos) of all
# arm64 objects in a static library. vtool only reads Mach-O files, not
# archives, so the library is thinned to arm64 (if it is fat) and unpacked
# into a temporary directory first. Prints nothing if no minos was found.
max_minos() {
    local lib="$1" tmp src obj minos max=""
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/iopcplayer-minos.XXXXXX")"
    src="$lib"
    if lipo -info "$lib" 2>/dev/null | grep -q "^Architectures in the fat file"; then
        if ! lipo -thin "$ARCHITECTURE" "$lib" -output "$tmp/thin.a" 2>/dev/null; then
            rm -rf "$tmp"
            return 1
        fi
        src="$tmp/thin.a"
    fi
    mkdir "$tmp/objects"
    if ! (cd "$tmp/objects" && ar -x "$src"); then
        rm -rf "$tmp"
        return 1
    fi
    for obj in "$tmp"/objects/*; do
        [ -f "$obj" ] || continue
        while read -r minos; do
            [ -n "$minos" ] || continue
            if [ -z "$max" ] || ! version_le "$minos" "$max"; then
                max="$minos"
            fi
        done < <(vtool -show-build "$obj" 2>/dev/null | awk '$1 == "minos" { print $2 }')
    done
    rm -rf "$tmp"
    echo "$max"
}

# Checks that every object in library $1 targets macOS <= DEPLOYMENT_TARGET.
# Returns 1 (and explains why) otherwise.
check_deployment_target() {
    local lib="$1" minos
    if ! minos="$(max_minos "$lib")" || [ -z "$minos" ]; then
        echo "Error: could not read the minimum macOS version of $lib with vtool -show-build."
        return 1
    fi
    if ! version_le "$minos" "$DEPLOYMENT_TARGET"; then
        echo "Error: $lib targets macOS $minos, but the app's deployment target is $DEPLOYMENT_TARGET."
        return 1
    fi
    echo "✓ $(basename "$lib"): minos $minos (<= $DEPLOYMENT_TARGET)"
}

echo "=== iOPCPlayer - open62541 Setup ==="
echo ""

# Check required tools

if ! command -v brew &>/dev/null; then
    echo "Error: Homebrew is required but not installed."
    echo "Install it from https://brew.sh and run this script again."
    exit 1
fi

for cmd in git cmake; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "Error: $cmd is required but not installed."
        echo "Install it via: brew install $cmd"
        exit 1
    fi
done

for cmd in lipo ar vtool; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "Error: $cmd is required but not installed."
        echo "Install Xcode or the command line tools via: xcode-select --install"
        exit 1
    fi
done

# Require mbedTLS 3
# mbedTLS 4 (Homebrew formula "mbedtls") changed its API and is incompatible
# with open62541 ${OPEN62541_VERSION}. There is deliberately no fallback to it.

MBEDTLS_VERSION="$(brew list --versions mbedtls@3 2>/dev/null | awk '{ print $2 }' || true)"
case "$MBEDTLS_VERSION" in
    3.*) ;;
    *)
        echo "Error: mbedtls@3 (mbedTLS 3.x) is required but not installed."
        echo "mbedTLS 4 (Homebrew formula \"mbedtls\") is incompatible with open62541 ${OPEN62541_VERSION}."
        echo "Install and pin mbedTLS 3, then run this script again:"
        echo ""
        echo "    brew install mbedtls@3 && brew pin mbedtls@3"
        echo ""
        exit 1
        ;;
esac

MBEDTLS_PREFIX="$(brew --prefix mbedtls@3)"
echo "Using mbedtls@3 $MBEDTLS_VERSION at: $MBEDTLS_PREFIX"

# The Xcode project links these archives directly (OTHER_LDFLAGS).
for lib in libmbedtls.a libmbedx509.a libmbedcrypto.a libeverest.a libp256m.a; do
    if [ ! -f "$MBEDTLS_PREFIX/lib/$lib" ]; then
        echo "Error: $MBEDTLS_PREFIX/lib/$lib is missing."
        echo "Reinstall mbedTLS 3 via: brew reinstall mbedtls@3 && brew pin mbedtls@3"
        exit 1
    fi
done

if [ "$MBEDTLS_PREFIX" != "/opt/homebrew/opt/mbedtls@3" ]; then
    echo "⚠ Warning: the Xcode project expects mbedtls@3 at /opt/homebrew/opt/mbedtls@3."
    echo "  Adjust HEADER_SEARCH_PATHS, LIBRARY_SEARCH_PATHS and OTHER_LDFLAGS if your Homebrew prefix differs."
fi

PINNED_FORMULAE="$(brew list --pinned 2>/dev/null || true)"
if ! grep -qx "mbedtls@3" <<< "$PINNED_FORMULAE"; then
    echo "Note: mbedtls@3 is not pinned. Pin it so \"brew upgrade\" keeps the tested version:"
    echo "    brew pin mbedtls@3"
fi

# The app also links the mbedTLS archives statically, so they should not
# target a newer macOS than the app either. Warn only: they come from Homebrew.
for lib in libmbedtls.a libmbedx509.a libmbedcrypto.a libeverest.a libp256m.a; do
    MBEDTLS_MINOS="$(max_minos "$MBEDTLS_PREFIX/lib/$lib" || true)"
    if [ -n "$MBEDTLS_MINOS" ] && ! version_le "$MBEDTLS_MINOS" "$DEPLOYMENT_TARGET"; then
        echo "⚠ Warning: $lib targets macOS $MBEDTLS_MINOS (app deployment target: $DEPLOYMENT_TARGET)."
        echo "  Expect linker warnings; the app may not run on macOS $DEPLOYMENT_TARGET."
    fi
done
echo ""

# Create dependencies directory
mkdir -p "$DEPS_DIR"
cd "$DEPS_DIR"

# Remove old failed build if exists
if [ -d "open62541" ] && [ ! -f "$LIBRARY" ]; then
    echo "Removing incomplete previous build..."
    rm -rf open62541
fi

# Check if already installed (and built for the right deployment target)
if [ -f "$LIBRARY" ]; then
    echo "open62541 is already installed. Verifying deployment target..."
    if ! check_deployment_target "$LIBRARY"; then
        echo "Delete the Dependencies/open62541 folder and run this script again to rebuild it."
        exit 1
    fi
    echo "To reinstall, delete the Dependencies/open62541 folder and run this script again."
    exit 0
fi

echo "Downloading open62541 v${OPEN62541_VERSION}..."

# Clone open62541
if [ ! -d "open62541" ]; then
    git clone --depth 1 --branch "v${OPEN62541_VERSION}" https://github.com/open62541/open62541.git
fi

cd open62541

# Local fixes for open62541 (patches/): applied once, skipped when already in.
for PATCH in "$SCRIPT_DIR"/patches/open62541-*.patch; do
    [ -f "$PATCH" ] || continue
    if git apply --reverse --check "$PATCH" 2>/dev/null; then
        echo "Patch already applied: $(basename "$PATCH")"
    else
        echo "Applying patch: $(basename "$PATCH")"
        git apply "$PATCH"
    fi
done

echo "Building open62541 (${ARCHITECTURE}, macOS ${DEPLOYMENT_TARGET})..."

# Create build directory
mkdir -p build
cd build

# Configure with CMake - fixed configuration for macOS/Swift compatibility
# IMPORTANT: Use libc++ to match Swift/Objective-C++ runtime
cmake .. \
    -DCMAKE_BUILD_TYPE=Release \
    -DOPEN62541_VERSION="v${OPEN62541_VERSION}" \
    -DCMAKE_OSX_ARCHITECTURES="$ARCHITECTURE" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DCMAKE_C_FLAGS="-fPIC" \
    -DCMAKE_CXX_FLAGS="-stdlib=libc++ -fPIC -std=c++23" \
    -DCMAKE_CXX_STANDARD=23 \
    -DCMAKE_CXX_STANDARD_REQUIRED=ON \
    -DUA_ENABLE_AMALGAMATION=ON \
    -DUA_ENABLE_SUBSCRIPTIONS=ON \
    -DUA_ENABLE_SUBSCRIPTIONS_EVENTS=ON \
    -DUA_ENABLE_SUBSCRIPTIONS_ALARMS_CONDITIONS=ON \
    -DUA_ENABLE_METHODCALLS=ON \
    -DUA_ENABLE_NODEMANAGEMENT=ON \
    -DUA_ENABLE_DISCOVERY=ON \
    -DUA_ENABLE_DISCOVERY_MULTICAST=OFF \
    -DUA_ENABLE_HISTORIZING=ON \
    -DUA_ENABLE_PUBSUB=ON \
    -DUA_ENABLE_PUBSUB_INFORMATIONMODEL=ON \
    -DUA_ENABLE_QUERY=ON \
    -DUA_ENABLE_ENCRYPTION=MBEDTLS \
    -DUA_ENABLE_ENCRYPTION_MBEDTLS=ON \
    -DMBEDTLS_INCLUDE_DIRS="$MBEDTLS_PREFIX/include" \
    -DMBEDTLS_LIBRARY="$MBEDTLS_PREFIX/lib/libmbedtls.a" \
    -DMBEDX509_LIBRARY="$MBEDTLS_PREFIX/lib/libmbedx509.a" \
    -DMBEDCRYPTO_LIBRARY="$MBEDTLS_PREFIX/lib/libmbedcrypto.a" \
    -DUA_BUILD_EXAMPLES=OFF \
    -DUA_BUILD_UNIT_TESTS=OFF \
    -DUA_NAMESPACE_ZERO=FULL

# Build
cmake --build . --config Release -j"$(sysctl -n hw.ncpu)"

# Verify the library uses the correct C++ runtime
echo ""
echo "Verifying C++ runtime compatibility..."
if nm -g bin/libopen62541.a 2>/dev/null | grep -q "__ZNSt3__1"; then
    echo "✓ Library uses libc++ (compatible with Swift)"
else
    echo "⚠ Warning: Library may not use libc++ - could cause runtime issues"
fi

# Verify the deployment target (hard requirement for the App Store build)
echo ""
echo "Verifying deployment target..."
if ! check_deployment_target "$LIBRARY"; then
    echo "The build did not honour CMAKE_OSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET. Aborting."
    echo "Delete the Dependencies/open62541 folder and run this script again."
    exit 1
fi

echo ""
echo "=== Build Complete ==="
echo ""
echo "open62541 has been built successfully!"
echo ""
echo "Library location: $LIBRARY"
echo "Header location: $DEPS_DIR/open62541/build/open62541.h"
echo ""
echo "The Xcode project is already configured to use this library."
echo "Just open OPC_player.xcodeproj and build."
echo ""
