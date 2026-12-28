# SPDX-License-Identifier: CDDL-1.0

import subprocess
import sys


installer = sys.argv[1]


def invoke(status, *arguments):
    result = subprocess.run(
        [installer, *arguments], capture_output=True, encoding="utf-8", timeout=10,
    )
    assert result.returncode == status, (arguments, result.returncode, result.stdout, result.stderr)
    return result


help_result = invoke(0, "--help")
assert not help_result.stderr, help_result.stderr
for usage in (
    "OpenZFSInstaller [", "--help, -h", "--check [--language de|en|fr|es]",
    "--install", "--verify-extension", "--enable-access",
):
    assert usage in help_result.stdout, (usage, help_result.stdout)

short_help = invoke(0, "-h")
assert not short_help.stderr and short_help.stdout == help_result.stdout, short_help

for arguments in (
    ("--unknown",),
    ("install",),
    ("",),
    ("--help", "--check"),
    ("-h", "extra"),
    ("--check", "--language"),
    ("--check", "--language", "it"),
    ("--check", "--language", "de", "extra"),
    ("--check", "--install"),
    ("--install", "extra"),
    ("--verify-extension", "extra"),
    ("--enable-access", "extra"),
    ("-psn_0_invalid",),
    ("-psn_0_12345", "--help"),
):
    result = invoke(2, *arguments)
    assert not result.stdout, (arguments, result.stdout)
    assert result.stderr.endswith("\n\n" + help_result.stdout), (arguments, result.stderr)
    diagnostic = result.stderr.splitlines()[0]
    for argument in arguments:
        assert f'"{argument}"' in diagnostic, (arguments, diagnostic)

# The suite builds a standalone executable without an installer bundle. Both
# read-only commands must report the missing bundle metadata before any OS query.
configuration_errors = {
    "de": "Die Installer-Konfiguration ist unvollständig.",
    "en": "The installer configuration is incomplete.",
    "fr": "La configuration du programme d’installation est incomplète.",
    "es": "La configuración del instalador está incompleta.",
}
for command in ("--check", "--verify-extension"):
    result = invoke(1, command)
    assert not result.stdout and result.stderr.rstrip() in configuration_errors.values(), result

for language, message in configuration_errors.items():
    result = invoke(1, "--check", "--language", language)
    assert not result.stdout and result.stderr == message + "\n", result

print("Installer argument dispatch tests passed.")
