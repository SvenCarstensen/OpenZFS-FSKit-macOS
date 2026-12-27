#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0

set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd -P)
build="$repo/.local-build/cli-dev"
mkdir -p "$build"
fixture=$(mktemp -d "$build/test.XXXXXXXX")
trap 'rm -rf "$fixture"' EXIT

export TERRACLI_TEST_HOME="$fixture/home"
export TERRACLI_TEST_DISKUTIL="$fixture/mock-diskutil"
export TERRACLI_TEST_MOUNTS='[]'
export TERRACLI_TEST_MODE=valid
export TERRACLI_TEST_LOG="$fixture/calls"
export TERRACLI_TEST_INVENTORY="$fixture/devices.plist"
export TERRACLI_TEST_GUID=18446744073709551614
export TERRACLI_TEST_HEALTH=ONLINE
export TERRACLI_TEST_LAYOUT=RAIDZ1
export TERRACLI_TEST_REBUILD_STATE="$fixture/rebuild-state"
export TERRACLI_TEST_RENAME_STATE="$fixture/rename-state"
export TERRACLI_TEST_ACCESS_LOG="$fixture/access-calls"
access_tools="$TERRACLI_TEST_HOME/access/Helpers/zfs-fskit-pool.app/Contents/MacOS"
export TERRACLI_TEST_ACCESS_BROKER="$access_tools/zfs-fskit-disks"
export TERRACLI_TEST_SERVICE_STATE="$fixture/service-state"
export TERRACLI_TEST_SERVICE_STUB="$fixture/mock-service.py"

app="$fixture/Relocated ZFSFSKit.app"
helpers="$app/Contents/Helpers"
pool_tools="$helpers/zfs-fskit-pool.app/Contents/MacOS"
cli_tools="$helpers/FSKitCLI"
menu_tools="$helpers/OpenZFSMenu.app/Contents/MacOS"
cli="$cli_tools/zfs-fskit"
bin="$TERRACLI_TEST_HOME/.local/bin"
base="$TERRACLI_TEST_HOME/Library/Application Support/OpenZFS-FSKit"
config="$base/testpool/pool.json"
export TERRACLI_TEST_BROKER="$pool_tools/zfs-fskit-disks"
mkdir -m 700 "$TERRACLI_TEST_HOME"
mkdir -p "$pool_tools" "$access_tools" "$cli_tools" "$menu_tools" "$app/Contents/MacOS" "$bin"

write_pool_build() {
    cat > "$1/../Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.openzfsonosx.fskit.pool</string>
<key>CFBundleVersion</key><string>$2</string>
</dict></plist>
PLIST
}
write_pool_build "$pool_tools" 2449
write_pool_build "$access_tools" 2449

source="$repo/cmd/os/macos/ZFSFSKit/installer/cli/TerraCLI.swift"
foreground="$repo/cmd/os/macos/ZFSFSKit/installer/Foreground.swift"
compression="$repo/cmd/os/macos/ZFSFSKit/installer/Compression.swift"
swiftc=(/usr/bin/xcrun swiftc -swift-version 6 -target arm64-apple-macos27.0 -warnings-as-errors)
cli_sources=$(dirname "$source")
sources=(
    "$source" "$cli_sources/MacArchive.swift" "$cli_sources/MacLinkPermissions.swift"
    "$cli_sources/MacMetadataCompare.swift" "$foreground" "$compression" "$repo/cmd/os/macos/ZFSFSKit/installer/PoolServiceBuild.swift" "$repo/cmd/os/macos/ZFSFSKit/installer/ExtensionRuntime.swift" "$repo/cmd/os/macos/ZFSFSKit/installer/EngineStrings.swift"
)
cli_imports=(-I "$cli_sources/MacArchiveACL")
"${swiftc[@]}" "${cli_imports[@]}" "${sources[@]}" -o "$fixture/production"
"${swiftc[@]}" -DTESTING "${cli_imports[@]}" "${sources[@]}" -o "$cli"
/usr/bin/xcrun clang -Wall -Wextra -Werror -dynamiclib "$repo/tests/fskit/archive_sync_fault.c" \
    -o "$fixture/archive_sync_fault.dylib"
(cd "$repo" && python3 -B tests/fskit/test_mac_archive.py "$cli" --sync-faults "$fixture/archive_sync_fault.dylib")
(cd "$repo" && python3 -B tests/fskit/test_mac_metadata_compare.py "$cli")

cat > "$fixture/ForegroundProbe.swift" <<'SWIFT'
import Darwin
import Foundation

@main
enum ForegroundProbe {
    static func main() throws {
        let literal = ["literal $() ' argument", "", "one\ntwo"]
        let executable = CommandLine.arguments[0]
        let args = Array(CommandLine.arguments.dropFirst())
        if !args.isEmpty {
            if args == ["signal"] {
                kill(getpid(), SIGTERM)
                exit(40)
            }
            guard args.count == 5, getpgrp() == Int32(args[1]),
                  tcgetpgrp(STDIN_FILENO) == getpgrp(), isatty(STDERR_FILENO) == 1,
                  Array(args.dropFirst(2)) == literal else { exit(41) }
            if args[0] == "capture" {
                guard isatty(STDOUT_FILENO) == 0 else { exit(42) }
                FileHandle.standardError.write(Data("prompt was inherited\n".utf8))
                guard readLine() == "authorized" else { exit(43) }
                FileHandle.standardOutput.write(Data(repeating: 65, count: 256 * 1024))
                exit(0)
            }
            guard args[0] == "inherit", isatty(STDOUT_FILENO) == 1 else { exit(44) }
            print("uncaptured output")
            exit(17)
        }

        let group = String(getpgrp())
        let captured = try runForeground(executable, ["capture", group] + literal, capture: true)
        guard captured.status == 0, captured.output == Data(repeating: 65, count: 256 * 1024) else { exit(45) }
        let inherited = try runForeground(executable, ["inherit", group] + literal, capture: false)
        guard inherited.status == 17, inherited.output.isEmpty else { exit(46) }
        let signaled = try runForeground(executable, ["signal"], capture: true)
        guard signaled.status == 128 + SIGTERM else { exit(47) }
        print("foreground probe passed")
    }
}
SWIFT
"${swiftc[@]}" "$foreground" "$fixture/ForegroundProbe.swift" -o "$fixture/foreground-probe"

python3 -B - "$fixture/foreground-probe" <<'PYTHON'
import errno
import os
import pty
import select
import signal
import sys
import time

probe = sys.argv[1]
pid, terminal = pty.fork()
if pid == 0:
    os.execv(probe, [probe])

output = bytearray()
deadline = time.monotonic() + 15
try:
    while True:
        now = time.monotonic()
        if now >= deadline or not select.select([terminal], [], [], deadline - now)[0]:
            os.killpg(pid, signal.SIGKILL)
            raise SystemExit(f'Foreground probe timed out: {output!r}')
        try:
            chunk = os.read(terminal, 4096)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            break
        if not chunk:
            break
        prompted = b'prompt was inherited' in output
        output.extend(chunk)
        if not prompted and b'prompt was inherited' in output:
            os.write(terminal, b'authorized\n')
finally:
    os.close(terminal)
    _, status = os.waitpid(pid, 0)

if status != 0 or any(marker not in output for marker in (b'uncaptured output', b'foreground probe passed')):
    raise SystemExit(f'Foreground probe failed with wait status {status}: {output!r}')
PYTHON

cat > "$TERRACLI_TEST_ACCESS_BROKER" <<'STUB'
#!/bin/bash
set -eu
[[ "$1" == --access ]]
(IFS=$'\t'; printf '%s\n' "$*") >> "$TERRACLI_TEST_ACCESS_LOG"
shift
if [[ "$*" == check ]]; then
    [[ "${TERRACLI_TEST_ACCESS_DENY:-}" != check ]] || exit 125
    exit 0
fi
case "$1" in
    --confirm-rename) operation=rename ;;
    status|scrub-checked|snapshot-checked|serve-checked|serve-ro-checked|plan-rebuild|--confirm-replace|--confirm-destroy|--confirm-destroy-pool)
        operation=$1 ;;
    *) exit 78 ;;
esac
[[ "${TERRACLI_TEST_ACCESS_DENY:-}" != "$operation" ]] || exit 125
if [[ "$operation" == status && -n "${TERRACLI_TEST_ACCESS_BOOT_RACE:-}" ]]; then
    /bin/cp "$TERRACLI_TEST_ACCESS_BOOT_RACE" "$TERRACLI_TEST_HOME/boot.plist"
fi
if [[ "$operation" == --confirm-destroy ]]; then
    "$TERRACLI_TEST_BROKER" "$@"
    printf 'OpenZFS-Created-GUID %s\n' "${TERRACLI_TEST_ACCESS_CREATED_GUID:-$TERRACLI_TEST_GUID}"
    exit 0
fi
exec "$TERRACLI_TEST_BROKER" "$@"
STUB

cat > "$TERRACLI_TEST_DISKUTIL" <<'STUB'
#!/bin/bash
set -eu
[[ "$#" == 2 && "$1" == list && "$2" == -plist ]]
exec /bin/cat "$TERRACLI_TEST_INVENTORY"
STUB

cat > "$TERRACLI_TEST_SERVICE_STUB" <<'PYTHON'
import os
from pathlib import Path
import signal
import sys
import time

state = Path(os.environ["TERRACLI_TEST_SERVICE_STATE"])

def export(signum, frame):
    time.sleep(0.25)
    with state.open("a") as stream:
        stream.write("exported\n")
    sys.exit(0)

signal.signal(signal.SIGTERM, export)
state.write_text(f"{os.getpid()}\n")
print("Serving zfs://localhost/" + sys.argv[1], flush=True)
while True:
    signal.pause()
PYTHON

