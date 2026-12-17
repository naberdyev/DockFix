#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p build

compile() {
    xcrun clang -Os -fobjc-arc -Wall -Wextra -Werror \
        -framework AppKit -framework ApplicationServices "$1" -o "$2"
}

case "${1:-build}" in
    test)
        compile Tests.m build/Tests
        exec build/Tests
        ;;
    build)
        app="build/Dock Fix.app"
        mkdir -p "$app/Contents/MacOS"
        cp Info.plist "$app/Contents/Info.plist"
        compile DockFix.m "$app/Contents/MacOS/DockFix"
        codesign --force --sign - "$app"
        codesign --verify --strict "$app"
        ;;
    *)
        echo "Usage: sh build.sh [build|test]" >&2
        exit 2
        ;;
esac
