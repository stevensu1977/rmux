#!/bin/bash
set -euo pipefail

# Shell startup files may export flags for unrelated Homebrew packages.
# Keep bundled dependencies independent of those flags and the host OS version.
unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS
export MACOSX_DEPLOYMENT_TARGET=14.0

macos_dir=$(cd "$(dirname "$0")" && pwd)
repo_dir=$(dirname "$macos_dir")
build_dir=${RMUX_BUILD_DIR:-"$macos_dir/.build"}
ghostty_version=v1.3.1
ghostty_commit=332b2aefc6e72d363aa93ab6ecfc86eeeeb5ed28
arch=$(uname -m)
kit="$build_dir/ghostty-$ghostty_version-$arch"

if [[ $(uname -s) != Darwin ]]; then
    echo "Building RMux.app requires macOS and Xcode." >&2
    exit 1
fi

if [[ ! -f "$kit/libghostty.a" || ! -f "$kit/.archive-v2" ]]; then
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
        sdk_tools="$build_dir/ghostty-build-tools"
        mkdir -p "$sdk_tools"
        # Recent Apple libtool versions drop Zig archive members whose offsets
        # are not eight-byte aligned. Pass extracted objects to libtool instead.
        cat > "$sdk_tools/rmux-libtool-v2" <<'LIBTOOL'
#!/bin/bash
set -euo pipefail
if [[ ${1:-} != -static || ${2:-} != -o ]]; then
    exec /usr/bin/xcrun libtool "$@"
fi
output=$3
shift 3
scratch=$(mktemp -d "${TMPDIR:-/tmp}/rmux-archive.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
index=0
for archive in "$@"; do
    if [[ "$archive" != /* ]]; then archive="$PWD/$archive"; fi
    archive_dir="$scratch/$index"
    mkdir -p "$archive_dir"
    (cd "$archive_dir" && zig ar x "$archive")
    chmod -R u+rw "$archive_dir"
    find "$archive_dir" -type f -name '*.o' >> "$scratch/objects"
    index=$((index + 1))
done
/usr/bin/xcrun libtool -static -o "$output" -filelist "$scratch/objects"
LIBTOOL
        chmod +x "$sdk_tools/rmux-libtool-v2"
        # A distinct command name also invalidates Zig's cached archive step.
        sed -i '' -e 's/"libtool",/"rmux-libtool-v2",/' \
            -e 's/"rmux-libtool",/"rmux-libtool-v2",/' src/build/LibtoolStep.zig
        if [[ -n ${GHOSTTY_SDKROOT:-} ]]; then
            if [[ ! -d "$GHOSTTY_SDKROOT/usr/include" ]]; then
                echo "GHOSTTY_SDKROOT must point to a macOS SDK." >&2
                exit 1
            fi
            export SDKROOT="$GHOSTTY_SDKROOT"
            # Zig 0.15 also discovers the build runner's SDK via xcrun,
            # ignoring --sysroot there. Scope SDK discovery to Ghostty only.
            cat > "$sdk_tools/xcrun" <<'XCRUN'
#!/bin/bash
if [[ -n ${GHOSTTY_SDKROOT:-} && ${1:-} == --sdk && ${2:-} == macosx && ${3:-} == --show-sdk-path ]]; then
    printf '%s\n' "$GHOSTTY_SDKROOT"
else
    exec /usr/bin/xcrun "$@"
fi
XCRUN
            chmod +x "$sdk_tools/xcrun"
        fi
        export PATH="$sdk_tools:$PATH"
        zig build -Doptimize=ReleaseFast -Demit-xcframework=true -Demit-macos-app=false \
            -Dxcframework-target=native -Demit-themes=false
    )
    archive=$(find "$source_dir/macos/GhosttyKit.xcframework" -name '*.a' -print -quit)
    test -n "$archive"
    xcrun nm -gU "$archive" > "$build_dir/ghostty-symbols.txt"
    grep ' T _ghostty_init$' "$build_dir/ghostty-symbols.txt" > /dev/null
    mkdir -p "$kit"
    ditto "$(dirname "$archive")/Headers" "$kit/Headers"
    ditto "$source_dir/zig-out/share/ghostty" "$kit/resources"
    cp "$source_dir/LICENSE" "$kit/LICENSE"
    cp "$archive" "$kit/libghostty.a.tmp"
    mv "$kit/libghostty.a.tmp" "$kit/libghostty.a"
    touch "$kit/.archive-v2"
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
cp "$macos_dir/Assets/RMux.icns" "$app/Contents/Resources/RMux.icns"
cp "$macos_dir/terminal.conf" "$app/Contents/Resources/terminal.conf"
cp "$repo_dir/LICENSE" "$app/Contents/Resources/RMux-LICENSE"
cp "$repo_dir/THIRD-PARTY-NOTICES.md" "$app/Contents/Resources/THIRD-PARTY-NOTICES.md"
cp "$repo_dir/licenses/Apache-2.0.txt" "$app/Contents/Resources/Apache-2.0.txt"
cp "$kit/LICENSE" "$app/Contents/Resources/Ghostty-LICENSE"
ditto "$kit/resources" "$app/Contents/Resources/ghostty"
sign_identity=${RMUX_SIGN_IDENTITY:--}
sign_options=(--force --sign "$sign_identity")
if [[ "$sign_identity" != "-" ]]; then
    sign_options+=(--options runtime --timestamp)
fi
codesign "${sign_options[@]}" "$app/Contents/MacOS/rmux"
codesign "${sign_options[@]}" "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
