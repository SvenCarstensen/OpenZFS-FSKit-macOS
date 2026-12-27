#!/usr/bin/env python3
# SPDX-License-Identifier: CDDL-1.0
"""Build a signed, self-contained FSKit installer for Apple Silicon."""
import argparse
import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "cmd/os/macos/ZFSFSKit/installer"
SPEC = importlib.util.spec_from_file_location("packaging_fskit", ROOT / "scripts/fskit-package.py")
pkg = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(pkg)
run = pkg.command
Error = pkg.PackageError
TARGET = "arm64-apple-macos27.0"
LANGUAGES = {
    "de": ("OpenZFS installieren", "Hinweise.txt"),
    "en": ("OpenZFS Installer", "Readme.txt"),
    "fr": ("Installer OpenZFS", "Lisez-moi.txt"),
    "es": ("Instalar OpenZFS", "Leeme.txt"),
}


def options():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--build-dir", type=Path, default=ROOT)
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("--channel", choices=("development", "developer-id"), required=True)
    parser.add_argument("--notary-profile", help="explicitly submit the Developer ID DMG with this keychain profile")
    parser.add_argument("--xcode-archive", action="store_true",
                        help="also save the development installer for Xcode's Developer ID workflow")
    parser.add_argument("--check-profiles", action="store_true")
    args = parser.parse_args()
    args.mode = "signed"
    args.brew_prefix = None
    if args.notary_profile and args.channel != "developer-id":
        parser.error("notarization requires --channel developer-id")
    if args.xcode_archive and args.channel != "development":
        parser.error("--xcode-archive requires --channel development")
    for field, variable in (
        ("identity", "FSKIT_SIGNING_IDENTITY"), ("team_id", "FSKIT_SIGNING_TEAM"),
        ("bundle_id", "FSKIT_SIGNING_BUNDLE_ID"), ("app_group", "FSKIT_SIGNING_GROUP"),
        ("host_profile", "FSKIT_HOST_PROFILE"), ("extension_profile", "FSKIT_EXTENSION_PROFILE"),
        ("service_profile", "FSKIT_SERVICE_PROFILE"),
    ):
        value = os.getenv(variable)
        if not value:
            parser.error(f"missing environment variable {variable}")
        setattr(args, field, Path(value) if field.endswith("_profile") else value)
    args.identity = args.identity.upper()
    if not (re.fullmatch("[0-9A-F]{40}", args.identity)
            and re.fullmatch("[A-Z0-9]{10}", args.team_id)
            and re.fullmatch(pkg.BUNDLE_ID_PATTERN, args.bundle_id)
            and pkg.valid_app_group(args.app_group, args.team_id)):
        parser.error("invalid identity, team, bundle ID or app group")
    return args


def sign(item, args, suffix=None):
    channel = args.channel
    timestamp = "--timestamp" if channel == "developer-id" else "--timestamp=none"
    identifier = ["--identifier", args.bundle_id + suffix] if suffix else []
    run("/usr/bin/codesign", "--force", "--sign", args.identity,
        "--options", "runtime", timestamp, *identifier, item)
    leaf = "13" if channel == "developer-id" else "12"
    requirement = (f'anchor apple generic and certificate leaf[subject.OU] = "{args.team_id}" '
                   f'and certificate leaf[field.1.2.840.113635.100.6.1.{leaf}] exists')
    if suffix:
        requirement += f' and identifier "{args.bundle_id + suffix}"'
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures",
        "-R=" + requirement, item)


def swift(executable, *arguments):
    run("/usr/bin/xcrun", "--sdk", "macosx", "swiftc", "-O", "-parse-as-library",
        "-target", TARGET, *arguments, "-o", executable)
    if pkg.mach_archs(executable) != {"arm64"}:
        raise Error(f"Expected an Apple Silicon executable for {executable.name}")
    loads, rpaths, _, _ = pkg.macho_metadata(executable, "arm64")
    if any(not pkg.system_library(name) for name in loads) or any(
            not path.startswith(("/usr/lib/", "/System/Library/")) for path in rpaths):
        raise Error(f"{executable.name} requires non-system libraries or runpaths")