cat > "$TERRACLI_TEST_BROKER" <<'STUB'
#!/bin/bash
set -eu
rebuild_state=
if [[ -f "$TERRACLI_TEST_REBUILD_STATE" ]]; then rebuild_state=$(< "$TERRACLI_TEST_REBUILD_STATE"); fi
case "${1:-}" in
  serve-checked|serve-ro-checked)
    [[ "$#" == 7 && "${!#}" == "$TERRACLI_TEST_GUID" ]]
    (IFS=$'\t'; printf '%s\n' "$*") >> "$TERRACLI_TEST_LOG"
    exec python3 -B "$TERRACLI_TEST_SERVICE_STUB" "$2"
    ;;
  status)
    [[ "$#" == 6 || ( "$#" == 7 && "$7" =~ ^[0-9]+$ ) ]]
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "${7:-}" >> "$TERRACLI_TEST_LOG"
    ;;
  scrub-checked|snapshot-checked)
    expected=7
    if [[ "$1" == snapshot-checked ]]; then expected=8; fi
    [[ "$#" == "$expected" ]]
    (IFS=$'\t'; printf '%s\n' "$*") >> "$TERRACLI_TEST_LOG"
    [[ "${!#}" == "${TERRACLI_TEST_WRITE_GUID:-$TERRACLI_TEST_GUID}" ]] || exit 77
    if [[ "$1" == scrub-checked && "$rebuild_state" == attached && "${TERRACLI_TEST_SCRUB_INCOMPLETE:-}" != yes ]]; then
        printf 'rebuilt\n' > "$TERRACLI_TEST_REBUILD_STATE"
    fi
    ;;
  plan-rebuild|--confirm-replace|--confirm-destroy|--confirm-destroy-pool|--confirm-rename)
    (IFS=$'\t'; printf '%s\n' "$*") >> "$TERRACLI_TEST_LOG"
    case "$1" in
      plan-rebuild)
        [[ "$#" == 10 && ( ! -e "$TERRACLI_TEST_REBUILD_STATE" || "$rebuild_state" == replacing ) ]] || exit 9
        if [[ "${TERRACLI_TEST_EDIT_REPLACEMENT_JOURNAL:-}" == yes ]]; then
          pending="$TERRACLI_TEST_HOME/Library/Application Support/OpenZFS-FSKit/$2/replace-pending.json"
          /usr/bin/sed "s/$TERRACLI_TEST_GUID/3/" "$pending" > "$pending.changed"
          /bin/cat "$pending.changed" > "$pending"
          /bin/rm "$pending.changed"
        fi
        ;;
      --confirm-replace)
        [[ "$#" == 11 && "$2" == rebuild ]]
        pending="$TERRACLI_TEST_HOME/Library/Application Support/OpenZFS-FSKit/$3/replace-pending.json"
        [[ "$(/usr/bin/stat -f '%Lp' "$pending")" == 600 ]]
        if [[ "${TERRACLI_TEST_CHECK_LOCK:-}" == yes ]]; then
          status=0
          zfs-fskit zpool replace "$3" "$9" "$5" --finalize > "$TERRACLI_TEST_REBUILD_STATE.lock" 2>&1 || status=$?
          [[ "$status" == 1 ]]
          /usr/bin/grep -Fq 'läuft bereits eine Pool-Operation' "$TERRACLI_TEST_REBUILD_STATE.lock"
        fi
        if [[ "$TERRACLI_TEST_MODE" == interrupted-replacing ]]; then
          printf 'replacing\n' > "$TERRACLI_TEST_REBUILD_STATE"
          exit 7
        fi
        printf 'rebuilt\n' > "$TERRACLI_TEST_REBUILD_STATE"
        if [[ "${TERRACLI_TEST_EDIT_CONFIG:-}" == yes ]]; then
          config="$TERRACLI_TEST_HOME/Library/Application Support/OpenZFS-FSKit/$3/pool.json"
          /usr/bin/sed 's/67108864/67112960/' "$config" > "$config.changed"
          /bin/cat "$config.changed" > "$config"
          /bin/rm "$config.changed"
        fi
        [[ "$TERRACLI_TEST_MODE" != interrupted ]] || exit 7
        ;;
      --confirm-destroy)
        [[ "$#" == 7 ]]
        case "$2:$TERRACLI_TEST_LAYOUT" in
          create:RAIDZ1|create-mirror:MIRROR|create-raidz1:RAIDZ1|create-raidz2:RAIDZ2|create-raidz3:RAIDZ3) ;;
          *) exit 79 ;;
        esac
        [[ "$TERRACLI_TEST_MODE" != failed-create ]] || exit 8
        if [[ "${TERRACLI_TEST_ACCESS_CREATE_OBSTRUCT:-}" == yes ]]; then
            /bin/mkdir -m 700 "$TERRACLI_TEST_HOME/Library/Application Support/OpenZFS-FSKit/$3"
            /bin/mkdir -m 700 "$TERRACLI_TEST_HOME/Library/Application Support/OpenZFS-FSKit/$3/pool.json"
        fi
        ;;
      --confirm-destroy-pool)
        [[ "$#" == 8 && "$2" == destroy ]]
        [[ "$TERRACLI_TEST_MODE" != failed-destroy ]] || exit 8
        ;;
      --confirm-rename)
        [[ "$#" == 9 && "$2" == rename && "$8" == "$TERRACLI_TEST_GUID" ]]
        journal="$TERRACLI_TEST_HOME/Library/Application Support/OpenZFS-FSKit/$3/rename-pending.json"
        [[ "$(/usr/bin/stat -f '%Lp' "$journal")" == 600 ]]
        [[ "$TERRACLI_TEST_MODE" != failed-rename ]] || exit 8
        printf '%s\t%s\n' "$3" "$9" >> "$TERRACLI_TEST_RENAME_STATE"
        [[ "$TERRACLI_TEST_MODE" != interrupted-rename ]] || exit 8
        printf 'Renamed %s to %s\n' "$3" "$9"
        ;;
    esac
    exit 0
    ;;
  *) printf '<%s>\n' "$@"; exit 0 ;;
esac
if [[ "$1" == status ]]; then
    case "$TERRACLI_TEST_MODE" in
      malformed) printf 'invalid\n'; exit 0 ;;
      failed) exit 7 ;;
    esac
    if [[ -f "$TERRACLI_TEST_RENAME_STATE" ]]; then
        while IFS=$'\t' read -r old new; do
            if [[ "$2" == "$old" ]]; then exit 7; fi
        done < "$TERRACLI_TEST_RENAME_STATE"
    fi
    if [[ "$2" == "${TERRACLI_TEST_UNRENAMED_TARGET:-}" ]]; then exit 7; fi
    health=$TERRACLI_TEST_HEALTH
    if [[ "$3" == - || "$4" == - || "$5" == - || "$6" == - ]]; then
        # A replacing tree needs the dedicated broker plan.
        [[ "$rebuild_state" != replacing ]] || exit 1
        health=DEGRADED
    else
        [[ "$rebuild_state" != replacing && "$rebuild_state" != nonblank ]] || exit 1
    fi
    reported_layout=${TERRACLI_TEST_REPORTED_LAYOUT:-$TERRACLI_TEST_LAYOUT}
    printf '%s guid=%s %s\n' "$2" "${TERRACLI_TEST_REPORTED_GUID:-$TERRACLI_TEST_GUID}" "$reported_layout"
    printf 'root  %s read=0 write=0 checksum=0\n' "$health"
    case "$rebuild_state" in
      rebuilt) printf 'scan scrub finished errors=0 processed=8192\n' ;;
      attached) printf 'scan resilver finished errors=0 processed=4096\n' ;;
    esac
    vdev=raidz
    if [[ "$TERRACLI_TEST_LAYOUT" == MIRROR ]]; then vdev=mirror; fi
    if [[ "$TERRACLI_TEST_MODE" == wrong-vdev ]]; then vdev=raidz; fi
    printf '  %s  %s read=0 write=0 checksum=0\n' "$vdev" "$health"
    printf '    ashift=12\n'
    slot=10
    for member in "$3" "$4" "$5" "$6"; do
        if [[ "$member" == . ]]; then continue; fi
        if [[ "$member" == - ]]; then
            printf '    disk - UNAVAIL read=0 write=0 checksum=0\n'
        else
            errors=0
            if [[ "$TERRACLI_TEST_MODE" == damaged-leaf && "$slot" == 10 ]]; then errors=1; fi
            printf '    disk /dev/rdisk%ds2 ONLINE read=%d write=0 checksum=0\n' "$slot" "$errors"
        fi
        slot=$((slot + 1))
    done
    if [[ -n "${TERRACLI_TEST_COMPRESSION:-}" ]]; then
        printf '%s\n' "$TERRACLI_TEST_COMPRESSION"
    fi
    printf 'dataset available_bytes=1024 used_bytes=513\n'
fi
STUB

for helper in "$cli_tools/zfs-fskit-files" "$pool_tools/zfs-fskit-pool" "$app/Contents/MacOS/ZFSFSKitActivator" \
    "$menu_tools/OpenZFSMenu"; do
    cat > "$helper" <<'STUB'
#!/bin/bash
case "${1-}" in
    live-status|live-scrub)
        [[ ${TERRACLI_TEST_LIVE:-} && ${3-} == "$TERRACLI_TEST_GUID" ]] || exit 1
        if [[ $1 == live-status ]]; then printf '%s\n' "$TERRACLI_TEST_LIVE"; fi
        exit 0 ;;
