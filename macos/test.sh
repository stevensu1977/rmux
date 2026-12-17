#!/bin/bash
set -euo pipefail
macos_dir=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$macos_dir/.build"
xcrun swiftc -parse-as-library -module-cache-path "$macos_dir/.build/swift-module-cache" \
    "$macos_dir/Sources/Remote.swift" "$macos_dir/Sources/Workspace.swift" \
    "$macos_dir/Sources/Files.swift" \
    "$macos_dir/Sources/Forwarding.swift" \
    "$macos_dir/Tests/WorkspaceChecks.swift" -o "$macos_dir/.build/workspace-checks"
"$macos_dir/.build/workspace-checks"
