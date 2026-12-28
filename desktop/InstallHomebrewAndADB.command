#!/bin/bash
# Interactive, optional setup. The user starts this from DroidBridge and
# authorizes the official Homebrew installer in Terminal.
set -euo pipefail

if [[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 || "$(/usr/sbin/sysctl -n sysctl.proc_translated 2>/dev/null || true)" == 1 ]]; then
    if [[ "$(/usr/bin/uname -m)" != arm64 ]]; then
        exec /usr/bin/arch -arm64 /bin/bash "$0"
    fi
    brew_path=/opt/homebrew/bin/brew
else
    brew_path=/usr/local/bin/brew
fi

echo "DroidBridge — optional Homebrew and Android platform-tools setup"
echo "Homebrew's official installer may request administrator authorization and Apple's developer tools."
echo "DroidBridge does not collect your password or change your shell profile."
printf "Continue with Homebrew and ADB installation? [y/N] "
read -r answer
case "$answer" in y|Y|yes|Yes|YES) ;; *) echo "Cancelled. Return to DroidBridge for manual setup."; exit 0 ;; esac

if [[ ! -x "$brew_path" ]]; then
    installer="$(/usr/bin/mktemp -t droidbridge-homebrew)"
    trap '/bin/rm -f "$installer"' EXIT
    /usr/bin/curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh -o "$installer"
    unset NONINTERACTIVE CI
    /bin/bash "$installer"
fi
if [[ ! -x "$brew_path" ]]; then
    echo "Homebrew was not found at $brew_path. Return to DroidBridge to retry or use the official platform-tools download."
    exit 1
fi

HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ANALYTICS=1 \
    "$brew_path" install --cask android-platform-tools
echo "Platform-tools installation finished. Return to DroidBridge; it will check for ADB automatically."
