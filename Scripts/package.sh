#!/bin/bash
set -euo pipefail
export PATH="/opt/homebrew/bin:${PATH}"

root="$(cd "$(dirname "$0")/.." && pwd)"
output="${1:?Usage: bash Scripts/package.sh OUTPUT_DIRECTORY}"
if [[ "$#" != 1 || ! -d "${output}" ]]; then
    printf 'Output directory must exist.\n' >&2
    exit 2
fi
output="$(cd "${output}" && pwd)"

version="$(awk '$1 == "APP_VERSION" && $2 == "=" && NF == 3 { print $3 }' "${root}/Version.xcconfig")"
if [[ ! "${version}" =~ ^1\.[1-9][0-9]*\.[1-9][0-9]*$ ]]; then
    printf 'APP_VERSION in Version.xcconfig must use 1.R.B with positive R and B.\n' >&2
    exit 1
fi

name="muzika-${version}-macos-arm64.zip"
if [[ -e "${output}/${name}" || -L "${output}/${name}" ]]; then
    printf 'Archive already exists: %s\n' "${output}/${name}" >&2
    exit 1
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-package.XXXXXXXX")"
archive=""
trap 'rm -rf "${scratch}"; if [[ -n "${archive}" ]]; then rm -f "${archive}"; fi' EXIT
archive="$(mktemp "${output}/.muzika-package.XXXXXXXX")"

xcodebuild -project "${root}/muzika.xcodeproj" -scheme muzika -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "${scratch}/build" \
    MUZIKA_WHEELS="${MUZIKA_WHEELS:-${root}/.build/checks}" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO COMPILER_INDEX_STORE_ENABLE=NO build -quiet

app="${scratch}/build/Build/Products/Release/MUZIKA?.app"
ditto -c -k --sequesterRsrc --keepParent "${app}" "${archive}"
unzip -tq "${archive}"
ditto -x -k "${archive}" "${scratch}/unpacked"
app="${scratch}/unpacked/MUZIKA?.app"

codesign --verify --strict --deep "${app}"
architectures="$(lipo -archs "${app}/Contents/MacOS/MUZIKA?")"
shortVersion="$(plutil -extract CFBundleShortVersionString raw "${app}/Contents/Info.plist")"
buildVersion="$(plutil -extract CFBundleVersion raw "${app}/Contents/Info.plist")"
test "${architectures}" = arm64
test "${shortVersion}" = "${version}"
test "${buildVersion}" = "${version}"
codesign -d --entitlements :- "${app}" > "${scratch}/entitlements.plist" 2>/dev/null
sandbox="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "${scratch}/entitlements.plist")"
test "${sandbox}" = true
if taskAccess="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.get-task-allow' "${scratch}/entitlements.plist" 2>/dev/null)"; then
    test "${taskAccess}" = false
fi

target="$(cd "${scratch}/build/Build/Intermediates.noindex/muzika.build/Release/muzika.build" && pwd -P)"
verified="$(python3.15 -Werror -I "${root}/Scripts/check_membership.py" --package "${target}" "${app}/Contents/Resources")"
if [[ "${verified}" != --package ]]; then
    printf '%s\n' 'Incomplete package membership checks' >&2
    exit 1
fi
ln "${archive}" "${output}/${name}"
printf '%s\n' "${output}/${name}"