esac
printf '[%s]\n' "$0"
if [[ $# -gt 0 ]]; then printf '<%s>\n' "$@"; fi
STUB
    chmod +x "$helper"
done
chmod +x "$TERRACLI_TEST_DISKUTIL" "$TERRACLI_TEST_BROKER" "$TERRACLI_TEST_ACCESS_BROKER"

ln -s "$cli" "$fixture/wrapper"
for name in zfs-fskit zpool zfs zfs-fskit-disks zfs-fskit-pool zfs-fskit-files zfs-fskit-host; do
    ln -s "$fixture/wrapper" "$bin/$name"
done
export PATH="$bin:$PATH"

uuid1=AAAAAAAA-0000-0000-0000-000000000001
uuid2=AAAAAAAA-0000-0000-0000-000000000002
uuid3=AAAAAAAA-0000-0000-0000-000000000003
uuid4=AAAAAAAA-0000-0000-0000-000000000004
members=("$uuid1" "$uuid2" "$uuid3" "$uuid4")

inventory() {
    local first_size=$1 index uuid
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict><key>AllDisksAndPartitions</key><array>'
    index=10
    for uuid in "${members[@]}"; do
        printf '<dict><key>DeviceIdentifier</key><string>disk%d</string>\n' "$index"
        printf '<key>Content</key><string>GUID_partition_scheme</string><key>Partitions</key><array><dict>\n'
        printf '<key>DiskUUID</key><string>%s</string><key>Content</key><string>ZFS</string>\n' "$uuid"
        printf '<key>Size</key><integer>%s</integer></dict></array></dict>\n' "$first_size"
        first_size=134217728
        index=$((index + 1))
    done
    printf '</array></dict></plist>\n'
}
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
match() { /usr/bin/grep -Fq -- "$1" "$2" || fail "Expected '$1' in $2"; }
missing() { [[ ! -e "$1" && ! -L "$1" ]] || fail "Unexpected path $1"; }
out="$fixture/stdout"
err="$fixture/stderr"
rejected() {
    local code=$1
    shift
    local status=0
    "$@" > "$out" 2> "$err" || status=$?
    [[ "$status" == "$code" ]] || fail "Expected exit $code, got $status for $*. $(cat "$err")"
}

"$fixture/production" --help > "$out"
match 'zfs-fskit register' "$out"
match 'zfs-fskit register-config' "$out"
match 'zfs-fskit mount-instructions' "$out"
match 'zfs-fskit access check' "$out"
zpool --help > "$out"
match 'zpool scrub POOL' "$out"
match 'Kompressionsrate und Ersparnis des referenzierten Wurzel-Datasets' "$out"
zfs-fskit zpool list > "$out"
match 'Keine eingehängten oder registrierten' "$out"
missing "$base"
rejected 2 zpool create testpool
rejected 2 zfs snapshot testpool/child@snap
rejected 2 zpool status ../../escape
rejected 1 zpool status testpool
match 'nicht registriert' "$err"
rejected 1 zfs-fskit mount-instructions testpool
match 'nicht registriert' "$err"
missing "$TERRACLI_TEST_LOG"
TERRACLI_TEST_ACCESS_BROKER="$TERRACLI_TEST_HOME/absent" rejected 125 zfs-fskit access check
TERRACLI_TEST_ACCESS_DENY=check rejected 125 zfs-fskit mount testpool
match 'einmalige Einrichtung' "$err"
missing "$TERRACLI_TEST_LOG"
zfs-fskit access check < /dev/null > "$out"
[[ ! -s "$out" ]] || fail 'The access check must be silent'
zfs-fskit mount testpool < /dev/null > "$out"
match "[$menu_tools/OpenZFSMenu]" "$out"
match '<--action>' "$out"
match '<mount>' "$out"
match '<testpool>' "$out"
TERRACLI_TEST_ACCESS_BROKER="$TERRACLI_TEST_HOME/absent" zfs-fskit unmount testpool < /dev/null > "$out"
match "[$menu_tools/OpenZFSMenu]" "$out"
match '<unmount>' "$out"
match '<testpool>' "$out"
rejected 2 zfs-fskit mount ../invalid

zfs-fskit-files put testpool 'local source' 'literal $(touch unsafe)' '' > "$out"
match "[$cli_tools/zfs-fskit-files]" "$out"
match '<local source>' "$out"
match '<literal $(touch unsafe)>' "$out"
match '<>' "$out"
zfs-fskit files ls testpool > "$out"
match "[$cli_tools/zfs-fskit-files]" "$out"
zfs-fskit-pool '--literal arg' > "$out"
match "[$pool_tools/zfs-fskit-pool]" "$out"
match '<--literal arg>' "$out"
zfs-fskit-disks '--literal arg' > "$out"
match '<--literal arg>' "$out"
zfs-fskit-host mount 'zfs://localhost/testpool' ro > "$out"
match "[$app/Contents/MacOS/ZFSFSKitActivator]" "$out"
match '<zfs://localhost/testpool>' "$out"
match '<ro>' "$out"

mkdir -p "$TERRACLI_TEST_HOME/Applications"
ln -s "$app" "$TERRACLI_TEST_HOME/Applications/ZFSFSKit.app"
cp "$cli" "$fixture/standalone"
"$fixture/standalone" files ls testpool > "$out"
match "[$cli_tools/zfs-fskit-files]" "$out"

rejected 1 zfs-fskit register testpool "$uuid1" "$uuid1" "$uuid3" "$uuid4"
match 'Vier verschiedene GPT-Partitions-UUIDs' "$err"
missing "$base"
TERRACLI_TEST_MODE=malformed rejected 1 zfs-fskit register testpool "${members[@]}"
match 'gültige Pool-Identität' "$err"
missing "$base"
TERRACLI_TEST_MODE=failed rejected 7 zfs-fskit register testpool "${members[@]}"
missing "$base"
: > "$TERRACLI_TEST_LOG"
zfs-fskit register testpool aaaaaaaa-0000-0000-0000-000000000001 "$uuid2" "$uuid3" "$uuid4" > "$out"
match 'wurde lokal registriert' "$out"
[[ "$(/usr/bin/stat -f '%Lp' "$base" "$base/testpool" "$config")" == $'700\n700\n600' ]] || fail 'Private registration permissions'
match "$TERRACLI_TEST_GUID" "$config"
match "$uuid1" "$config"
match '67108864' "$config"
match '134217728' "$config"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Registration must be read-only'
zfs-fskit mount-instructions testpool > "$out"
match 'zfs-fskit mount testpool' "$out"
match 'zfs-fskit unmount testpool' "$out"
match "zfs-fskit serve-registered testpool $TERRACLI_TEST_GUID --read-only" "$out"
match 'zfs-fskit host mount zfs://localhost/testpool ro' "$out"
match 'Serving zfs://localhost/testpool' "$out"
match 'Ctrl-C' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Mount instructions must not run the broker'

rejected 1 zfs-fskit register testpool "${members[@]}"
match 'bereits registriert' "$err"
zpool status testpool > "$out"
match "testpool guid=$TERRACLI_TEST_GUID RAIDZ1" "$out"
match 'read=0 write=0 checksum=0' "$out"
match 'compression ratio=- saved_bytes=- saved_percent=-' "$out"
match "$(printf '%s\tstatus\ttestpool\t%s\t%s\t%s\t%s\t%s' --access "${members[@]}" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=status rejected 125 zpool scrub testpool
TERRACLI_TEST_ACCESS_BROKER="$TERRACLI_TEST_HOME/absent" rejected 125 zpool status testpool
ln -s "$TERRACLI_TEST_ACCESS_BROKER" "$TERRACLI_TEST_HOME/broker-link"
TERRACLI_TEST_ACCESS_BROKER="$TERRACLI_TEST_HOME/broker-link" rejected 125 zpool status testpool
: > "$TERRACLI_TEST_ACCESS_LOG"
write_pool_build "$access_tools" 2448
rejected 125 zfs-fskit access check
match 'Poolzugriff aktualisieren' "$err"
rejected 125 zfs-fskit mount testpool
rejected 125 zpool status testpool
rejected 125 zpool scrub testpool
[[ ! -s "$TERRACLI_TEST_ACCESS_LOG" ]] || fail 'A mismatched pool service must not run the protected broker'
zfs-fskit unmount testpool < /dev/null > "$out"
match '<unmount>' "$out"
write_pool_build "$access_tools" 2449
TERRACLI_TEST_HEALTH=DEGRADED zpool list > "$out"
match $'testpool\t'"$TERRACLI_TEST_GUID"$'\tDEGRADED\t-\t-\t-' "$out"
zfs list testpool > "$out"
match $'testpool\t513\t1024\t-\t-\t-\t-\t-\t-' "$out"

: > "$TERRACLI_TEST_LOG"
compression_row='compression uncompressed_bytes=10000 compressed_bytes=5050'
TERRACLI_TEST_COMPRESSION="$compression_row" zpool status testpool > "$out"
match 'dataset available_bytes=1024 used_bytes=513' "$out"
match 'compression ratio=1.98x saved_bytes=4950 saved_percent=49.50%' "$out"
TERRACLI_TEST_COMPRESSION="$compression_row" zpool list testpool > "$out"
match $'NAME\tGUID\tHEALTH\tCOMPRESSRATIO\tSAVED_BYTES\tSAVED_PERCENT' "$out"
match $'testpool\t'"$TERRACLI_TEST_GUID"$'\tONLINE\t1.98x\t4950\t49.50%' "$out"
LC_ALL=de_DE.UTF-8 TERRACLI_TEST_COMPRESSION="$compression_row" zfs list testpool > "$out"
match $'NAME\tUSED_BYTES\tAVAIL_BYTES\tMOUNTPOINT\tCOMPRESSRATIO\tSAVED_BYTES\tSAVED_PERCENT\tUNCOMPRESSED_BYTES\tCOMPRESSED_BYTES' "$out"
match $'testpool\t513\t1024\t-\t1.98x\t4950\t49.50%\t10000\t5050' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nstatus\nstatus' ]] || fail 'Compression reports must only read status once'

TERRACLI_TEST_COMPRESSION='compression uncompressed_bytes=0 compressed_bytes=0' zfs list testpool > "$out"
match $'testpool\t513\t1024\t-\t1.00x\t0\t0.00%\t0\t0' "$out"
for invalid_compression in \
    'compression uncompressed_bytes=18446744073709551616 compressed_bytes=2' \
    'compression uncompressed_bytes=1 compressed_bytes=2' \
    'compression uncompressed_bytes=1 compressed_bytes=0' \
    "$compression_row"$'\n' "$compression_row"$'\n'"$compression_row"; do
    TERRACLI_TEST_COMPRESSION="$invalid_compression" zfs list testpool > "$out"
    match $'testpool\t513\t1024\t-\t-\t-\t-\t-\t-' "$out"
done

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_GUID=3 TERRACLI_TEST_COMPRESSION="$compression_row" rejected 1 zpool scrub testpool
match 'GUID stimmt nicht' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Wrong GUID must prevent scrub'
: > "$TERRACLI_TEST_LOG"
inventory 67112960 > "$TERRACLI_TEST_INVENTORY"
rejected 1 zfs snapshot testpool@nightly
match 'GPT-Partitionsgrößen stimmen nicht' "$err"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Wrong sizes must prevent all broker operations'
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
zpool scrub testpool > "$out"
match 'Scrub für testpool abgeschlossen' "$out"
zfs snapshot 'testpool@nightly 12:00' > "$out"
match 'Snapshot testpool@nightly 12:00 erstellt' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nscrub-checked\nstatus\nsnapshot-checked' ]] || fail 'Writes require a preceding status and a checked import'
match "$(printf 'scrub-checked\ttestpool\t%s\t%s\t%s\t%s\t%s' "$uuid1" "$uuid2" "$uuid3" "$uuid4" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
match "$(printf 'snapshot-checked\ttestpool\t%s\t%s\t%s\t%s\tnightly 12:00\t%s' "$uuid1" "$uuid2" "$uuid3" "$uuid4" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_WRITE_GUID=3 rejected 77 zpool scrub testpool
TERRACLI_TEST_WRITE_GUID=3 rejected 77 zfs snapshot testpool@nightly
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nscrub-checked\nstatus\nsnapshot-checked' ]] || fail 'A changed GUID must stop each write operation'

: > "$TERRACLI_TEST_LOG"
export TERRACLI_TEST_MOUNTS='[{"source":"zfs://localhost/testpool","type":"zfs","path":"/Volumes/FSKit test","flags":0,"extendedFlags":2,"blockSize":4096,"blocks":200,"freeBlocks":60,"availableBlocks":50},{"source":"otherpool","type":"zfs","path":"/Volumes/Other","flags":0,"extendedFlags":2,"blockSize":4096,"blocks":18446744073709551615,"freeBlocks":60,"availableBlocks":50},{"source":"zfs://localhost/fakepool","type":"zfs","path":"/Volumes/Fake","flags":0,"extendedFlags":0},{"source":"zfs://localhost/rootpool","type":"zfs","path":"/","flags":16384,"extendedFlags":2}]'
zpool status testpool > "$out"
match '/Volumes/FSKit test' "$out"
match 'Gesundheit wurde nicht geprüft' "$out"
match 'compression ratio=- saved_bytes=- saved_percent=-' "$out"
zpool list > "$out"
match $'testpool\t-\tNICHT GEPRÜFT (FSKit)\t-\t-\t-' "$out"
match $'otherpool\t-\tNICHT GEPRÜFT (FSKit)\t-\t-\t-' "$out"
if grep -Eq 'ONLINE|fakepool|rootpool' "$out"; then fail 'Invalid or fabricated active health'; fi
zfs list testpool > "$out"
match $'testpool\t573440\t204800\t/Volumes/FSKit test\t-\t-\t-\t-\t-' "$out"
zfs list otherpool > "$out"
match $'otherpool\t-\t-\t/Volumes/Other\t-\t-\t-\t-\t-' "$out"
tagged_mounts='[{"source":"zfs://localhost/testpool?mount=EB8B2415-849B-4D47-91BD-0634F1F28C39","type":"zfs","path":"/Volumes/FSKit test","flags":0,"extendedFlags":2,"blockSize":4096,"blocks":200,"freeBlocks":60,"availableBlocks":50}]'
TERRACLI_TEST_MOUNTS="$tagged_mounts" zfs list testpool > "$out"
match $'testpool\t573440\t204800\t/Volumes/FSKit test\t-\t-\t-\t-\t-' "$out"

menu="$base/.menu"
activity="$menu/testpool.json"
mkdir -m 700 "$menu"
write_activity() {
    (umask 077; python3 - "${1:-$TERRACLI_TEST_GUID}" "${2:-0}" "${3:-$$}" "${4:-mount}" "${5:-ONLINE}" > "$activity" <<'PY'
import json
import sys
import time

guid, age, pid, operation, state = sys.argv[1:]
json.dump(dict(guid=guid, operation=operation, pid=int(pid), state=state,
               timestamp=time.time() - 978307200 - int(age),
               compression=dict(uncompressedBytes=10000, compressedBytes=5050)), sys.stdout)
PY
    )
}
missing_live_compression() {
    zfs list testpool > "$out"
    match $'testpool\t573440\t204800\t/Volumes/FSKit test\t-\t-\t-\t-\t-' "$out"
}

write_activity
zpool status testpool > "$out"
match 'Gesundheit wurde nicht geprüft' "$out"
match 'compression ratio=1.98x saved_bytes=4950 saved_percent=49.50%' "$out"
zpool list testpool > "$out"
match $'testpool\t-\tNICHT GEPRÜFT (FSKit)\t1.98x\t4950\t49.50%' "$out"
zfs list testpool > "$out"
match $'testpool\t573440\t204800\t/Volumes/FSKit test\t1.98x\t4950\t49.50%\t10000\t5050' "$out"

readonly_mounts='[{"source":"zfs://localhost/testpool","type":"zfs","path":"/Volumes/FSKit test","flags":1,"extendedFlags":2,"blockSize":4096,"blocks":200,"freeBlocks":60,"availableBlocks":50}]'
duplicate_mounts='[{"source":"zfs://localhost/testpool","type":"zfs","path":"/Volumes/FSKit test","flags":0,"extendedFlags":2,"blockSize":4096,"blocks":200,"freeBlocks":60,"availableBlocks":50},{"source":"testpool","type":"zfs","path":"/Volumes/FSKit duplicate","flags":0,"extendedFlags":2}]'
for mounts_without_live_stats in "$readonly_mounts" "$duplicate_mounts"; do
    TERRACLI_TEST_MOUNTS="$mounts_without_live_stats" zpool status testpool > "$out"
    match 'compression ratio=- saved_bytes=- saved_percent=-' "$out"
    TERRACLI_TEST_MOUNTS="$mounts_without_live_stats" zpool list testpool > "$out"
    match $'testpool\t-\tNICHT GEPRÜFT (FSKit)\t-\t-\t-' "$out"
    TERRACLI_TEST_MOUNTS="$mounts_without_live_stats" missing_live_compression
done
TERRACLI_TEST_MOUNTS="$duplicate_mounts" zfs list testpool > "$out"
match $'testpool\t-\t-\t/Volumes/FSKit duplicate\t-\t-\t-\t-\t-' "$out"

cp "$activity" "$menu/otherpool.json"
zfs list otherpool > "$out"
match $'otherpool\t-\t-\t/Volumes/Other\t-\t-\t-\t-\t-' "$out"

write_activity 3
missing_live_compression
write_activity "$TERRACLI_TEST_GUID" 180
missing_live_compression
write_activity "$TERRACLI_TEST_GUID" -180
missing_live_compression
write_activity "$TERRACLI_TEST_GUID" 0 1
missing_live_compression
write_activity "$TERRACLI_TEST_GUID" 0 "$$" scrub
missing_live_compression
write_activity "$TERRACLI_TEST_GUID" 0 "$$" mount finished
missing_live_compression

write_activity
chmod 644 "$config"
missing_live_compression
chmod 600 "$config"
chmod 644 "$activity"
missing_live_compression
chmod 600 "$activity"
ln "$activity" "$fixture/activity-link.json"
missing_live_compression
rm "$fixture/activity-link.json"
mv "$activity" "$fixture/activity.json"
ln -s "$fixture/activity.json" "$activity"
missing_live_compression
rm "$activity"
mv "$fixture/activity.json" "$activity"
mv "$menu" "$fixture/real-menu"
ln -s "$fixture/real-menu" "$menu"
missing_live_compression
rm "$menu"
mv "$fixture/real-menu" "$menu"

rejected 1 zpool scrub testpool
export TERRACLI_TEST_LIVE
TERRACLI_TEST_LIVE=$(python3 - <<'LIVE'
import json, os
print(json.dumps(dict(guid=os.environ["TERRACLI_TEST_GUID"],healthy=False,scan="scrub",
    state="running",examined=123,total=456,errors=0,
    members=[dict(slot=i,guid=str(i+100),state="ONLINE",read=0,write=0,checksum=int(i==3))
             for i in range(1,5)])))
LIVE
)
zpool status testpool > "$out"
match "$uuid3  ONLINE  read=0 write=0 checksum=1" "$out"
match 'scan scrub running examined=123 total=456 errors=0' "$out"
zpool list testpool > "$out"
match $'\tALERT\t' "$out"
zpool scrub testpool > "$out"
match 'Online-Scrub für testpool angefordert' "$out"
TERRACLI_TEST_MOUNTS="$readonly_mounts" rejected 1 zpool scrub testpool
TERRACLI_TEST_MOUNTS="$duplicate_mounts" rejected 1 zpool scrub testpool
unset TERRACLI_TEST_LIVE
rejected 1 zfs snapshot testpool@blocked
rejected 1 zfs-fskit register otherpool "${members[@]}"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Active mounts must not call broker'
export TERRACLI_TEST_MOUNTS='[]'

mv "$config" "$fixture/original.json"
ln -s "$fixture/original.json" "$config"
rejected 1 zpool status testpool
rejected 1 zfs-fskit register testpool "${members[@]}"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Config symlink must prevent broker calls'
rm "$config"
mv "$fixture/original.json" "$config"
chmod 644 "$config"
rejected 1 zpool status testpool
match 'Unsichere Eigentumsrechte' "$err"
chmod 600 "$config"
/bin/chmod +a 'everyone allow write' "$config"
rejected 1 zpool status testpool
match 'erweiterte ACL' "$err"
/bin/chmod -N "$config"
ln "$config" "$fixture/hard-link.json"
rejected 1 zpool status testpool
match 'Unsichere Eigentumsrechte' "$err"
rm "$fixture/hard-link.json"

mv "$base/testpool" "$fixture/real-testpool"
ln -s "$fixture/real-testpool" "$base/testpool"
rejected 1 zpool status testpool
rejected 1 zfs-fskit register testpool "${members[@]}"
rm "$base/testpool"
mv "$fixture/real-testpool" "$base/testpool"
mv "$base" "$fixture/real-base"
ln -s "$fixture/real-base" "$base"
rejected 1 zfs-fskit register unexpected "${members[@]}"
missing "$fixture/real-base/unexpected"
rm "$base"
mv "$fixture/real-base" "$base"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Unsafe paths must prevent broker calls'

zfs-fskit register racing "${members[@]}" > "$fixture/race1.out" 2> "$fixture/race1.err" &
first=$!
zfs-fskit register racing "${members[@]}" > "$fixture/race2.out" 2> "$fixture/race2.err" &
second=$!
first_status=0
second_status=0
wait "$first" || first_status=$?
wait "$second" || second_status=$?
[[ $((first_status + second_status)) == 1 ]] || fail 'Concurrent registration must have exactly one winner'
zpool status racing > "$out"
match "racing guid=$TERRACLI_TEST_GUID RAIDZ1" "$out"
[[ -z "$(find "$base/racing" -name '.pool-*' -print)" ]] || fail 'Concurrent registration must clean temporary files'

: > "$TERRACLI_TEST_LOG"
mkdir "$fixture/Private transfer"
input="$fixture/Private transfer/pool.json"
/usr/bin/sed 's/"testpool"/"imported"/' "$config" > "$input"
chmod 644 "$input"
input_bytes=$(wc -c < "$input")
printf '%*s' "$((16384 - input_bytes))" '' >> "$input"
cp "$input" "$fixture/source-copy.json"
rejected 2 zfs-fskit register-config

ln -s "$input" "$fixture/symlink.json"
rejected 1 zfs-fskit register-config "$fixture/symlink.json"
ln -s "$fixture/Private transfer" "$fixture/symlink-directory"
rejected 1 zfs-fskit register-config "$fixture/symlink-directory/pool.json"
ln "$input" "$fixture/other-link.json"
rejected 1 zfs-fskit register-config "$input"
rm "$fixture/other-link.json"
mkfifo "$fixture/fifo"
rejected 1 zfs-fskit register-config "$fixture/fifo"
chmod 666 "$input"
rejected 1 zfs-fskit register-config "$input"
chmod 644 "$input"
/bin/chmod +a 'everyone allow write' "$input"
rejected 1 zfs-fskit register-config "$input"
/bin/chmod -N "$input"
printf ' ' >> "$input"
rejected 1 zfs-fskit register-config "$input"
match '16384 Byte' "$err"
cp "$fixture/source-copy.json" "$input"

/usr/bin/sed 's/"testpool"/"..\/invalid"/' "$config" > "$fixture/invalid.json"
rejected 1 zfs-fskit register-config "$fixture/invalid.json"
/usr/bin/sed "s/$uuid1/$uuid2/" "$config" > "$fixture/invalid.json"
rejected 1 zfs-fskit register-config "$fixture/invalid.json"
match 'Vier verschiedene GPT-Partitions-UUIDs' "$err"
/usr/bin/sed "s/\"$uuid4\"/\"$uuid4\", \"invalid\"/; s/\"testpool\"/\"imported\"/" "$config" > "$fixture/invalid.json"
rejected 1 zfs-fskit register-config "$fixture/invalid.json"
match 'Vier verschiedene GPT-Partitions-UUIDs' "$err"
/usr/bin/sed 's/67108864/67112960/; s/"testpool"/"imported"/' "$config" > "$fixture/invalid.json"
rejected 1 zfs-fskit register-config "$fixture/invalid.json"
match 'Partitionsgrößen stimmen nicht' "$err"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Unsafe or unmatched inputs must not call broker'

TERRACLI_TEST_GUID=3 rejected 1 zfs-fskit register-config "$input"
match 'GUID stimmt nicht' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'GUID mismatch calls only read-only status'
missing "$base/imported"
: > "$TERRACLI_TEST_LOG"
zfs-fskit register-config "$input" > "$out"
match 'imported wurde lokal registriert' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Import must be read-only'
[[ "$(/usr/bin/stat -f '%Lp' "$base/imported" "$base/imported/pool.json")" == $'700\n600' ]] || fail 'Import must create private registration'
cmp "$input" "$fixture/source-copy.json"
cp "$base/imported/pool.json" "$fixture/registered-copy.json"
rejected 1 zfs-fskit register-config "$input"
match 'bereits registriert' "$err"
cmp "$base/imported/pool.json" "$fixture/registered-copy.json"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'An existing registration must prevent broker calls'

printf '{"pool":"inert","members":["%s","%s","%s","%s"],"sizes":[67108864,134217728,134217728,134217728],"guid":"%s","command":"touch marker","socket":"/untrusted"}\n' \
    "$uuid1" "$uuid2" "$uuid3" "$uuid4" "$TERRACLI_TEST_GUID" > "$fixture/extra-fields.json"
zfs-fskit register-config "$fixture/extra-fields.json" > "$out"
if /usr/bin/grep -Eq 'command|socket|untrusted' "$base/inert/pool.json"; then fail 'Foreign fields must not be stored'; fi
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nstatus' ]] || fail 'Foreign fields must not be used by broker'

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_MODE=failed zfs-fskit inspect testpool > "$out"
match '"pool":"testpool"' "$out"
match '"guid":"'"$TERRACLI_TEST_GUID"'"' "$out"
match '"sizes":[67108864,134217728,134217728,134217728]' "$out"
match '"members":["'"$uuid1"'","'"$uuid2"'","'"$uuid3"'","'"$uuid4"'"]' "$out"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'inspect must use local registration only'

new=AAAAAAAA-0000-0000-0000-000000000005
newer=AAAAAAAA-0000-0000-0000-000000000006
pending="$base/testpool/replace-pending.json"
cp "$config" "$fixture/original-registration.json"
replace=(zfs-fskit zpool replace testpool "$uuid2" "$new")
rejected 2 zpool replace testpool "$uuid2" "$uuid2"
rejected 2 "${replace[@]}" --unrecognized
rejected 1 "${replace[@]}" --finalize
match 'keine passende Wiederanlaufdatei' "$err"
rejected 1 "${replace[@]}"
match 'ist noch verbunden' "$err"
missing "$pending"
members=("$new" "$uuid1" "$uuid3" "$uuid4")
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
rejected 1 "${replace[@]}"
match 'Ersatzpartition ist zu klein' "$err"
members=("$uuid1" "$new" "$uuid3" "$uuid4")
inventory 67112960 > "$TERRACLI_TEST_INVENTORY"
rejected 1 "${replace[@]}"
match 'Partitionsgrößen der verbliebenen Mitglieder' "$err"
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
TERRACLI_TEST_MOUNTS='[{"source":"zfs://localhost/testpool","type":"zfs","path":"/Volumes/FSKit test","flags":0,"extendedFlags":2}]' rejected 1 "${replace[@]}"
match 'ist über FSKit eingehängt' "$err"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Unsafe replace must not call broker'

TERRACLI_TEST_GUID=3 rejected 1 "${replace[@]}"
match 'GUID stimmt nicht' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Wrong GUID must prevent rebuild plan'
: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_MODE=damaged-leaf rejected 1 "${replace[@]}" --confirm-replace
match 'Alle verbliebenen Mitglieder müssen ONLINE und fehlerfrei sein' "$err"
missing "$pending"
: > "$TERRACLI_TEST_LOG"

"${replace[@]}" > "$out"
match 'Austauschplan für testpool geprüft (Slot 2, mindestens 134217728 Byte)' "$out"
cmp "$fixture/original-registration.json" "$config"
missing "$pending"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild' ]] || fail 'Plan must only read and never create a journal'
match "$(printf 'status\ttestpool\t%s\t-\t%s\t%s\t' "$uuid1" "$uuid3" "$uuid4")" "$TERRACLI_TEST_LOG"
match "$(printf 'plan-rebuild\ttestpool\t%s\t%s\t%s\t%s\t2\t%s\t%s\t134217728' "$uuid1" "$new" "$uuid3" "$uuid4" "$uuid2" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"

: > "$TERRACLI_TEST_LOG"
printf 'replacing\n' > "$TERRACLI_TEST_REBUILD_STATE"
rejected 1 "${replace[@]}" --confirm-replace
missing "$pending"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'First replacement must inspect the survivors even in a replacing tree'

printf 'nonblank\n' > "$TERRACLI_TEST_REBUILD_STATE"
rejected 9 "${replace[@]}" --confirm-replace
missing "$pending"
rm "$TERRACLI_TEST_REBUILD_STATE"
: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_MODE=interrupted-replacing TERRACLI_TEST_CHECK_LOCK=yes rejected 7 "${replace[@]}" --confirm-replace
match 'Wiederanlaufdatei bleibt erhalten' "$err"
match "$new" "$pending"
cmp "$fixture/original-registration.json" "$config"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild\n--confirm-replace' ]] || fail 'Interrupted rebuild must keep old registration'
match "$(printf '%s\trebuild\ttestpool\t%s\t%s\t%s\t%s\t2\t%s\t%s\t134217728' --confirm-replace "$uuid1" "$new" "$uuid3" "$uuid4" "$uuid2" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
cp "$pending" "$fixture/original-replacement-journal.json"

: > "$TERRACLI_TEST_LOG"
rejected 1 zfs-fskit zpool replace testpool "$uuid2" "$newer" --confirm-replace
match 'anderer offener Laufwerkstausch' "$err"
/usr/bin/sed "s/$TERRACLI_TEST_GUID/3/" "$fixture/original-registration.json" > "$config"
rejected 1 "${replace[@]}" --confirm-replace
match 'Gerätebelegung stimmt nicht' "$err"
cat "$fixture/original-registration.json" > "$config"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Mismatched replacement journals must prevent broker calls'
cmp "$fixture/original-replacement-journal.json" "$pending"

: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=status rejected 125 "${replace[@]}" --confirm-replace
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'Denied Terminal status must stop replacement'
cmp "$fixture/original-replacement-journal.json" "$pending"

"${replace[@]}" > "$out"
match 'um den Wiederaufbau fortzusetzen' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild' ]] || fail 'Matching replacement preview must use the full broker plan without writing'
match "$(printf 'plan-rebuild\ttestpool\t%s\t%s\t%s\t%s\t2\t%s\t%s\t134217728' "$uuid1" "$new" "$uuid3" "$uuid4" "$uuid2" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
cmp "$fixture/original-replacement-journal.json" "$pending"
cmp "$fixture/original-registration.json" "$config"

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_EDIT_REPLACEMENT_JOURNAL=yes rejected 1 "${replace[@]}" --confirm-replace
match 'Wiederanlaufdatei von testpool wurde geändert' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild' ]] || fail 'Journal changes during planning must prevent write confirmation'
cat "$fixture/original-replacement-journal.json" > "$pending"

: > "$TERRACLI_TEST_LOG"
printf 'nonblank\n' > "$TERRACLI_TEST_REBUILD_STATE"
rejected 9 "${replace[@]}" --confirm-replace
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild' ]] || fail 'A rejected replacement plan must prevent writes'
printf 'replacing\n' > "$TERRACLI_TEST_REBUILD_STATE"
: > "$TERRACLI_TEST_LOG"
rejected 1 "${replace[@]}" --finalize
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Finalization of a partial resilver must only read status'
cmp "$fixture/original-registration.json" "$config"
cmp "$fixture/original-replacement-journal.json" "$pending"

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_MODE=interrupted rejected 7 "${replace[@]}" --confirm-replace
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild\n--confirm-replace' ]] || fail 'Confirmed retry must run only after the broker accepts the full plan'
cmp "$fixture/original-registration.json" "$config"
cmp "$fixture/original-replacement-journal.json" "$pending"
: > "$TERRACLI_TEST_LOG"
"${replace[@]}" --finalize > "$out"
match 'lokale Registrierung aktualisiert' "$out"
match "$new" "$config"
missing "$pending"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Finalization must not write to disks'
cp "$config" "$fixture/first-replacement.json"

rm "$TERRACLI_TEST_REBUILD_STATE"
members=("$uuid1" "$newer" "$uuid3" "$uuid4")
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
replace=(zfs-fskit zpool replace testpool "$new" "$newer")
TERRACLI_TEST_EDIT_CONFIG=yes rejected 1 "${replace[@]}" --confirm-replace
match 'Registrierung von testpool wurde während' "$err"
match '67112960' "$config"
match "$newer" "$pending"
rejected 1 "${replace[@]}" --finalize
match 'keine passende Wiederanlaufdatei' "$err"
cat "$fixture/first-replacement.json" > "$config"
cp "$pending" "$fixture/second-replacement-journal.json"
printf 'replacing\n' > "$TERRACLI_TEST_REBUILD_STATE"
: > "$TERRACLI_TEST_LOG"
"${replace[@]}" --confirm-replace > "$out"
match 'lokale Registrierung aktualisiert' "$out"
match "$newer" "$config"
missing "$pending"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild\n--confirm-replace\nstatus' ]] || fail 'Confirmed rebuild retry must end with read-only verification'

# Model an independent interruption after resilver and before the final scrub.
cat "$fixture/first-replacement.json" > "$config"
cp -p "$fixture/second-replacement-journal.json" "$pending"
printf 'attached\n' > "$TERRACLI_TEST_REBUILD_STATE"
: > "$TERRACLI_TEST_LOG"
"${replace[@]}" > "$out"
match 'Der abschließende Scrub steht aus' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Scrub preview must only read the complete target status'
match "$(printf 'status\ttestpool\t%s\t%s\t%s\t%s\t' "$uuid1" "$newer" "$uuid3" "$uuid4")" "$TERRACLI_TEST_LOG"
cmp "$fixture/first-replacement.json" "$config"
cmp "$fixture/second-replacement-journal.json" "$pending"

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_GUID=3 rejected 1 "${replace[@]}" --confirm-replace
match 'GUID stimmt nicht' "$err"
TERRACLI_TEST_REPORTED_LAYOUT=MIRROR rejected 1 "${replace[@]}" --confirm-replace
match 'Layout stimmt nicht' "$err"
TERRACLI_TEST_MODE=damaged-leaf rejected 1 "${replace[@]}" --confirm-replace
match 'vollständig ONLINE und ohne Gerätefehler' "$err"
rejected 1 "${replace[@]}" --finalize
match 'fehlerfreier Scrub' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nstatus\nstatus\nstatus' ]] || fail 'Bad identity, health or incomplete finalization must only read status'
cmp "$fixture/first-replacement.json" "$config"
cmp "$fixture/second-replacement-journal.json" "$pending"

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_WRITE_GUID=3 rejected 77 "${replace[@]}" --confirm-replace
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nscrub-checked' ]] || fail 'Checked scrub must reject changed identity before finalization'
cmp "$fixture/first-replacement.json" "$config"
cmp "$fixture/second-replacement-journal.json" "$pending"

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_SCRUB_INCOMPLETE=yes rejected 1 "${replace[@]}" --confirm-replace
match 'fehlerfreier Scrub' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nscrub-checked\nstatus' ]] || fail 'Scrub confirmation must verify successful completion before registration'
cmp "$fixture/first-replacement.json" "$config"
cmp "$fixture/second-replacement-journal.json" "$pending"

: > "$TERRACLI_TEST_LOG"
"${replace[@]}" --confirm-replace > "$out"
match 'lokale Registrierung aktualisiert' "$out"
match "$newer" "$config"
missing "$pending"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nscrub-checked\nstatus' ]] || fail 'Confirmed scrub retry must only scrub and verify'
match "$(printf 'scrub-checked\ttestpool\t%s\t%s\t%s\t%s\t%s' "$uuid1" "$newer" "$uuid3" "$uuid4" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"

: > "$TERRACLI_TEST_LOG"
rejected 2 zpool create createpool "${members[@]}"
rejected 1 zpool create createpool "${members[@]}" --confirm-create
match 'gehört bereits zu' "$err"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Unconfirmed create and claimed members must not reach broker'

members=(BBBBBBBB-0000-0000-0000-000000000001 BBBBBBBB-0000-0000-0000-000000000002
         BBBBBBBB-0000-0000-0000-000000000003 BBBBBBBB-0000-0000-0000-000000000004)
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
TERRACLI_TEST_MODE=failed-create rejected 8 zpool create createpool "${members[@]}" --confirm-create
created_config="$base/createpool/pool.json"
missing "$created_config"
: > "$TERRACLI_TEST_LOG"
zpool create createpool "${members[@]}" --confirm-create > "$out"
match 'wurde angelegt und lokal registriert' "$out"
match '"pool" : "createpool"' "$created_config"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'--confirm-destroy\nstatus' ]] || fail 'Create must verify status before registration'
match "$(printf '%s\tcreate\tcreatepool\t%s\t%s\t%s\t%s' --confirm-destroy "${members[@]}")" "$TERRACLI_TEST_LOG"

