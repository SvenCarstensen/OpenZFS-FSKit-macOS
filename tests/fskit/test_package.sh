#!/bin/sh
# SPDX-License-Identifier: CDDL-1.0
set -eu
umask 077

root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
python3 "$root/tests/fskit/test_package_profiles.py"
cd "${1:-$root}"
build_dir=$(pwd -P)
mkdir -p .local-build
work=$(mktemp -d "$build_dir/.local-build/p.XXXXXX")
socket_dir=
pid=
stop_service() {
    if [ -n "$pid" ]; then
        kill -TERM "$pid" 2>/dev/null || :
        service_pid=$pid
        pid=
        wait "$service_pid"
    fi
}
cleanup() {
    stop_service || :
    if [ -f "$work/server.log" ]; then
        cat "$work/server.log"
    fi
    if [ -n "$socket_dir" ]; then
        rm -f "$socket_dir/s"
        rmdir "$socket_dir" || :
    fi
    rm -r -- "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

package="$root/scripts/fskit-package.sh"
bundle_id=org.example.openzfs.package-test
mkdir "$work/Relocated App"
"$package" --mode adhoc --build-dir "$build_dir" --output-dir "$work" --bundle-id "$bundle_id"
if "$package" --mode adhoc --build-dir "$build_dir" --output-dir "$work" 2>"$work/overwrite.log"; then
    echo "Packaging overwrote an existing application" >&2
    exit 1
fi
grep -q 'output bundle already exists' "$work/overwrite.log"
if "$package" --mode adhoc --output-dir "$work/unused" --identity - 2>"$work/mode.log"; then
    echo "Ad-hoc packaging accepted signing options" >&2
    exit 1
fi
grep -q 'require --mode signed' "$work/mode.log"
if "$package" --mode signed --check-profiles 2>"$work/profile.log"; then
    echo "Signed profile preflight accepted missing provisioning data" >&2
    exit 1
fi
grep -q -- '--host-profile' "$work/profile.log"
printf 'synthetic input\n' >"$work/profile-mock"
if "$package" --mode signed --check-profiles --team-id TESTTEAM01 \
    --identity 0000000000000000000000000000000000000000 \
    --app-group group.org.example.fskit --host-profile "$work/profile-mock" \
    --extension-profile "$work/profile-mock" --service-profile "$work/profile-mock" \
    2>"$work/invalid.log"; then
    echo "Signed profile preflight accepted invalid CMS data" >&2
    exit 1
fi
grep -q 'host profile is not a readable CMS profile' "$work/invalid.log"
if grep -Eq 'profile-mock|TESTTEAM01' "$work/invalid.log"; then
    echo "Profile preflight printed signing arguments" >&2
    exit 1
fi
mv "$work/ZFSFSKit.app" "$work/Relocated App/"
app="$work/Relocated App/ZFSFSKit.app"
extension="$app/Contents/Extensions/ZFSFSKit.appex"
helper="$app/Contents/Helpers/zfs-fskit-pool.app"
service="$helper/Contents/MacOS/zfs-fskit-pool"
broker="$helper/Contents/MacOS/zfs-fskit-disks"

/usr/bin/codesign --verify --deep --strict --all-architectures "$app"
test -x "$broker"
test ! -L "$broker"
test ! -u "$broker"
test ! -g "$broker"
/usr/bin/codesign --verify --strict --all-architectures \
    -R="identifier \"$bundle_id.pool.disks\"" "$broker"
test "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "$bundle_id"
test "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$extension/Contents/Info.plist")" = "$bundle_id.fsext"
test "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$helper/Contents/Info.plist")" = "$bundle_id.pool"
test "$(/usr/bin/plutil -extract LSBackgroundOnly raw "$helper/Contents/Info.plist")" = true
python3 - "$extension/Contents/Info.plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as plist:
    attributes = plistlib.load(plist)["EXAppExtensionAttributes"]

if attributes.get("FSSupportsGenericURLResources") is not True:
    sys.exit("Packaged extension must set FSSupportsGenericURLResources to true")
schemes = attributes.get("FSSupportedSchemes")
if not isinstance(schemes, list) or "zfs" not in schemes:
    sys.exit("Packaged extension must include zfs in FSSupportedSchemes")
PY

for target in "$app" "$extension" "$helper" "$broker"; do
    test ! -e "$target/Contents/embedded.provisionprofile"
    /usr/bin/codesign -d --verbose=2 "$target" 2>"$work/signature.log"
    grep -q '^Signature=adhoc$' "$work/signature.log"
    /usr/bin/codesign -d --entitlements - --xml "$target" >"$work/entitlements.plist"
    if [ "$target" = "$extension" ]; then
        python3 -c 'import plistlib,sys; assert plistlib.load(sys.stdin.buffer) == {
            "com.apple.security.app-sandbox": True,
        }' <"$work/entitlements.plist"
    else
        test ! -s "$work/entitlements.plist"
    fi
done

# Drop overrides so successful loading exercises the relocated bundle.
unset DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH DYLD_INSERT_LIBRARIES
unset DYLD_FRAMEWORK_PATH DYLD_FALLBACK_FRAMEWORK_PATH
# A stale device opener can still have a valid package signature. Check its
# operation list without providing a device or asking for elevated access.
if "$broker" --virtual 2>"$work/operations.log"; then
    echo "The packaged disk broker accepted a missing operation" >&2
    exit 1
else
    test "$?" -eq 2
fi
for operation in serve-checked scrub-checked snapshot-checked; do
    if ! grep -Fq " $operation POOL " "$work/operations.log"; then
        echo "The packaged disk broker lacks $operation" >&2
        exit 1
    fi
done
socket_root=$(CDPATH= cd -- /tmp && pwd -P)
socket_dir=$(mktemp -d "$socket_root/fskit-package.XXXXXX")
export ZFS_FSKIT_SOCKET="$socket_dir/s"
set -- "$work/1" "$work/2" "$work/3" "$work/4"
"$service" create fskit_lab "$@"
"$service" serve fskit_lab "$@" >"$work/server.log" 2>&1 &
pid=$!
attempts=0
until [ -S "$ZFS_FSKIT_SOCKET" ]; do
    kill -0 "$pid"
    attempts=$((attempts + 1))
    if [ "$attempts" -gt 300 ]; then
        echo "Timed out waiting for the packaged pool service" >&2
        exit 1
    fi
    sleep 0.1
done
"$build_dir/fskit-remote-test" write
"$build_dir/fskit-remote-test" verify
stop_service

# The enclosing signatures must reject a broker re-signed after packaging.
/usr/bin/codesign --force --sign - --timestamp=none --identifier "$bundle_id.modified" "$broker"
/usr/bin/codesign --verify --strict "$broker"
for target in "$helper" "$app"; do
    if /usr/bin/codesign --verify --deep --strict "$target" 2>"$work/modified.log"; then
        echo "The package accepted the substituted broker signature" >&2
        exit 1
    fi
done
echo "FSKit package and relocated service tests passed."
