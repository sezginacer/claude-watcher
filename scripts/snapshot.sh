#!/bin/bash
# Regenerates docs/menubar.png, docs/panel.png and docs/settings.png from the app's real views.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
VERSION="${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed "s/^v//" || echo dev)}"

# Copy of the app without its entry point, network/timer calls, and bundle-only checks.
sed -e '/^        Task { await refresh() }$/d' \
    -e '/^        schedule()$/d' \
    -e 's/^@main$//' \
    -e 's/Bundle.main.bundleIdentifier != nil/true/' \
    -e "s/?? \"dev\"/?? \"$VERSION\"/" \
    ClaudeWatcher.swift > "$TMP/App.swift"

swiftc -parse-as-library "$TMP/App.swift" scripts/Snapshot.swift -o "$TMP/snapshot"
"$TMP/snapshot" docs
echo "Updated docs/menubar.png docs/panel.png docs/settings.png"
