# Packaging OpenZFS FSKit for macOS

For OpenZFS FSKit 2.4.1 (development build 2452) distribution on Apple silicon with macOS 27 or
later, use the [installer build guide](../installer/README.md). The installer adds the
signed menu bar app and CLI to the host bundle. Its `--install` command installs the
app and CLI links per user without editing PATH. Setup starts the menu for the current
login session. After signing in again, open the installed app to start the menu.

## Host bundle

The standalone packager reads a configured `make fskit-lab` build, stages the host
bundle, relocates linked Homebrew dylibs, and signs from the inside out. Use an ordinary
macOS user and a fresh output directory. [Build prerequisites](../../../../../README.md)

| Bundle path | Component |
| --- | --- |
| `Contents/MacOS/ZFSFSKitActivator` | Host and FSKit mount client |
| `Contents/Extensions/ZFSFSKit.appex` | App-sandboxed filesystem module |
| `Contents/Helpers/zfs-fskit-pool.app` | Pool service and sibling device broker |
| `Contents/Frameworks` | Relocated shared libraries |

The installer additionally signs `Contents/Helpers/OpenZFSMenu.app` and the tools in
`Contents/Helpers/FSKitCLI`. `zfs-fskit-disks` links to system libraries and carries no
entitlements. During management setup an administrator approves a protected copy of the broker
for one account. Its launchd listener accepts typed requests from the authenticated
client. It checks eligible external devices before passing descriptors to the
client. The pool service runs as the ordinary user.

## Signing and verification

Use an Apple Development or Developer ID Application certificate and three matching
macOS profiles for the host, filesystem extension and pool service. The App IDs are the
host bundle ID and its `.fsext` and `.pool` suffixes. The host profile must allow
`com.apple.developer.fskit.mount` and the filesystem extension profile must allow
`com.apple.developer.fskit.fsmodule`. All three profiles must allow the same concrete
App Group and signing certificate. Use a registered `group.<name>` or an identifier with
the signing Team ID as its prefix. Keep the group name short enough for the Unix socket
under `~/Library/Group Containers`. [Apple App Groups](https://developer.apple.com/documentation/xcode/accessing-app-group-containers)

Set the seven variables in your local signing shell. Use the 40-hex certificate
fingerprint from `security find-identity -v -p codesigning` for the identity.

```sh
set -- --mode signed \
    --bundle-id "$FSKIT_SIGNING_BUNDLE_ID" \
    --team-id "$FSKIT_SIGNING_TEAM" \
    --identity "$FSKIT_SIGNING_IDENTITY" \
    --app-group "$FSKIT_SIGNING_GROUP" \
    --host-profile "$FSKIT_HOST_PROFILE" \
    --extension-profile "$FSKIT_EXTENSION_PROFILE" \
    --service-profile "$FSKIT_SERVICE_PROFILE"

./scripts/fskit-package.sh "$@" --check-profiles
make fskit-lab FSKIT_APP_GROUP="$FSKIT_SIGNING_GROUP"
./scripts/fskit-package.sh "$@" --build-dir . --output-dir .local-build/package-signed
```

Build the binaries from clean objects when changing the compiled App Group. The
packager checks profile payloads, signatures, Team ID and entitlements. Development
profiles must authorize the target Mac. For wider distribution, use Developer ID,
notarize the delivered artifact, and validate its stapled ticket and signatures.
Keep signing assets local and distribute the exact matching source revision or source
archive alongside the binaries and license notices. [Installer distribution guide](../installer/README.md)

For local ad-hoc layout and signature checks, use `--mode adhoc` with a separate
output directory and run `./tests/fskit/test_package.sh .`. Ad-hoc builds provide
bundle checks and isolated image tests. Signed provisioning is required for FSKit
mounting in Finder.

## Direct-device sessions

The menu handles pool registration, mount, automatic export on eject, and supported
maintenance. The optional startup service runs in the background. For manual
sessions keep Terminal open until the action or export succeeds. The CLI provides explicit `zfs-fskit` commands for the same
registered mirror and RAIDZ pools. Replace supports one missing drive and needs a prepared,
empty replacement partition. [Installer usage](../installer/README.md)

For a manual terminal session, use `zfs-fskit mount-instructions POOL` with the signed
bundle. Leave `--socket` unset so the service uses its App Group socket. Eject, stop
the manual `serve` process with Ctrl-C, and wait for export before disconnecting.
[Direct-device guide](../../../../../tests/fskit/DISKS.md)
