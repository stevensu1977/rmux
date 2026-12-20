#!/bin/bash
# Prepare a signed, notarized release. Add --publish to commit and publish it.
set -eEuo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
    printf 'Usage: bash macos/release.sh VERSION [--publish]\n'
    printf 'Example: bash macos/release.sh 0.1.2 --publish\n'
}
if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi
[[ $# -ge 1 && $# -le 2 ]] || { usage >&2; exit 1; }
version=${1#v}
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] \
    || fail "Use a stable version such as 0.1.2."
publish=false
if [[ $# == 2 ]]; then
    [[ $2 == --publish ]] || fail "Unknown option: $2"
    publish=true
fi
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] \
    || fail "This release script requires an Apple Silicon Mac."
for tool in git python3 cargo xcrun codesign security ditto spctl shasum; do
    command -v "$tool" >/dev/null || fail "Missing command: $tool"
done
if $publish; then command -v gh >/dev/null || fail "Install GitHub CLI (gh) first."; fi

repo_dir=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_dir"
[[ -z $(git status --porcelain) ]] || fail "Commit your source changes before running this script."
branch=$(git symbolic-ref --quiet --short HEAD) || fail "Check out a branch first."
source_head=$(git rev-parse HEAD)
tag="v$version"
if git show-ref --verify --quiet "refs/tags/$tag"; then fail "Local tag $tag already exists."; fi
repo=$(git remote get-url origin | python3 -c '
import re, sys
match = re.fullmatch(r"(?:https://github\.com/|git@github\.com:)([^/]+/[^/]+?)(?:\.git)?", sys.stdin.read().strip())
if not match: sys.exit("origin must be a GitHub HTTPS or SSH repository URL.")
print(match[1])
')
remote_tag=$(git ls-remote --tags origin "refs/tags/$tag")
[[ -z "$remote_tag" ]] || fail "Remote tag $tag already exists; choose a new version."
if $publish; then gh auth status >/dev/null 2>&1 || fail "Run gh auth login first."; fi

build_dir="$repo_dir/macos/.build"
mkdir -p "$build_dir"
stage=$(mktemp -d "$build_dir/release-$version.XXXXXX")
phase="signing and notarization preflight"
trap 'printf "Release stopped during %s. Local artifacts and logs: %s\n" "$phase" "$stage" >&2' ERR
profile=${RMUX_NOTARY_PROFILE:-RMux}
identity=${RMUX_SIGN_IDENTITY:-}
if [[ -z "$identity" ]]; then
    identity=$(security find-identity -v -p codesigning | python3 -c '
import re, sys
identities = re.findall(r"\b([0-9A-F]{40})\s+\"Developer ID Application:[^\"\n]+\"", sys.stdin.read())
if len(identities) != 1:
    sys.exit("Set RMUX_SIGN_IDENTITY to a local Developer ID Application identity.")
print(identities[0])
')
fi
[[ "$identity" != "-" ]] || fail "A Developer ID Application identity is required."
xcrun notarytool history --keychain-profile "$profile" --output-format json \
    >"$stage/notary-history.json" 2>"$stage/notary-history.log"

# Update only release metadata. Credentials and signing identities stay local.
phase="version and changelog updates"
python3 - "$version" "$repo" "$stage/RELEASE-NOTES.md" <<'PY'
from datetime import datetime, timezone
from pathlib import Path
import plistlib, re, sys

version, repo, notes_path = sys.argv[1:]
cargo = Path("Cargo.toml")
lock = Path("Cargo.lock")
info = Path("macos/Info.plist")
changelog = Path("CHANGELOG.md")
old = re.search(r'^version = "([^"]+)"', cargo.read_text(), re.M)[1]
locked = re.findall(r'\[\[package\]\]\nname = "rmux"\nversion = "([^"]+)"', lock.read_text())
plist = plistlib.loads(info.read_bytes())
assert locked == [old] and plist["CFBundleShortVersionString"] == old, "Existing versions disagree."
assert tuple(map(int, version.split("."))) >= tuple(map(int, old.split("."))), "Version must not decrease."
text = changelog.read_text()
if version != old:
    match = re.search(r"^## Unreleased\s*\n(.*?)(?=^## |\Z)", text, re.M | re.S)
    assert match and re.search(r"^- ", match[1], re.M), "Add release notes under Unreleased first."
    body = match[1].strip()
    date = datetime.now(timezone.utc).date().isoformat()
    text = text[:match.start()] + f"## Unreleased\n\n## [{version}] - {date}\n\n{body}\n\n" + text[match.end():]
    text = text.rstrip() + f"\n[{version}]: https://github.com/{repo}/compare/v{old}...v{version}\n"
    cargo_text, count = re.subn(r'^version = "[^"]+"', f'version = "{version}"', cargo.read_text(), count=1, flags=re.M)
    assert count == 1
    lock_text, count = re.subn(r'(\[\[package\]\]\nname = "rmux"\nversion = ")[^"]+(")',
                             lambda m: m[1] + version + m[2], lock.read_text())
    assert count == 1
    info_text = info.read_text()
    for key, value in [("CFBundleShortVersionString", version), ("CFBundleVersion", str(int(plist["CFBundleVersion"]) + 1))]:
        info_text, count = re.subn(r"(<key>" + key + r"</key>\s*<string>)[^<]+(</string>)",
                                  lambda m: m[1] + value + m[2], info_text)
        assert count == 1
    cargo.write_text(cargo_text)
    lock.write_text(lock_text)
    info.write_text(info_text)
    changelog.write_text(text)
match = re.search(r"^## \[" + re.escape(version) + r"\][^\n]*\n(.*?)(?=^## |\Z)", text, re.M | re.S)
assert match and re.search(r"^- ", match[1], re.M), "No changelog entry for this version."
Path(notes_path).write_text(match[1].strip() + "\n")
PY
git diff --check
git diff HEAD --binary >"$stage/source.diff"
git status --porcelain >"$stage/source.status"

# Build in isolation so an existing local RMux.app remains usable.
kit="ghostty-v1.3.1-arm64"
if [[ -f "$build_dir/$kit/.archive-v2" ]]; then ln -s "$build_dir/$kit" "$stage/$kit"; fi
printf 'Building RMux %s. Logs: %s\n' "$version" "$stage"
phase="workspace checks (workspace-checks.log)"
bash macos/test.sh >"$stage/workspace-checks.log" 2>&1
phase="app build (build.log)"
RMUX_BUILD_DIR="$stage" RMUX_SIGN_IDENTITY="$identity" bash macos/build.sh >"$stage/build.log" 2>&1
phase="signature verification (signature.log)"
app="$stage/RMux.app"
codesign --display --verbose=4 "$app" >"$stage/signature.log" 2>&1
grep -q '^Authority=Developer ID Application:' "$stage/signature.log" \
    || fail "The app does not have a Developer ID Application signature."
ditto -c -k --keepParent "$app" "$stage/submission.zip"
printf 'Submitting for Apple notarization...\n'
phase="Apple notarization (notary-result.json and notary-result.log)"
xcrun notarytool submit "$stage/submission.zip" --keychain-profile "$profile" \
    --wait --output-format json >"$stage/notary-result.json" 2>"$stage/notary-result.log"
python3 - "$stage/notary-result.json" <<'PY'
import json, sys
assert json.load(open(sys.argv[1]))["status"] == "Accepted", "Apple did not accept this submission."
PY
phase="ticket stapling (stapler.log)"
xcrun stapler staple "$app" >"$stage/stapler.log" 2>&1
ditto -c -k --keepParent "$app" "$stage/RMux.zip"
mkdir "$stage/verify"
ditto -x -k "$stage/RMux.zip" "$stage/verify"
verified="$stage/verify/RMux.app"
phase="download verification (verification.log)"
codesign --verify --deep --strict "$verified" >"$stage/verification.log" 2>&1
xcrun stapler validate "$verified" >>"$stage/verification.log" 2>&1
spctl --assess --type execute --verbose=2 "$verified" >>"$stage/verification.log" 2>&1
grep -q 'Notarized Developer ID' "$stage/verification.log" || fail "Gatekeeper verification failed."
[[ $("$verified/Contents/MacOS/rmux" --version) == "rmux $version" ]] || fail "The packaged CLI version is incorrect."
python3 - "$verified/Contents/Info.plist" "$version" <<'PY'
import plistlib, sys
assert plistlib.load(open(sys.argv[1], "rb"))["CFBundleShortVersionString"] == sys.argv[2]
PY
python3 - "$verified" >>"$stage/verification.log" 2>&1 <<'PY'
from pathlib import Path
import re, subprocess, sys
for name in ["RMuxApp", "rmux"]:
    output = subprocess.check_output(["xcrun", "vtool", "-show-build",
                                      str(Path(sys.argv[1]) / "Contents/MacOS" / name)], text=True)
    minimums = re.findall(r"\bminos\s+([0-9.]+)", output)
    assert minimums, f"{name}: missing macOS deployment target"
    assert all(tuple(map(int, value.split(".")[:2])) <= (14, 0) for value in minimums), \
        f"{name}: deployment target exceeds macOS 14: {minimums}"
    print(f"{name}: verified macOS minimum {', '.join(minimums)}")
PY
for check in --renderer-check --selection-copy-check --link-open-check; do
    "$verified/Contents/MacOS/RMuxApp" "$check" >>"$stage/verification.log" 2>&1
done
if command -v tmux >/dev/null; then
    "$verified/Contents/MacOS/RMuxApp" --tmux-copy-check "$(command -v tmux)" >>"$stage/verification.log" 2>&1
fi
(cd "$stage" && shasum -a 256 RMux.zip > SHA256SUMS)
[[ $(git rev-parse HEAD) == "$source_head" ]] || fail "HEAD changed during the build."
git diff HEAD --binary >"$stage/verified-source.diff"
git status --porcelain >"$stage/verified-source.status"
cmp -s "$stage/source.diff" "$stage/verified-source.diff" \
    && cmp -s "$stage/source.status" "$stage/verified-source.status" \
    || fail "Source files changed during the build. Rebuild before publishing."

if ! $publish; then
    printf 'Prepared: %s/RMux.zip\nChangelog: %s/RELEASE-NOTES.md\n' "$stage" "$stage"
    printf 'Nothing was committed, pushed, or published.\n'
    printf 'Review and commit the version/changelog changes before rerunning with --publish.\n'
    exit 0
fi
if ! git diff --quiet HEAD -- Cargo.toml Cargo.lock macos/Info.plist CHANGELOG.md; then
    phase="release metadata commit"
    git add -- Cargo.toml Cargo.lock macos/Info.plist CHANGELOG.md
    git commit -m "Release $tag"
fi
phase="branch push"
git push origin "HEAD:refs/heads/$branch"
phase="release tag"
git tag -a "$tag" -m "RMux $tag"
git push origin "refs/tags/$tag"
phase="GitHub release upload"
gh release create "$tag" --repo "$repo" --verify-tag --title "RMux $tag" \
    --notes-file "$stage/RELEASE-NOTES.md" "$stage/RMux.zip" "$stage/SHA256SUMS"
