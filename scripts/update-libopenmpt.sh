#!/usr/bin/env bash
#
# Replace the vendored libopenmpt source with an upstream release and
# re-apply our local patches.
#
#   scripts/update-libopenmpt.sh VERSION [SHA256]
#
# VERSION is a libopenmpt release such as 0.8.10. If SHA256 is given, the
# downloaded tarball must match it; otherwise the computed hash is printed
# and recorded so it can be checked into review.
#
# The script makes two commits so each diff stays reviewable:
#   1. "Vendor libopenmpt VERSION" — the pristine upstream drop
#   2. "Apply local patches to libopenmpt VERSION" — patches/*.patch
# Then it runs `swift build` and `swift test`.
#
# Options (environment variables):
#   NO_COMMIT=1  stage nothing, commit nothing
#   NO_TEST=1    skip swift build / swift test

set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
    sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'
    exit 64
fi

version="$1"
expected_sha="${2:-}"

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
vendor_dir="$repo_root/Sources/Clibopenmpt"
patch_dir="$repo_root/patches"
upstream_file="$patch_dir/UPSTREAM"

tarball="libopenmpt-${version}+release.makefile.tar.gz"
url="https://lib.openmpt.org/files/libopenmpt/src/${tarball}"

cd "$repo_root"

if [[ -z "${NO_COMMIT:-}" ]] && ! git diff --quiet HEAD -- "$vendor_dir" "$patch_dir"; then
    echo "error: uncommitted changes under Sources/Clibopenmpt or patches/" >&2
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "==> Downloading $url"
curl -fL --proto '=https' -o "$work/$tarball" "$url"

if command -v shasum >/dev/null; then
    actual_sha="$(shasum -a 256 "$work/$tarball" | awk '{print $1}')"
else
    actual_sha="$(sha256sum "$work/$tarball" | awk '{print $1}')"
fi
echo "    sha256 $actual_sha"
if [[ -n "$expected_sha" && "$expected_sha" != "$actual_sha" ]]; then
    echo "error: checksum mismatch (expected $expected_sha)" >&2
    exit 1
fi

echo "==> Extracting"
mkdir "$work/src"
tar -xzf "$work/$tarball" -C "$work/src"
extracted="$(find "$work/src" -mindepth 1 -maxdepth 1 -type d)"
if [[ ! -f "$extracted/libopenmpt/libopenmpt.h" ]]; then
    echo "error: unexpected tarball layout in $tarball" >&2
    exit 1
fi

echo "==> Replacing Sources/Clibopenmpt (keeping swift/)"
find "$vendor_dir" -mindepth 1 -maxdepth 1 ! -name swift -exec rm -rf {} +
cp -R "$extracted"/. "$vendor_dir"/

cat > "$upstream_file" <<EOF
version: $version
url: $url
sha256: $actual_sha
EOF

if [[ -z "${NO_COMMIT:-}" ]]; then
    git add -A "$vendor_dir" "$upstream_file"
    git commit -q -m "Vendor libopenmpt $version" -m "Pristine upstream source from $url
sha256 $actual_sha"
fi

echo "==> Applying patches"
shopt -s nullglob
for p in "$patch_dir"/*.patch; do
    echo "    $(basename "$p")"
    if ! git apply --directory=Sources/Clibopenmpt "$p"; then
        echo "error: $(basename "$p") no longer applies; rebase it and re-run" >&2
        exit 1
    fi
done

if [[ -z "${NO_COMMIT:-}" ]]; then
    git add -A "$vendor_dir"
    if ! git diff --cached --quiet; then
        git commit -q -m "Apply local patches to libopenmpt $version"
    fi
fi

if [[ -z "${NO_TEST:-}" ]]; then
    echo "==> swift build && swift test"
    swift build
    swift test
fi

echo "==> Done: libopenmpt $version"