def artwork(work):
    run("/usr/bin/xcrun", "--sdk", "macosx", "swift", SOURCES / "artwork/Icons.swift", work)
    for title in ("OpenZFS", "Installer"):
        run("/usr/bin/iconutil", "-c", "icns", work / f"{title}.iconset", "-o", work / f"{title}.icns")


def licenses(target, dylibs):
    target.mkdir()
    for name in ("LICENSE", "NOTICE", "COPYRIGHT"):
        shutil.copyfile(ROOT / name, target / f"OpenZFS-{name}.txt")
    names = {path.name for path in dylibs}
    if names & {"libcrypto.3.dylib", "libssl.3.dylib"}:
        ssl = Path(run("brew", "--prefix", "openssl@3").decode().strip())
        shutil.copyfile(ssl / "LICENSE.txt", target / "OpenSSL.txt")
    if "libintl.8.dylib" in names:
        gettext = Path(run("brew", "--prefix", "gettext").decode().strip())
        archive = gettext / "share/gettext/archive.dir.tar.bz2"
        paths = run("/usr/bin/tar", "-tjf", archive).decode().splitlines()
        entry = next((name for name in reversed(paths) if name.endswith("/intl/COPYING.LIB")), None)
        if not entry:
            raise Error("Missing libintl license text")
        (target / "libintl.txt").write_bytes(run("/usr/bin/tar", "-xOjf", archive, entry))
    unrecognized = names - {"libcrypto.3.dylib", "libssl.3.dylib", "libintl.8.dylib"}
    if unrecognized:
        raise Error("Review bundled notices for " + ", ".join(sorted(unrecognized)))


def copy_guides(disk, channel):
    for _, filename in LANGUAGES.values():
        guide = (SOURCES / filename).read_text(encoding="utf-8")
        if channel == "developer-id":
            # The final licensing paragraph follows the development note.
            parts = guide.split("\n\n")
            if "(Development)" not in parts[-2]:
                raise Error(f"Missing development note in {filename}")
            del parts[-2]
            guide = "\n\n".join(parts)
        (disk / filename).write_text(guide, encoding="utf-8")


def build_menu(contents, work, args):
    host_info = pkg.read_plist(contents / "Info.plist")
    app = contents / "Helpers/OpenZFSMenu.app"
    binaries = app / "Contents/MacOS"
    binaries.mkdir(parents=True)
    resources = app / "Contents/Resources"
    resources.mkdir()
    shutil.copyfile(work / "OpenZFS.icns", resources / "OpenZFS.icns")
    pkg.write_plist(app / "Contents/Info.plist", {
        "CFBundleIdentifier": args.bundle_id + ".menu",
        "CFBundleDevelopmentRegion": "en",
        "CFBundleLocalizations": list(LANGUAGES),
        "CFBundleDisplayName": "OpenZFS Menu",
        "CFBundleName": "OpenZFS Menu",
        "CFBundleIconFile": "OpenZFS.icns",
        "CFBundleExecutable": "OpenZFSMenu",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": host_info["CFBundleVersion"],
        "CFBundleShortVersionString": host_info["CFBundleShortVersionString"],
        "LSMinimumSystemVersion": "27.0",
        "LSUIElement": True,
        "NSHighResolutionCapable": True,
    })
    swift(binaries / "OpenZFSMenu", SOURCES / "EngineStrings.swift", SOURCES / "Foreground.swift", SOURCES / "Compression.swift", SOURCES / "PoolServiceBuild.swift", SOURCES / "ExtensionRuntime.swift",
          *sorted((SOURCES / "menu").glob("*.swift")))
    sign(app, args)