printf 'starter\n' > "$base/createpool/start.command"
: > "$TERRACLI_TEST_LOG"
rejected 2 zpool destroy createpool
rejected 1 zpool destroy createpool --confirm-destroy-pool 891
match 'bestätigte Pool-GUID stimmt nicht' "$err"
TERRACLI_TEST_MOUNTS='[{"source":"zfs://localhost/createpool","type":"zfs","path":"/Volumes/FSKit test","flags":0,"extendedFlags":2}]' \
    rejected 1 zpool destroy createpool --confirm-destroy-pool "$TERRACLI_TEST_GUID"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Unsafe destroy must not reach broker'
TERRACLI_TEST_MODE=damaged-leaf TERRACLI_TEST_COMPRESSION="$compression_row" \
    rejected 1 zpool destroy createpool --confirm-destroy-pool "$TERRACLI_TEST_GUID"
match 'ONLINE ohne Gerätefehler' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Destroy must reject one unhealthy leaf'
TERRACLI_TEST_MODE=failed-destroy rejected 8 zpool destroy createpool --confirm-destroy-pool "$TERRACLI_TEST_GUID"
cp "$created_config" "$fixture/before-destroy.json"
: > "$TERRACLI_TEST_LOG"
zpool destroy createpool --confirm-destroy-pool "$TERRACLI_TEST_GUID" > "$out"
match 'wurde gelöscht und die lokale Registrierung archiviert' "$out"
match "$(printf '%s\tdestroy\tcreatepool\t%s\t%s\t%s\t%s\t%s' --confirm-destroy-pool "${members[@]}" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
missing "$created_config"
cmp "$fixture/before-destroy.json" "$base/createpool"/pool.destroyed-*.json
match 'starter' "$base/createpool/start.command"
rejected 1 zfs-fskit inspect createpool
touch "$base/ordinary.txt"
mkdir "$base/unregistered"
zpool list > "$out"
if /usr/bin/grep -Eq 'createpool|ordinary.txt|unregistered' "$out"; then fail 'Only active registrations must be listed'; fi

