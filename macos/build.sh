#!/bin/bash
set -euo pipefail

macos_dir=$(cd "$(dirname "$0")" && pwd)
repo_dir=$(dirname "$macos_dir")
build_dir="$macos_dir/.build"
ghostty_version=v1.3.1
ghostty_commit=332b2aefc6e72d363aa93ab6ecfc86eeeeb5ed28
arch=$(uname -m)
kit="$build_dir/ghostty-$ghostty_version-$arch"

if [[ $(uname -s) != Darwin ]]; then
    echo "Building RMux.app requires macOS and Xcode." >&2
    exit 1
fi

if [[ ! -f "$kit/libghostty.a" ]]; then
    if [[ $(zig version) != 0.15.2 ]]; then
        echo "Ghostty $ghostty_version requires Zig 0.15.2." >&2
        exit 1
    fi
    mkdir -p "$build_dir"
    source_dir="$build_dir/ghostty-source-$ghostty_version"
    if [[ ! -d "$source_dir/.git" ]]; then
        git clone --depth 1 --branch "$ghostty_version" https://github.com/ghostty-org/ghostty.git "$source_dir"
    fi
    if [[ $(git -C "$source_dir" rev-parse HEAD) != "$ghostty_commit" ]]; then
        echo "Ghostty checkout does not match the expected release commit." >&2
        exit 1
    fi
    (
        cd "$source_dir"
        zig build -Doptimize=ReleaseFast -Demit-xcframework=true -Demit-macos-app=false \
            -Dxcframework-target=native -Demit-themes=false
    )
    archive=$(find "$source_dir/macos/GhosttyKit.xcframework" -name '*.a' -print -quit)
    test -n "$archive"
    mkdir -p "$kit"
    ditto "$(dirname "$archive")/Headers" "$kit/Headers"
    ditto "$source_dir/zig-out/share/ghostty" "$kit/resources"
    cp "$source_dir/LICENSE" "$kit/LICENSE"
    cp "$archive" "$kit/libghostty.a.tmp"
    mv "$kit/libghostty.a.tmp" "$kit/libghostty.a"
fi

if [[ ${1:-} == --prepare-only ]]; then
    exit 0
fi

app="$build_dir/RMux.app"
rm -rf -- "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cargo build --manifest-path "$repo_dir/Cargo.toml" --target-dir "$repo_dir/target" --release --locked
xcrun swiftc -O -parse-as-library -target "$arch-apple-macos14.0" \
    -I "$kit/Headers" "$macos_dir"/Sources/*.swift "$kit/libghostty.a" \
    -framework Carbon -framework CoreVideo -framework GameController -framework IOSurface \
    -framework Metal -framework QuartzCore -lc++ -o "$app/Contents/MacOS/RMuxApp"

cp "$repo_dir/target/release/rmux" "$app/Contents/MacOS/rmux"
cp "$macos_dir/Info.plist" "$app/Contents/Info.plist"
cp "$macos_dir/terminal.conf" "$app/Contents/Resources/terminal.conf"
cp "$repo_dir/LICENSE" "$app/Contents/Resources/RMux-LICENSE"
cp "$kit/LICENSE" "$app/Contents/Resources/Ghostty-LICENSE"
ditto "$kit/resources" "$app/Contents/Resources/ghostty"
codesign --force --sign - "$app/Contents/MacOS/rmux"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