def stage(work, args, ids, profiles):
    disk = work / "image"
    disk.mkdir()
    app = disk / "OpenZFS Installer.app"
    resources = app / "Contents/Resources"
    binaries = app / "Contents/MacOS"
    binaries.mkdir(parents=True)
    resources.mkdir()
    # Treat the host as nested code. A second ticket can then be stapled
    # to the installed app without invalidating the installer signature.
    payload = app / "Contents/Helpers/ZFSFSKit.app"
    bundles, libraries = pkg.build_bundle(payload, args, profiles, ids)
    contents = payload / "Contents"
    cli = contents / "Helpers/FSKitCLI"
    cli.mkdir()
    swift(cli / "zfs-fskit", "-I", SOURCES / "cli/MacArchiveACL",
          SOURCES / "EngineStrings.swift", SOURCES / "Foreground.swift", SOURCES / "Compression.swift", SOURCES / "PoolServiceBuild.swift", SOURCES / "ExtensionRuntime.swift",
          SOURCES / "cli/TerraCLI.swift", SOURCES / "cli/MacArchive.swift",
          SOURCES / "cli/MacLinkPermissions.swift", SOURCES / "cli/MacMetadataCompare.swift")
    tool = args.build_dir / "zfs-fskit-files"
    if not pkg.has_compiled_group(tool, args.app_group):
        raise Error("Rebuild zfs-fskit-files with the matching FSKIT_APP_GROUP")
    extra, minimum = pkg.copy_mach_code([(tool, cli / tool.name)], contents / "Frameworks",
                                         pkg.find_brew_root(None))
    host_minimum = pkg.read_plist(contents / "Info.plist")["LSMinimumSystemVersion"]
    if extra or minimum > (27, 0, 0) or tuple(map(int, host_minimum.split("."))) > (27, 0, 0):
        raise Error("Review bundled dependencies and build with MACOSX_DEPLOYMENT_TARGET=27.0")
    sign(cli / "zfs-fskit", args, ".cli")
    sign(cli / tool.name, args, ".files")
    artwork(work)
    build_menu(contents, work, args)
    installed_resources = contents / "Resources"
    installed_resources.mkdir(exist_ok=True)
    licenses(installed_resources / "Licenses", libraries)
    shutil.copyfile(work / "OpenZFS.icns", installed_resources / "OpenZFS.icns")
    shutil.copyfile(work / "Installer.icns", resources / "Installer.icns")
    for role, bundle in bundles.items():
        path = bundle / "Contents/Info.plist"
        info = pkg.read_plist(path)
        # One version for host, extension and helper. FSClient mounting needs macOS 27.
        info["LSMinimumSystemVersion"] = "27.0"
        if role == "host":
            info["CFBundleIconFile"] = "OpenZFS.icns"
        pkg.write_plist(path, info)
    pkg.sign_bundle(bundles, libraries, args.channel, ids, args, work)
    host_info = pkg.read_plist(contents / "Info.plist")
    installer_info = {
        "CFBundleIdentifier": args.bundle_id + ".installer",
        "TargetBundleID": args.bundle_id,
        "CFBundleDevelopmentRegion": "en",
        "CFBundleLocalizations": list(LANGUAGES),
        "CFBundleDisplayName": "OpenZFS Installer",
        "CFBundleName": "OpenZFS Installer",
        "CFBundleIconFile": "Installer.icns",
        "CFBundleExecutable": "OpenZFSInstaller",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": host_info["CFBundleVersion"],
        "CFBundleShortVersionString": host_info["CFBundleShortVersionString"],
        "LSMinimumSystemVersion": "27.0",
        "NSHighResolutionCapable": True,
    }
    pkg.write_plist(app / "Contents/Info.plist", installer_info)
    for locale, (title, _) in LANGUAGES.items():
        directory = resources / (locale + ".lproj")
        directory.mkdir()
        pkg.write_plist(directory / "InfoPlist.strings", {
            "CFBundleName": title,
            "CFBundleDisplayName": title,
        })
    copy_guides(disk, args.channel)
    swift(binaries / "OpenZFSInstaller", *sorted(SOURCES.glob("*.swift")))
    sign(app, args)
    return disk, host_info["CFBundleVersion"]