rm "$TERRACLI_TEST_REBUILD_STATE"
first=${members[0]}
second=${members[1]}
third=${members[2]}
fourth=${members[3]}
fifth=BBBBBBBB-0000-0000-0000-000000000005
: > "$TERRACLI_TEST_LOG"
rejected 2 zpool create invalid "$first" "$second" --confirm-create
rejected 2 zpool create invalid mirror "$first" --confirm-create
rejected 2 zpool create invalid mirror "$first" "$second" "$third" "$fourth" "$fifth" --confirm-create
rejected 2 zpool create invalid raidz "$first" "$second" "$third" "$fourth" --confirm-create
rejected 2 zpool create invalid raidz1 "$first" --confirm-create
rejected 2 zpool create invalid raidz2 "$first" "$second" --confirm-create
rejected 2 zpool create invalid raidz3 "$first" "$second" "$third" --confirm-create
rejected 2 zpool create invalid mirror "$first" "$second"
rejected 2 zpool create ../../escape mirror "$first" "$second" --confirm-create
rejected 1 zpool create invalid mirror "$first" "$first" --confirm-create
rejected 1 zpool create invalid mirror "$first" . --confirm-create
rejected 1 zpool create invalid mirror "$first" - --confirm-create
rejected 1 zpool create invalid mirror "$first" "$fifth" --confirm-create
rejected 2 zfs-fskit register invalid raidz3 "$first" "$second"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Invalid layout, members, or confirmation must prevent broker calls'

while read -r layout header count; do
    export TERRACLI_TEST_LAYOUT="$header"
    pool="${layout}${count}test"
    actual=("${members[@]:0:$count}")
    slots=("${actual[@]}")
    while [[ "${#slots[@]}" -lt 4 ]]; do slots+=(.); done
    : > "$TERRACLI_TEST_LOG"
    zfs-fskit zpool create "$pool" "$layout" "${actual[@]}" --confirm-create > "$out"
    match 'wurde angelegt und lokal registriert' "$out"
    [[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'--confirm-destroy\nstatus' ]] || fail "Create and status for $pool"
    match "$(printf '%s\tcreate-%s\t%s\t%s\t%s\t%s\t%s' --confirm-destroy "$layout" "$pool" "${slots[@]}")" "$TERRACLI_TEST_LOG"
    match "$(printf 'status\t%s\t%s\t%s\t%s\t%s\t' "$pool" "${slots[@]}")" "$TERRACLI_TEST_LOG"
    zfs-fskit inspect "$pool" > "$out"
    python3 -B - "$out" "$pool" "$header" "$TERRACLI_TEST_GUID" "${actual[@]}" <<'PYTHON'
import json
import sys

record_file, pool, layout, guid, *members = sys.argv[1:]
with open(record_file) as file:
    assert json.load(file) == dict(pool=pool, layout=layout, guid=guid, members=members,
                                   sizes=[67108864] + [134217728] * (len(members) - 1))
PYTHON
    zpool status "$pool" > "$out"
    match "$pool guid=$TERRACLI_TEST_GUID $header" "$out"
    zfs-fskit mount-instructions "$pool" > "$out"
    match "zfs-fskit serve-registered $pool $TERRACLI_TEST_GUID --read-only" "$out"
    zpool destroy "$pool" --confirm-destroy-pool "$TERRACLI_TEST_GUID" > "$out"
    match "$(printf '%s\tdestroy\t%s\t%s\t%s\t%s\t%s\t%s' --confirm-destroy-pool "$pool" "${slots[@]}" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
    missing "$base/$pool/pool.json"
