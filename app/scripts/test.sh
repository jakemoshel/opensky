#!/bin/sh
# Run the Swift test suite.
#
# With full Xcode, plain `swift test` works. With Command Line Tools only,
# SwiftPM needs the CLT Testing.framework path and testing macro plugin path,
# and macOS 27.2 CLT needs SDKROOT pinned to MacOSX26.5.sdk because 27.2's
# SwiftUI SDK references SwiftUIMacros without shipping that plugin.
# Extra arguments go to swift test (for example: scripts/test.sh --filter ParserTests).
set -eu
cd "$(dirname "$0")/.."

if [ -z "${SDKROOT:-}" ]; then
  ACTIVE_SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"
  DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [ -n "$ACTIVE_SDK" ] \
    && [ ! -e "$DEV_DIR/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ] \
    && [ ! -e "$DEV_DIR/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/SwiftUIMacros" ] \
    && grep -q 'StateMacro' "$ACTIVE_SDK/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule/"*.swiftinterface 2>/dev/null \
    && [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]; then
    export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
  fi
fi

CLT_FW=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
CLT_TEST_PLUGIN=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing

if [ -d "$CLT_FW/Testing.framework" ] && ! xcrun --show-sdk-platform-path >/dev/null 2>&1; then
  if [ -d "$CLT_TEST_PLUGIN" ]; then
    exec scripts/swiftpm.sh test \
      -Xswiftc -F -Xswiftc "$CLT_FW" \
      -Xlinker -rpath -Xlinker "$CLT_FW" \
      -Xswiftc -plugin-path -Xswiftc "$CLT_TEST_PLUGIN" \
      "$@"
  fi
  exec scripts/swiftpm.sh test \
    -Xswiftc -F -Xswiftc "$CLT_FW" \
    -Xlinker -rpath -Xlinker "$CLT_FW" \
    "$@"
fi

if [ -d "$CLT_TEST_PLUGIN" ]; then
  exec scripts/swiftpm.sh test \
    -Xswiftc -plugin-path -Xswiftc "$CLT_TEST_PLUGIN" \
    "$@"
fi

exec scripts/swiftpm.sh test "$@"