def archive_installer(disk, args, dest):
    """Provide an Xcode export input. No account access or upload at this step."""
    app = disk / "OpenZFS Installer.app"
    info = pkg.read_plist(app / "Contents/Info.plist")
    archive = disk.parent / (app.stem + ".xcarchive")
    relative = Path("Applications") / app.name
    product = archive / "Products" / relative
    product.parent.mkdir(parents=True)
    run("/usr/bin/ditto", app, product)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", product)
    properties = {key: info[key] for key in ("CFBundleIdentifier", "CFBundleShortVersionString",
                                              "CFBundleVersion")}
    properties.update(ApplicationPath=str(relative), Architectures=["arm64"],
                      SigningIdentity="Apple Development", Team=args.team_id)
    pkg.write_plist(archive / "Info.plist", {
        "ApplicationProperties": properties, "ArchiveVersion": 2,
        "CreationDate": datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None),
        "Name": app.stem, "SchemeName": app.stem,
    })
    # Keep Xcode's signing metadata separate from files for the recipient.
    output = dest / "Xcode"
    output.mkdir()
    archive.rename(output / archive.name)
    pkg.write_plist(output / "ExportOptions.plist", {
        "method": "developer-id", "destination": "export", "teamID": args.team_id,
        "signingStyle": "automatic", "manageAppVersionAndBuildNumber": False,
        "stripSwiftSymbols": False,
    })


def publish(disk, args, build):
    if not re.fullmatch(r"[0-9.]+", build):
        raise Error("Invalid bundle build number")
    channel = "Development" if args.channel == "development" else (
        "Notarized" if args.notary_profile else "Developer-ID-unstapled")
    name = f"OpenZFS-FSKit-{build}-arm64-{channel}.dmg"
    image = disk.parent / name
    target = disk.parent.parent / name
    checksum = target.with_suffix(".dmg.sha256")
    if os.path.lexists(target) or os.path.lexists(checksum):
        raise Error("Output already present. Please choose another output directory.")
    run("/usr/bin/hdiutil", "create", "-format", "UDZO", "-fs", "HFS+",
        "-volname", "OpenZFS FSKit", "-srcfolder", disk, image)
    sign(image, args, ".image")
    if args.notary_profile:
        result = json.loads(run("/usr/bin/xcrun", "notarytool", "submit", image,
                                "--keychain-profile", args.notary_profile, "--wait",
                                "--output-format", "json"))
        if result.get("status") != "Accepted":
            raise Error("Apple did not accept the image. Review the submission in notarytool.")
        run("/usr/bin/xcrun", "stapler", "staple", image)
        run("/usr/bin/xcrun", "stapler", "validate", image)
    run("/usr/bin/hdiutil", "verify", image)
    run("/usr/bin/codesign", "--verify", "--strict", image)
    digest = hashlib.sha256(image.read_bytes()).hexdigest()
    os.link(image, target)
    with checksum.open("x", encoding="ascii") as output:
        output.write(f"{digest}  {name}\n")
    print(target)


def main():
    args = options()
    if sys.platform != "darwin" or os.getuid() == 0:
        raise Error("Run as a normal macOS user")
    os.umask(0o077)
    ids = pkg.bundle_ids(args.bundle_id)
    profiles, channel = pkg.load_profiles(args, ids)
    if channel != args.channel:
        raise Error("The requested signing channel differs from the Apple profiles")
    if args.check_profiles:
        print("All three signing profiles passed.")
        return
    args.build_dir = args.build_dir.resolve(strict=True)
    dest = args.output_dir.resolve()
    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".installer-", dir=dest) as folder:
        disk, version = stage(Path(folder), args, ids, profiles)
        if args.xcode_archive:
            archive_installer(disk, args, dest)
        publish(disk, args, version)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, Error) as error:
        sys.exit(f"fskit-installer: {error}")