done <<'LAYOUTS'
mirror MIRROR 2
mirror MIRROR 3
mirror MIRROR 4
raidz1 RAIDZ1 2
raidz1 RAIDZ1 3
raidz1 RAIDZ1 4
raidz2 RAIDZ2 3
raidz2 RAIDZ2 4
raidz3 RAIDZ3 4
LAYOUTS

export TERRACLI_TEST_LAYOUT=MIRROR
TERRACLI_TEST_REPORTED_LAYOUT=RAIDZ1 rejected 126 zpool create wronglayout mirror "$first" "$second" --confirm-create
match 'gelesene Layout stimmt nicht' "$err"
missing "$base/wronglayout/pool.json"
TERRACLI_TEST_MODE=wrong-vdev rejected 126 zpool create wrongvdev mirror "$first" "$second" --confirm-create
match '2 gesunden Mitgliedern' "$err"
missing "$base/wrongvdev/pool.json"

: > "$TERRACLI_TEST_LOG"
rejected 1 zfs-fskit register legacymismatch "${members[@]}"
match 'gelesene Layout stimmt nicht' "$err"
missing "$base/legacymismatch/pool.json"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Registration must only read status'

zfs-fskit register mirrorpair mirror "$first" "$second" > "$out"
match 'mirrorpair wurde lokal registriert' "$out"
transfer="$fixture/transfer-layout.json"
zfs-fskit inspect mirrorpair > "$out"
/usr/bin/sed 's/"mirrorpair"/"mirrortransfer"/' "$out" > "$transfer"
: > "$TERRACLI_TEST_LOG"
/usr/bin/sed 's/"MIRROR"/"mirror"/' "$transfer" > "$fixture/invalid-layout.json"
rejected 1 zfs-fskit register-config "$fixture/invalid-layout.json"
printf '{"pool":"nulltest","layout":null,"members":["%s","%s","%s","%s"],"sizes":[67108864,134217728,134217728,134217728],"guid":"%s"}\n' \
    "${members[@]}" "$TERRACLI_TEST_GUID" > "$fixture/invalid-layout.json"
TERRACLI_TEST_LAYOUT=RAIDZ1 rejected 1 zfs-fskit register-config "$fixture/invalid-layout.json"
/usr/bin/sed 's/"MIRROR"/"RAIDZ2"/' "$transfer" > "$fixture/invalid-layout.json"
rejected 1 zfs-fskit register-config "$fixture/invalid-layout.json"
/usr/bin/sed 's/"layout":"MIRROR",//' "$transfer" > "$fixture/invalid-layout.json"
rejected 1 zfs-fskit register-config "$fixture/invalid-layout.json"
/usr/bin/sed 's/67108864,/67108864,67108864,/' "$transfer" > "$fixture/invalid-layout.json"
rejected 1 zfs-fskit register-config "$fixture/invalid-layout.json"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Incomplete or invalid registration must not reach the broker'
TERRACLI_TEST_REPORTED_LAYOUT=RAIDZ1 rejected 1 zfs-fskit register-config "$transfer"
match 'gelesene Layout stimmt nicht' "$err"
missing "$base/mirrortransfer/pool.json"
zfs-fskit register-config "$transfer" > "$out"
zfs-fskit inspect mirrortransfer > "$out"
cmp "$transfer" "$out"

: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_REPORTED_LAYOUT=RAIDZ1 rejected 1 zpool scrub mirrorpair
match 'gelesene Layout stimmt nicht' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Layout mismatch must prevent writes'
TERRACLI_TEST_MODE=damaged-leaf rejected 1 zpool destroy mirrorpair --confirm-destroy-pool "$TERRACLI_TEST_GUID"
match 'ONLINE ohne Gerätefehler' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nstatus' ]] || fail 'Destroy must reject damaged mirror members'
zpool scrub mirrorpair > "$out"
zfs snapshot mirrorpair@nightly > "$out"
match "$(printf 'scrub-checked\tmirrorpair\t%s\t%s\t.\t.\t%s' "$first" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
match "$(printf 'snapshot-checked\tmirrorpair\t%s\t%s\t.\t.\tnightly\t%s' "$first" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"

members=("$first" "$fifth")
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
: > "$TERRACLI_TEST_LOG"
zpool replace mirrorpair "$second" "$fifth" --confirm-replace > "$out"
match 'lokale Registrierung aktualisiert' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\nplan-rebuild\n--confirm-replace\nstatus' ]] || fail 'Mirror rebuild operation order'
match "$(printf 'status\tmirrorpair\t%s\t-\t.\t.\t' "$first")" "$TERRACLI_TEST_LOG"
match "$(printf 'plan-rebuild\tmirrorpair\t%s\t%s\t.\t.\t2\t%s\t%s\t134217728' "$first" "$fifth" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
match "$(printf '%s\trebuild\tmirrorpair\t%s\t%s\t.\t.\t2\t%s\t%s\t134217728' --confirm-replace "$first" "$fifth" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
zfs-fskit inspect mirrorpair > "$out"
match '"layout":"MIRROR"' "$out"
match '"members":["'"$first"'","'"$fifth"'"]' "$out"
missing "$base/mirrorpair/replace-pending.json"

rm "$TERRACLI_TEST_REBUILD_STATE"
first=CCCCCCCC-0000-0000-0000-000000000001
second=CCCCCCCC-0000-0000-0000-000000000002
members=("$first" "$second")
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
zfs-fskit register oldname mirror "${members[@]}" > "$out"
rename_journal="$base/oldname/rename-pending.json"
rename_confirm=(zpool rename oldname newname --confirm-rename "$TERRACLI_TEST_GUID")
rename_finalize=(zpool rename oldname newname --finalize "$TERRACLI_TEST_GUID")
: > "$TERRACLI_TEST_LOG"
rejected 2 zpool rename oldname OLDNAME
rejected 2 zpool rename oldname ../newname
rejected 2 zpool rename oldname newname --confirm-rename 0
rejected 2 zpool rename oldname newname --confirm-rename
rejected 1 zpool rename oldname newname --confirm-rename 42
match 'bestätigte Pool-GUID stimmt nicht' "$err"
rejected 1 "${rename_finalize[@]}"
match 'keine passende Wiederanlaufdatei' "$err"
mkdir "$base/NEWNAME"
rejected 1 "${rename_confirm[@]}"
match 'Groß- und Kleinschreibung' "$err"
rmdir "$base/NEWNAME"
ln -s "$base/oldname" "$base/newname"
rejected 1 "${rename_confirm[@]}"
match 'bereits im Registrierungsverzeichnis' "$err"
rm "$base/newname"
TERRACLI_TEST_MOUNTS='[{"source":"zfs://localhost/OLDNAME","type":"zfs","path":"/Volumes/old","flags":0,"extendedFlags":2}]' \
    rejected 1 "${rename_confirm[@]}"
TERRACLI_TEST_MOUNTS='[{"source":"zfs://localhost/NEWNAME","type":"zfs","path":"/Volumes/new","flags":0,"extendedFlags":2}]' \
    rejected 1 "${rename_confirm[@]}"
boot_plist="$TERRACLI_TEST_HOME/boot.plist"
printf '<plist version="1.0"><dict><key>ProgramArguments</key><array><string>broker</string><string>--boot-listener</string><string>socket</string><string>oldname</string><string>%s</string></array></dict></plist>\n' \
    "$TERRACLI_TEST_GUID" > "$boot_plist"
rejected 1 "${rename_confirm[@]}"
match 'Deaktiviere den FSKit-Autostart' "$err"
rejected 1 zpool destroy oldname --confirm-destroy-pool "$TERRACLI_TEST_GUID"
match 'Deaktiviere den FSKit-Autostart' "$err"
rejected 1 zpool replace oldname "$first" "$fifth" --confirm-replace
match 'Deaktiviere den FSKit-Autostart' "$err"
rm "$boot_plist"

selector="$menu/.startup-selection.json"
cp -p "$base/oldname/pool.json" "$selector"
zpool rename oldname newname > "$out"
match 'Umbenennung von oldname nach newname geprüft' "$out"

python3 -B - <<'PYTHON'
import grp
import os
from pathlib import Path
import plistlib
import pwd

home = Path(os.environ["TERRACLI_TEST_HOME"])
owner = pwd.getpwuid(os.getuid())
group = grp.getgrgid(owner.pw_gid)
label = "org.openzfsonosx.fskit.access"
menu = home / "Applications/ZFSFSKit.app/Contents/Helpers/OpenZFSMenu.app/Contents/MacOS/OpenZFSMenu"
for name, data in (
    ("access", dict(Label=label, ProgramArguments=[
        os.environ["TERRACLI_TEST_ACCESS_BROKER"], "--access-listener", str(os.getuid())])),
    ("access.start", dict(Label=label + ".start", ProgramArguments=[
        str(menu), "--boot-mount", "early", "--selected"], UserName=owner.pw_name, GroupName=group.gr_name)),
):
    (home / (name + ".plist")).write_bytes(plistlib.dumps(data))
PYTHON
: > "$TERRACLI_TEST_ACCESS_LOG"
rejected 1 "${rename_confirm[@]}"
match 'Deaktiviere den FSKit-Autostart' "$err"
rejected 1 zpool destroy oldname --confirm-destroy-pool "$TERRACLI_TEST_GUID"
match 'Deaktiviere den FSKit-Autostart' "$err"
rejected 1 zpool replace oldname "$first" "$fifth" --confirm-replace
match 'Deaktiviere den FSKit-Autostart' "$err"
rejected 1 zfs-fskit serve-registered oldname
match 'Deaktiviere den FSKit-Autostart' "$err"
[[ ! -s "$TERRACLI_TEST_ACCESS_LOG" ]] || fail 'A selected startup pool must stay out of direct disk operations'
rm "$selector" "$TERRACLI_TEST_HOME/access.plist" "$TERRACLI_TEST_HOME/access.start.plist"
: > "$TERRACLI_TEST_LOG"
cp "$base/oldname/pool.json" "$fixture/unrenamed.json"
replace_journal="$base/oldname/replace-pending.json"
python3 -B - "$fixture/unrenamed.json" "$replace_journal" <<'PYTHON'
import json
import os
import sys

with open(sys.argv[1]) as file:
    original = json.load(file)
target = dict(original, members=[original["members"][0], "CCCCCCCC-0000-0000-0000-000000000003"])
with os.fdopen(os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as file:
    json.dump(dict(original=original, target=target, slot=1), file)
PYTHON
rejected 1 "${rename_confirm[@]}"
match 'offener Laufwerkstausch' "$err"
rm "$replace_journal"
inventory 67112960 > "$TERRACLI_TEST_INVENTORY"
rejected 1 "${rename_confirm[@]}"
match 'erwarteter Größe' "$err"
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Unsafe renames must not reach the broker'
missing "$rename_journal"
zfs-fskit register claimant mirror "${members[@]}" > "$out"
: > "$TERRACLI_TEST_LOG"
rejected 1 "${rename_confirm[@]}"
match 'gehört bereits zu claimant' "$err"
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Conflicting registration must prevent rename'
mv "$base/claimant" "$fixture/rename-claimant"
TERRACLI_TEST_REPORTED_LAYOUT=RAIDZ1 rejected 1 "${rename_confirm[@]}"
match 'gelesene Layout stimmt nicht' "$err"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Layout mismatch must stop rename'
: > "$TERRACLI_TEST_LOG"
zfs-fskit zpool rename oldname newname > "$out"
match "Umbenennung von oldname nach newname geprüft (GUID $TERRACLI_TEST_GUID)" "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Rename plan must be read-only'
missing "$rename_journal"
missing "$base/newname"
cmp "$fixture/unrenamed.json" "$base/oldname/pool.json"

TERRACLI_TEST_MODE=failed-rename rejected 8 "${rename_confirm[@]}"
match 'unterbrochene Umbenennung' "$err"
match 'newname' "$rename_journal"
TERRACLI_TEST_UNRENAMED_TARGET=newname rejected 7 "${rename_finalize[@]}"
cmp "$fixture/unrenamed.json" "$base/oldname/pool.json"
missing "$base/newname"
TERRACLI_TEST_MODE=interrupted-rename rejected 8 "${rename_confirm[@]}"
rejected 1 zfs-fskit register newname mirror "${members[@]}"
match 'offene Umbenennung' "$err"
rejected 1 zfs-fskit register alias mirror "${members[@]}"
match 'offene Umbenennung' "$err"
rejected 1 zpool scrub oldname
match 'offene Pool-Umbenennung' "$err"
rejected 1 zpool rename oldname newname --finalize 42
match 'abweichenden Angaben' "$err"
missing "$base/newname"
cmp "$fixture/unrenamed.json" "$base/oldname/pool.json"

: > "$TERRACLI_TEST_LOG"
"${rename_finalize[@]}" > "$out"
match 'Registrierung aktualisiert' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Finalize must only read the disks'
match "$(printf 'status\tnewname\t%s\t%s\t.\t.\t' "$first" "$second")" "$TERRACLI_TEST_LOG"
missing "$base/oldname"
missing "$base/newname/rename-pending.json"
zfs-fskit inspect newname > "$out"
match '"layout":"MIRROR"' "$out"
match '"pool":"newname"' "$out"

: > "$TERRACLI_TEST_LOG"
zpool rename newname finalname --confirm-rename "$TERRACLI_TEST_GUID" > "$out"
match 'Renamed newname to finalname' "$out"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == $'status\n--confirm-rename\nstatus' ]] || fail 'Rename requires preflight and final status'
match "$(printf '%s\trename\tnewname\t%s\t%s\t.\t.\t%s\tfinalname' --confirm-rename "$first" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_LOG"
missing "$base/newname"
missing "$base/finalname/rename-pending.json"

