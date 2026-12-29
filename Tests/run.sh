#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temporary="$(mktemp -d "${TMPDIR:-/tmp}/cornice-tests.XXXXXXXX")"
trap 'rm -rf "$temporary"' EXIT
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -parse-as-library -target "$(uname -m)-apple-macos26.0" \
    Cornice/CollapsedStatusItem.swift Cornice/NativeOverflowPlan.swift Cornice/NativeOverflowLayout.swift Cornice/LeadingMenuGeometry.swift \
    Cornice/MenuBarInteraction.swift Cornice/MenuBarHitTest.swift \
    Cornice/MenuBarAccessIssue.swift Cornice/MenuBarPointerRegion.swift \
    Cornice/MenuBarClassificationScope.swift Cornice/MenuBarItem.swift \
    Tests/NativeVisibilityChecks.swift \
    -o "$temporary/native-visibility"
"$temporary/native-visibility"