TERRACLI_TEST_MODE=interrupted-rename rejected 8 zpool rename finalname recovered --confirm-rename "$TERRACLI_TEST_GUID"
# Model a crash after the directory move and before the registration rewrite.
mv "$base/finalname" "$base/recovered"
zpool rename finalname recovered --finalize "$TERRACLI_TEST_GUID" > "$out"
zfs-fskit inspect recovered > "$out"
match '"pool":"recovered"' "$out"
missing "$base/finalname"
missing "$base/recovered/rename-pending.json"

gui_old=recovered
gui_new=gui_new
gui_journal="$base/$gui_old/rename-pending.json"
gui_confirm=(zpool rename "$gui_old" "$gui_new" --gui-confirm-rename "$TERRACLI_TEST_GUID")
gui_finalize=(zpool rename "$gui_old" "$gui_new" --gui-finalize "$TERRACLI_TEST_GUID")
cp "$base/$gui_old/pool.json" "$fixture/gui-original.json"
cp "$TERRACLI_TEST_RENAME_STATE" "$fixture/gui-original-mutations"
: > "$TERRACLI_TEST_ACCESS_LOG"
: > "$TERRACLI_TEST_LOG"
rejected 2 zpool rename "$gui_old" "$gui_new" --gui-confirm-rename
rejected 2 zpool rename "$gui_old" "$gui_new" --gui-finalize 0
rejected 1 zpool rename "$gui_old" "$gui_new" --gui-confirm-rename 42
rejected 1 "${gui_finalize[@]}"
TERRACLI_TEST_MOUNTS='[{"source":"zfs://localhost/RECOVERED","type":"zfs","path":"/Volumes/test","flags":0,"extendedFlags":2}]' \
    rejected 1 "${gui_confirm[@]}"
[[ ! -s "$TERRACLI_TEST_ACCESS_LOG" && ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Unsafe GUI renames reached a broker'
missing "$gui_journal"

TERRACLI_TEST_ACCESS_DENY=status rejected 125 "${gui_confirm[@]}" < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status && ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Cancelled GUI preflight reached a broker'
cmp "$fixture/gui-original.json" "$base/$gui_old/pool.json"
cmp "$fixture/gui-original-mutations" "$TERRACLI_TEST_RENAME_STATE"
missing "$gui_journal"
missing "$base/$gui_new"

: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_REPORTED_GUID=42 rejected 1 "${gui_confirm[@]}" < /dev/null
match 'gelesene GUID stimmt nicht' "$err"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'A different on-disk GUID allowed GUI rename'
missing "$gui_journal"

: > "$TERRACLI_TEST_ACCESS_LOG"
: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_ACCESS_DENY=rename rejected 125 "${gui_confirm[@]}" < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\n--confirm-rename' ]] || fail 'GUI cancellation did not happen at the mutation'
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'GUI cancellation reached the write broker'
cmp "$fixture/gui-original.json" "$base/$gui_old/pool.json"
cmp "$fixture/gui-original-mutations" "$TERRACLI_TEST_RENAME_STATE"
match "$gui_new" "$gui_journal"
missing "$base/$gui_new"

: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_UNRENAMED_TARGET="$gui_new" rejected 7 "${gui_finalize[@]}" < /dev/null
[[ "$(cut -f 2-3 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\t'"$gui_new" ]] || fail 'GUI finalize must first verify the stored target name'
cmp "$fixture/gui-original-mutations" "$TERRACLI_TEST_RENAME_STATE"
match "$gui_new" "$gui_journal"
missing "$base/$gui_new"

: > "$TERRACLI_TEST_ACCESS_LOG"
: > "$TERRACLI_TEST_LOG"
TERRACLI_TEST_MODE=interrupted-rename rejected 8 "${gui_confirm[@]}" < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\n--confirm-rename' ]] || fail 'GUI rename must run exactly one write after preflight'
match "$(printf '%s\t%s\trename\t%s\t%s\t%s\t.\t.\t%s\t%s' --access --confirm-rename "$gui_old" "$first" "$second" "$TERRACLI_TEST_GUID" "$gui_new")" "$TERRACLI_TEST_ACCESS_LOG"
match "$gui_new" "$gui_journal"
printf '%s\t%s\n' "$gui_old" "$gui_new" >> "$fixture/gui-original-mutations"
cmp "$fixture/gui-original-mutations" "$TERRACLI_TEST_RENAME_STATE"
missing "$base/$gui_new"

: > "$TERRACLI_TEST_ACCESS_LOG"
rejected 1 zpool rename "$gui_old" "$gui_new" --gui-finalize 42
[[ ! -s "$TERRACLI_TEST_ACCESS_LOG" ]] || fail 'GUI recovery accepted a different GUID'
TERRACLI_TEST_REPORTED_GUID=42 rejected 1 "${gui_finalize[@]}" < /dev/null
match 'gelesene GUID stimmt nicht' "$err"
match "$gui_new" "$gui_journal"
cmp "$fixture/gui-original.json" "$base/$gui_old/pool.json"
missing "$base/$gui_new"

: > "$TERRACLI_TEST_ACCESS_LOG"
: > "$TERRACLI_TEST_LOG"
"${gui_finalize[@]}" < /dev/null > "$out"
match 'Registrierung aktualisiert' "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'GUI finalize must only read the target name'
match "$(printf '%s\tstatus\t%s\t%s\t%s\t.\t.' --access "$gui_new" "$first" "$second")" "$TERRACLI_TEST_ACCESS_LOG"
cmp "$fixture/gui-original-mutations" "$TERRACLI_TEST_RENAME_STATE"
missing "$base/$gui_old"
missing "$base/$gui_new/rename-pending.json"

: > "$TERRACLI_TEST_ACCESS_LOG"
: > "$TERRACLI_TEST_LOG"
zpool rename "$gui_new" gui_final --gui-confirm-rename "$TERRACLI_TEST_GUID" < /dev/null > "$out"
match 'Registrierung aktualisiert' "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\n--confirm-rename\nstatus' ]] || fail 'GUI rename requires exactly one write and status before and after'
printf '%s\t%s\n' "$gui_new" gui_final >> "$fixture/gui-original-mutations"
cmp "$fixture/gui-original-mutations" "$TERRACLI_TEST_RENAME_STATE"
missing "$base/$gui_new"
missing "$base/gui_final/rename-pending.json"

gui=(zfs-fskit --gui)
gui_selected="$(zfs-fskit inspect gui_final)"
gui_bound=("${gui[@]}" --expect-record "$gui_selected")
cp "$base/gui_final/pool.json" "$fixture/gui-selected.json"
changed=CCCCCCCC-0000-0000-0000-000000000006
/usr/bin/sed "s/$first/$changed/" "$fixture/gui-selected.json" > "$base/gui_final/pool.json"
members=("$changed" "$second")
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
: > "$TERRACLI_TEST_ACCESS_LOG"
rejected 1 "${gui_bound[@]}" zpool status gui_final < /dev/null
rejected 1 "${gui_bound[@]}" zpool scrub gui_final < /dev/null
rejected 1 "${gui_bound[@]}" zfs snapshot gui_final@nightly < /dev/null
rejected 1 "${gui_bound[@]}" zpool destroy gui_final --confirm-destroy-pool "$TERRACLI_TEST_GUID" < /dev/null
rejected 1 "${gui_bound[@]}" zpool rename gui_final gui_stale --gui-confirm-rename "$TERRACLI_TEST_GUID" < /dev/null
rejected 1 "${gui_bound[@]}" serve-registered gui_final "$TERRACLI_TEST_GUID" < /dev/null
[[ ! -s "$TERRACLI_TEST_ACCESS_LOG" ]] || fail 'A stale GUI record with an unchanged GUID reached the device broker'
match "$changed" "$base/gui_final/pool.json"
missing "$base/gui_final/rename-pending.json"
/bin/cat "$fixture/gui-selected.json" > "$base/gui_final/pool.json"
members=("$first" "$second")
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"

: > "$TERRACLI_TEST_ACCESS_LOG"
rejected 2 "${gui[@]}" disks status gui_final
rejected 2 "${gui[@]}" zpool scrub gui_final --unchecked
rejected 2 "${gui[@]}" serve-registered gui_final 0
rejected 1 "${gui[@]}" serve-registered gui_final 42
[[ ! -s "$TERRACLI_TEST_ACCESS_LOG" ]] || fail 'Unregistered GUI requests must fail before authorization'

TERRACLI_TEST_ACCESS_DENY=status rejected 125 "${gui[@]}" zpool status gui_final < /dev/null
[[ "$(cut -f 2-3 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\tgui_final' ]] || fail 'GUI status must return authorization cancellation'

: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui[@]}" zpool status gui_final < /dev/null > "$out"
match "gui_final guid=$TERRACLI_TEST_GUID MIRROR" "$out"
[[ "$(cut -f 2-3 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\tgui_final' ]] || fail 'GUI status must use only a read broker'

: > "$TERRACLI_TEST_LOG"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=scrub-checked rejected 125 "${gui[@]}" zpool scrub gui_final < /dev/null
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Cancelled GUI scrub must not write'
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\nscrub-checked' ]] || fail 'GUI scrub requires checked preflight'
: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui[@]}" zpool scrub gui_final < /dev/null > "$out"
"${gui[@]}" zfs snapshot gui_final@nightly < /dev/null > "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\nscrub-checked\nstatus\nsnapshot-checked' ]] || fail 'GUI maintenance must verify on-disk status and write once'
match "$(printf '%s\tscrub-checked\tgui_final\t%s\t%s\t.\t.\t%s' --access "$first" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_ACCESS_LOG"
match "$(printf '%s\tsnapshot-checked\tgui_final\t%s\t%s\t.\t.\tnightly\t%s' --access "$first" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_ACCESS_LOG"

: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=status rejected 125 "${gui[@]}" serve-registered gui_final "$TERRACLI_TEST_GUID" < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'An unauthorized GUI mount must not start a service'
missing "$TERRACLI_TEST_SERVICE_STATE"

gui_serve=("${gui[@]}" serve-registered gui_final "$TERRACLI_TEST_GUID")
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_MOUNTS='[{"source":"zfs://localhost/gui_final","type":"zfs","path":"/Volumes/test","flags":0,"extendedFlags":2}]' \
    rejected 1 "${gui_serve[@]}" < /dev/null
gui_alias="$base/gui_claimant"
mkdir -m 700 "$gui_alias"
/usr/bin/sed 's/"gui_final"/"gui_claimant"/' "$base/gui_final/pool.json" > "$gui_alias/pool.json"
chmod 600 "$gui_alias/pool.json"
rejected 1 "${gui_serve[@]}" < /dev/null
/bin/unlink "$gui_alias/pool.json"
rmdir "$gui_alias"

gui_staged="$base/gui_final/rename-pending.json"
python3 -B - "$base/gui_final/pool.json" "$gui_staged" <<'PYTHON'
import json
import os
import sys

with open(sys.argv[1]) as source:
    record = json.load(source)
with os.fdopen(os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as journal:
    json.dump(dict(original=record, newName="gui_blocked_target"), journal)
PYTHON
rejected 1 "${gui_serve[@]}" < /dev/null
match 'offene Pool-Umbenennung' "$err"
mv "$base/gui_final" "$base/gui_blocked_target"
rejected 1 "${gui[@]}" serve-registered gui_blocked_target "$TERRACLI_TEST_GUID" < /dev/null
match 'offene Pool-Umbenennung' "$err"
mv "$base/gui_blocked_target" "$base/gui_final"
/bin/unlink "$gui_staged"

gui_boot_fixture="$fixture/gui-boot.plist"
printf '<plist version="1.0"><dict><key>ProgramArguments</key><array><string>broker</string><string>--boot-listener</string><string>%s</string><string>some_other_pool</string><string>3</string><string>%s</string><string>%s</string><string>.</string><string>.</string></array></dict></plist>\n' \
    "$(id -u)" "$first" "$second" > "$gui_boot_fixture"
/bin/cp "$gui_boot_fixture" "$TERRACLI_TEST_HOME/boot.plist"
rejected 1 "${gui_serve[@]}" < /dev/null
/bin/unlink "$TERRACLI_TEST_HOME/boot.plist"
[[ ! -s "$TERRACLI_TEST_ACCESS_LOG" ]] || fail 'Unsafe GUI mount requests reached authorization'

TERRACLI_TEST_ACCESS_BOOT_RACE="$gui_boot_fixture" rejected 1 "${gui_serve[@]}" < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'GUI mount must recheck boot registration after preflight'
/bin/unlink "$TERRACLI_TEST_HOME/boot.plist"

: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_REPORTED_GUID=42 rejected 1 "${gui_serve[@]}" < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'A different on-disk GUID must prevent GUI service startup'
missing "$TERRACLI_TEST_SERVICE_STATE"

public_export_marker="$base/.menu/export-$TERRACLI_TEST_GUID.pending"
TERRACLI_TEST_ACCESS_DENY=serve-checked rejected 125 zfs-fskit serve-registered gui_final "$TERRACLI_TEST_GUID" < /dev/null
match "\"$TERRACLI_TEST_GUID\"" "$public_export_marker"
missing "$TERRACLI_TEST_SERVICE_STATE"

: > "$TERRACLI_TEST_ACCESS_LOG"
members=("$first")
inventory 67108864 > "$fixture/surviving-mount-inventory.plist"
members=("$first" "$second")
python3 -B - "$cli" "$TERRACLI_TEST_GUID" "$TERRACLI_TEST_SERVICE_STATE" "$second" \
    "$fixture/surviving-mount-inventory.plist" "$public_export_marker" <<'PYTHON'
import os
from pathlib import Path
import json
import select
import signal
import subprocess
import sys

cli, guid, state_path, missing, inventory, marker_path = sys.argv[1:]
state = Path(state_path)
marker = Path(marker_path)
calls = (
    (["--gui", "serve-registered", "gui_final", guid], signal.SIGTERM, os.environ, False),
    (["serve-registered", "gui_final", "--read-only", "--missing", missing],
     signal.SIGINT, dict(os.environ, TERRACLI_TEST_INVENTORY=inventory), False),
    (["serve-registered", "gui_final", guid], signal.SIGTERM, os.environ, True),
)
for arguments, stop_signal, env, clears_pending in calls:
    state.unlink(missing_ok=True)
    with subprocess.Popen([cli, *arguments], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          start_new_session=True, env=env) as worker:
        try:
            if not select.select([worker.stdout], [], [], 15)[0] or \
                    os.read(worker.stdout.fileno(), 4096) != b"Serving zfs://localhost/gui_final\n":
                raise SystemExit("The registered service did not become ready")
            destroy = [cli, "zpool", "destroy", "gui_final", "--confirm-destroy-pool", guid]
            contender = subprocess.run(destroy, stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
            if contender.returncode != 1:
                raise SystemExit(f"Destruction of the active registered pool reached the broker: {contender.returncode}")
            if json.loads(marker.read_text()) != guid:
                raise SystemExit("The pending export must identify the active registered pool")
            worker.send_signal(stop_signal)
            if worker.wait(timeout=10) != 0 or state.read_text().splitlines()[-1] != "exported":
                raise SystemExit("The registered service exited before its graceful export")
            if marker.exists() == clears_pending:
                raise SystemExit("Only the checked public writable session may clear its export receipt")
        finally:
            if worker.poll() is None:
                worker.kill()
            if state.exists() and state.read_text().splitlines()[-1] != "exported":
                pid = int(state.read_text().splitlines()[0])
                child = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "command="],
                                       capture_output=True, text=True, timeout=5)
                if child.stdout.strip().endswith(os.environ["TERRACLI_TEST_SERVICE_STUB"] + " gui_final"):
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
PYTHON
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\nserve-checked\nstatus\nserve-ro-checked\nstatus\nserve-checked' ]] || fail 'The registered service requires verified status and an exclusive maintenance hold until export'
match "$(printf '%s\tserve-checked\tgui_final\t%s\t%s\t.\t.\t%s' --access "$first" "$second" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_ACCESS_LOG"
match "$(printf '%s\tserve-ro-checked\tgui_final\t%s\t-\t.\t.\t%s' --access "$first" "$TERRACLI_TEST_GUID")" "$TERRACLI_TEST_ACCESS_LOG"

members=(DDDDDDDD-0000-0000-0000-000000000001 DDDDDDDD-0000-0000-0000-000000000002)
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
gui_created="$base/gui_created/pool.json"
gui_create=("${gui[@]}" zpool create gui_created mirror "${members[@]}" --confirm-create)
: > "$TERRACLI_TEST_LOG"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=--confirm-destroy rejected 125 "${gui_create[@]}" < /dev/null
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Cancelled GUI create reached a write broker'
[[ ! -s "$out" ]] || fail 'Cancelled GUI create must not emit a recovery record before any write'
missing "$gui_created"

: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui_create[@]}" < /dev/null > "$out"
match 'gui_created wurde angelegt und lokal registriert' "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'--confirm-destroy\nstatus' ]] || fail 'GUI create requires exactly one write and verified status'
match "$(printf '%s\t%s\tcreate-mirror\tgui_created\t%s\t%s\t.\t.' --access --confirm-destroy "${members[@]}")" "$TERRACLI_TEST_ACCESS_LOG"

gui_destroy=("${gui[@]}" zpool destroy gui_created --confirm-destroy-pool "$TERRACLI_TEST_GUID")
cp "$gui_created" "$fixture/gui-before-destroy.json"
: > "$TERRACLI_TEST_LOG"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=--confirm-destroy-pool rejected 125 "${gui_destroy[@]}" < /dev/null
cmp "$fixture/gui-before-destroy.json" "$gui_created"
[[ "$(cut -f 1 "$TERRACLI_TEST_LOG")" == status ]] || fail 'Cancelled GUI destroy must leave the registered pool intact'

: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui_destroy[@]}" < /dev/null > "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\n--confirm-destroy-pool' ]] || fail 'GUI destroy requires verified status and exactly one write'
missing "$gui_created"
cmp "$fixture/gui-before-destroy.json" "$base/gui_created"/pool.destroyed-*.json

gui_import="$fixture/Configuration O'Reilly & \$HOME.json"
/usr/bin/sed 's/"gui_created"/"gui_import"/' "$fixture/gui-before-destroy.json" > "$gui_import"
: > "$TERRACLI_TEST_LOG"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=status rejected 125 "${gui[@]}" register-config "$gui_import" < /dev/null
[[ ! -s "$TERRACLI_TEST_LOG" ]] || fail 'Cancelled GUI registration reached the read broker'
missing "$base/gui_import/pool.json"

: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui[@]}" register-config "$gui_import" < /dev/null > "$out"
match 'gui_import wurde lokal registriert' "$out"
[[ "$(cut -f 2-3 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\tgui_import' ]] || fail 'GUI config import must verify the literal file path and use a read broker'
missing "$base/gui_import/OpenZFS.command"

old=${members[0]}
survivor=${members[1]}
replacement=DDDDDDDD-0000-0000-0000-000000000003
members=("$replacement" "$survivor")
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
gui_replace=("${gui[@]}" zpool replace gui_import "$old" "$replacement")
: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui_replace[@]}" < /dev/null > "$out"
match 'Austauschplan für gui_import geprüft' "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\nplan-rebuild' ]] || fail 'GUI replacement planning must be read-only'
missing "$base/gui_import/replace-pending.json"

: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_MODE=interrupted rejected 7 "${gui_replace[@]}" --confirm-replace < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'status\nplan-rebuild\n--confirm-replace' ]] || fail 'GUI replacement must run the checked mutation once'
match "$replacement" "$base/gui_import/replace-pending.json"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=status rejected 125 "${gui_replace[@]}" --confirm-replace < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'GUI replacement retry must stop on cancelled authorization'
match "$replacement" "$base/gui_import/replace-pending.json"

: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui_replace[@]}" --finalize < /dev/null > "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'GUI replacement finalize must only verify and publish registration'
match "$replacement" "$base/gui_import/pool.json"
missing "$base/gui_import/replace-pending.json"

members=(EEEEEEEE-0000-0000-0000-000000000001 EEEEEEEE-0000-0000-0000-000000000002)
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
gui_recovery="$base/gui_recovery/pool.json"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_CREATE_OBSTRUCT=yes rejected 126 "${gui[@]}" zpool create gui_recovery mirror "${members[@]}" --confirm-create < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'--confirm-destroy\nstatus' ]] || fail 'Create recovery must follow one successful disk create and verified status'
gui_created_record=$(/usr/bin/sed -n 's/^OpenZFS-Create-Recovery //p' "$out")
[[ -n "$gui_created_record" && -d "$gui_recovery" ]] || fail 'Failed local publication must report a verified create recovery record'
rmdir "$gui_recovery"

: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_REPORTED_GUID=42 rejected 1 "${gui[@]}" --expect-record "$gui_created_record" register-created < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'Create recovery must check the expected GUID without writing'
missing "$gui_recovery"

: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui[@]}" --expect-record "$gui_created_record" register-created < /dev/null > "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'Create recovery must register the existing pool without re-creating it'
match "$TERRACLI_TEST_GUID" "$gui_recovery"
cp "$gui_recovery" "$fixture/gui-recovered-create.json"
: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui[@]}" --expect-record "$gui_created_record" register-created < /dev/null > "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'A retry may only verify the already registered pool'
cmp "$fixture/gui-recovered-create.json" "$gui_recovery"

members=(FFFFFFFF-0000-0000-0000-000000000001 FFFFFFFF-0000-0000-0000-000000000002)
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
gui_unverified="$base/gui_unverified/pool.json"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_DENY=status rejected 126 "${gui[@]}" zpool create gui_unverified mirror "${members[@]}" --confirm-create < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == $'--confirm-destroy\nstatus' ]] || fail 'Create recovery after canceled verification must follow one completed disk create'
gui_created_record=$(/usr/bin/sed -n 's/^OpenZFS-Create-Recovery //p' "$out")
[[ -n "$gui_created_record" ]] || fail 'Canceled verification must preserve the exported pool identity for recovery'
missing "$gui_unverified"

: > "$TERRACLI_TEST_ACCESS_LOG"
"${gui[@]}" --expect-record "$gui_created_record" register-created < /dev/null > "$out"
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == status ]] || fail 'Recovery after canceled verification must only read the disks'
match "$TERRACLI_TEST_GUID" "$gui_unverified"

members=(FAFAFAFA-0000-0000-0000-000000000001 FAFAFAFA-0000-0000-0000-000000000002)
inventory 67108864 > "$TERRACLI_TEST_INVENTORY"
: > "$TERRACLI_TEST_ACCESS_LOG"
TERRACLI_TEST_ACCESS_CREATED_GUID=0 rejected 1 "${gui[@]}" zpool create gui_bad_marker mirror "${members[@]}" --confirm-create < /dev/null
[[ "$(cut -f 2 "$TERRACLI_TEST_ACCESS_LOG")" == --confirm-destroy && ! -s "$out" ]] ||
    fail 'Unverified create evidence must prevent registration and recovery'
missing "$base/gui_bad_marker/pool.json"

printf 'FSKit installer CLI synthetic tests passed.\n'
