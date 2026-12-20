#!/usr/bin/env bash
# Gnome_Setup.sh - provisions a fresh Debian/Ubuntu-family desktop running
# GNOME with everything needed for day-to-day development and daily use:
# system updates, core dev tools, a browser, the productivity apps in daily
# rotation, and a few quality-of-life packages.
#
# Why a script instead of a manual checklist: setting up a new machine by
# hand means re-remembering a dozen install commands from memory, forgetting
# one, and ending up with a box that's subtly different from your last one.
# This script IS the checklist, automated and safe to re-run, so "set up a
# new GNOME machine" is one command instead of an afternoon of clicking
# through app stores and copy-pasting install commands.
#
# A few design decisions worth understanding before you edit this file:
#   - Idempotent: every install/config step below checks "is this already
#     done?" before doing anything. That means you can re-run this script
#     any time, after a failure partway through, to pick up a new section
#     someone added later, to catch a machine up that's fallen behind, and
#     it will only do the work that's still actually needed instead of
#     erroring out on things that already exist.
#   - Standalone: this file has no dependencies on the rest of the repo.
#     It doesn't source anything, doesn't read any data files, and doesn't
#     care where it lives on disk. Copy just this one .sh to a machine and
#     run it. Every helper it needs is defined below.
#   - That standalone-ness is deliberate, and it costs something: the
#     general helpers below also appear in the sibling setup scripts, so a
#     fix to one of them has to be made in each script that has it. That
#     trade was made on purpose, reading one file top to bottom is worth
#     more here than never repeating a function. If you change a helper,
#     grep the sibling scripts for the same name.
#
# Usage: ./Gnome_Setup.sh
# Run as your normal user, NOT with sudo, see the EUID check just below for
# why that matters. Individual steps call sudo internally, only for the
# specific commands that actually need root, package installs, writing
# under /etc, and so on.

set -euo pipefail
# -e: stop immediately on any command that fails, instead of plowing ahead
#     with a half-finished setup.
# -u: treat referencing an unset variable as an error, catches typos in
#     variable names before they cause a confusing failure somewhere else.
# -o pipefail: a pipeline (a | b) fails if ANY stage fails, not just the
#     last one, so a failure early in a pipe can't get silently swallowed.

if [[ $EUID -eq 0 ]]; then
    # Running this whole script as root would mean every "user-scoped" step
    # below (npm -g installs, the ~/Dev folder, git clones under $HOME) ends
    # up owned by root instead of you, which is exactly the kind of mess
    # that's annoying to untangle later. Individual commands below call
    # sudo themselves for the specific things that actually need root, so
    # there's no reason to run the whole script elevated.
    echo "[x] Run this script as your normal user, not with sudo. It sudos internally as needed." >&2
    exit 1
fi

TERMINAL_CUSTOMIZATION_REPO="https://github.com/cameronww7/Terminal-Customization"
TERMINAL_CUSTOMIZATION_DIR="/opt/Terminal-Customization"
SUDOERS_DROPIN="/etc/sudoers.d/99-linux-system-setup"

# --- general helpers -------------------------------------------------------
# Everything in this section is distro-agnostic and also appears in
# Fedora_Setup.sh and Kali_Setup.sh. See the note in the header about why
# these are duplicated rather than shared.

# Three log levels, each with its own bracketed tag ([*]/[!]/[x]) so the
# output is easy to scan and easy to grep. Warnings and errors go to stderr,
# not stdout, so redirecting a run's normal output to a log file still lets
# problems show up on the terminal.
log_info()  { printf '\n[*] %s\n' "$*"; }
log_warn()  { printf '\n[!] %s\n' "$*" >&2; }
log_error() { printf '\n[x] %s\n' "$*" >&2; }

# `command -v` checks the current $PATH the same way the shell would when
# you actually run the command, which is what we care about here, not just
# whether a package happens to be installed (a package can be installed
# with its binary somewhere unusual, or a binary can exist without its
# "parent" package being installed at all, e.g. something built from source).
command_exists() {
    command -v "$1" &>/dev/null
}

# Creates /opt as a shared, group-writable (not world-writable) directory so
# later steps can git clone into it without needing sudo for every clone.
# 2775 = rwxrwsr-x: the setgid bit (the leading 2) makes every new file or
# folder created inside /opt inherit /opt's group instead of the creating
# user's default group, so clones made by different tools/steps stay
# consistently group-writable without each one having to set that itself.
# That's the difference between this and a blunt `chmod 777`, which would
# also let any user on the box write here, not just the group we intend.
ensure_opt_dir() {
    if [[ ! -d /opt ]] || [[ "$(stat -c '%a' /opt)" != "2775" ]]; then
        log_info "Preparing /opt (group-writable, setgid)"
        sudo install -d -m 2775 -o "$USER" -g "$(id -gn)" /opt
    fi
}

# Clones a repo if it isn't there yet, or fast-forward pulls it if it is.
# $1 = repo URL, $2 = destination dir.
# --ff-only instead of a plain `git pull` is deliberate: these are tool
# repos we don't expect local changes in. If a fast-forward isn't possible
# (upstream history was rewritten, or someone made local edits by hand),
# this fails loudly instead of silently creating a merge commit or, worse,
# silently overwriting something you meant to keep.
git_clone_or_update() {
    local repo_url="$1" dest_dir="$2"
    if [[ -d "$dest_dir/.git" ]]; then
        log_info "Updating existing clone: $dest_dir"
        git -C "$dest_dir" pull --ff-only
    else
        log_info "Cloning $repo_url -> $dest_dir"
        mkdir -p "$(dirname "$dest_dir")"
        git clone "$repo_url" "$dest_dir"
    fi
}

# Thin, purpose-specific wrapper around git_clone_or_update so the call site
# further down doesn't need to know Terminal-Customization's repo URL or its
# install path, both live in the two constants at the top of this file.
clone_terminal_customization() {
    ensure_opt_dir
    git_clone_or_update "$TERMINAL_CUSTOMIZATION_REPO" "$TERMINAL_CUSTOMIZATION_DIR"
}

# Configures two small sudo quality-of-life settings: pwfeedback (show
# asterisks while typing your password, most distros ship this off by
# default) and a lecture message shown on every sudo call, not just the
# first one per session/machine like sudo's own default behavior.
#
# Why a sudoers.d drop-in instead of editing /etc/sudoers directly: a typo
# in /etc/sudoers itself can leave sudo completely broken for everyone on
# the machine, with no working sudo left to fix sudo with. Drop-in files
# under /etc/sudoers.d/ are included automatically, get validated
# independently (see the visudo -c check below), and if something's wrong
# with this one specifically, it's a single file to delete rather than a
# live edit to a file you really cannot afford to get wrong.
add_sudo_lecture_config() {
    log_info "Configuring sudo pwfeedback + lecture message"

    # The lecture art used to live in lib/sudo_lecture.txt. It's inlined here
    # so this script needs nothing else from the repo. The heredoc is quoted
    # so the shell leaves it alone, and the \033 sequences are literal text
    # at this point, printf %b is what turns them into real escape bytes.
    local lecture_art
    lecture_art="$(cat <<'LECTURE_ART'

     \033[00;32m  \\^V//
     \033[00;33m  |\033[01;37m. \033[01;37m.\033[00;33m|   \033[01;34m I AM (G)ROOT!
     \033[00;32m- \033[00;33m\\ - / \033[00;32m_
     \033[00;33m \\_| |_/
     \033[00;33m   \\ \\
     \033[00;31m __\033[00;33m/\033[00;31m_\033[00;33m/\033[00;31m__
     \033[00;31m|_______|  \033[00;37m With great power comes great responsibility.
     \033[00;31m \\     /   \033[00;37m Use sudo wisely.
     \033[00;31m  \\___/
\033[0m
LECTURE_ART
)"
    printf '%b\n' "$lecture_art" | sudo tee /etc/sudo_lecture.txt >/dev/null

    sudo install -m 0440 /dev/stdin "$SUDOERS_DROPIN" <<-EOF
	Defaults    pwfeedback
	Defaults    lecture=always
	Defaults    lecture_file=/etc/sudo_lecture.txt
	EOF

    # Belt and suspenders: syntax-check the file we just wrote before
    # trusting it. sudo silently ignores an invalid drop-in with just a
    # warning rather than failing outright, so without this check a typo
    # here could sit unnoticed instead of being caught immediately.
    if ! sudo visudo -c -f "$SUDOERS_DROPIN" &>/dev/null; then
        log_error "Generated $SUDOERS_DROPIN failed visudo syntax check, removing it"
        sudo rm -f "$SUDOERS_DROPIN"
        return 1
    fi
}

# Installs snapd if it's not present, then waits for it to be ready. Unlike
# Fedora, Debian/Ubuntu/Kali already ship the /snap -> /var/lib/snapd/snap
# symlink that classic-confinement snaps need to resolve their libraries, so
# there's nothing to link here.
#
# The seed wait matters: a freshly installed snapd needs a moment to finish
# its first-boot "seeding" before it'll accept any install. Skip the wait and
# `snap install` fails outright with "too early for operation, device not yet
# seeded". `snap wait system seed.loaded` blocks until it's safe to proceed,
# and returns immediately if seeding already finished.
# Called internally by snap_install_if_missing, no need to call it directly.
ensure_snapd() {
    if ! command_exists snap; then
        log_info "Installing snapd"
        sudo apt-get install -y snapd
        sudo systemctl enable --now snapd.socket
    fi
    sudo snap wait system seed.loaded
}

# Install path for apps that publish no apt package (see the comment above
# each call site for the per-app reasoning). $1 = snap package name.
# $2 (optional) = the binary name that app's official installer normally puts
# on $PATH, checked first so a copy installed some other way isn't
# duplicated. Note the "already installed" check below queries snapd directly
# (`snap list`) rather than using $2/command_exists for that half of the job:
# a snap's own binary is only added to $PATH via a profile.d script that a
# currently-running shell won't have re-sourced, so command_exists would
# wrongly report "not installed" immediately after a real, successful install
# within the same script run.
snap_install_if_missing() {
    local snap_name="$1" bin_name="${2:-}"
    if [[ -n "$bin_name" ]] && command_exists "$bin_name"; then
        log_info "$bin_name already installed outside snap, skipping $snap_name"
        return
    fi
    ensure_snapd
    if snap list "$snap_name" &>/dev/null; then
        log_info "$snap_name already installed (snap), skipping"
    else
        # --classic: unconfined/full-system-access. Required for the snaps
        # this script installs (snapd refuses a plain confined install for
        # packages that declare classic confinement).
        log_info "Installing $snap_name via snap"
        sudo snap install --classic "$snap_name"
    fi
}

# Pins the given .desktop file IDs to the GNOME Shell dash/favorites,
# alongside whatever's already pinned, instead of replacing the list
# wholesale, so a re-run never duplicates an entry and never removes an app
# you've pinned yourself (Files, a terminal, whatever). $@ = one or more
# .desktop file IDs, e.g. "brave-browser.desktop". The actual ID an app
# ships under isn't a fixed convention across install methods, dnf packages,
# Flatpak, and Snap each name theirs differently for the same app, so every
# call site below was checked against the real installed package instead of
# guessed.
#
# Needs a running GNOME session to do anything, gsettings writes through
# the session's dconf, which needs a session bus. A provisioning run over
# SSH or from a bare TTY before first graphical login won't have one, this
# warns and skips rather than failing the whole script over it, pinning
# favorites is a nice-to-have, not worth aborting a provisioning run for.
pin_gnome_favorites() {
    if ! command_exists gsettings; then
        log_warn "gsettings not found, skipping favorites pinning (no GNOME session?)"
        return
    fi
    if ! gsettings writable org.gnome.shell favorite-apps &>/dev/null; then
        log_warn "No GNOME Shell session detected, skipping favorites pinning"
        return
    fi
    log_info "Pinning to GNOME Shell favorites: $*"
    # Read-modify-write through python3 (already a dependency by this point)
    # rather than parsing gsettings' array syntax in bash, ast.literal_eval
    # handles the quoting/escaping correctly instead of a fragile sed/awk pass.
    python3 - "$@" <<'PYEOF'
import ast
import subprocess
import sys

wanted = sys.argv[1:]
current_raw = subprocess.run(
    ["gsettings", "get", "org.gnome.shell", "favorite-apps"],
    capture_output=True, text=True, check=True,
).stdout.strip()
current = ast.literal_eval(current_raw)

for app in wanted:
    if app not in current:
        current.append(app)

new_raw = "[" + ", ".join(f"'{a}'" for a in current) + "]"
subprocess.run(["gsettings", "set", "org.gnome.shell", "favorite-apps", new_raw], check=True)
PYEOF
}

# Sets Ghostty's starting defaults: the GitHub Dark color theme and a
# 140x40 (columns x rows) startup window size. The theme ships bundled as
# one of Ghostty's own built-in themes (confirmed via `ghostty +list-themes`,
# it's listed under Ghostty's own "resources", not something fetched from a
# third party), so this is all plain config writes, no external theme file
# to download, host, or verify.
#
# Each key is handled independently: a key already present in the config is
# left exactly as it is, and only the missing ones get appended. That way it
# sets the initial defaults without ever clobbering a value picked by hand
# after the fact, and a config that already sets, say, a theme but no window
# size still picks up the window size on a re-run.
configure_ghostty_defaults() {
    local config_dir="$HOME/.config/ghostty" config_file="$HOME/.config/ghostty/config"
    mkdir -p "$config_dir"
    [[ -f "$config_file" ]] || touch "$config_file"

    local key value
    # Parallel arrays rather than an associative array: the write order below
    # should be stable and match the order these are declared in, which bash
    # associative arrays don't guarantee.
    local keys=(theme window-width window-height)
    local values=("GitHub Dark" 140 40)

    local i
    for i in "${!keys[@]}"; do
        key="${keys[$i]}"
        value="${values[$i]}"
        if grep -q "^${key}[[:space:]]*=" "$config_file"; then
            log_info "Ghostty ${key} already set, leaving it alone"
            continue
        fi
        # A hand-edited config whose last line has no trailing newline would
        # otherwise get this appended onto the end of that line, silently
        # corrupting both it and this one.
        if [[ -s "$config_file" && -n "$(tail -c 1 "$config_file")" ]]; then
            printf '\n' >>"$config_file"
        fi
        log_info "Setting Ghostty ${key}: ${value}"
        printf '%s = %s\n' "$key" "$value" >>"$config_file"
    done
}

# Offers to reboot once everything else is done. Genuinely worth asking for,
# not just a nicety: kernel/systemd updates from the "update" steps in this
# script don't take effect until reboot, new group memberships need a fresh
# login session to apply, and the sudoers changes made by
# add_sudo_lecture_config are the kind of thing you want to confirm actually
# took effect cleanly.
confirm_reboot_prompt() {
    local reply
    # Lets a non-interactive or chained run (CI, a provisioning tool calling
    # this script for you) skip the interactive prompt and just reboot.
    if [[ "${AUTO_REBOOT:-}" == "yes" ]]; then
        log_info "AUTO_REBOOT=yes set, rebooting now"
        sudo reboot
        return
    fi

    if [[ ! -t 0 ]]; then
        log_warn "Setup finished. Non-interactive shell detected, skipping reboot prompt. Reboot manually when convenient."
        return
    fi

    read -r -p $'\nSetup finished. Reboot now? [y/N] ' reply
    case "$reply" in
        [yY]|[yY][eE][sS]) sudo reboot ;;
        *) log_info "Skipping reboot. Remember to reboot before relying on all changes." ;;
    esac
}

# --- apt-specific idempotency helpers -------------------------------------
# These four helpers are how every apt-based install below stays idempotent
# and secure. Read through them once, everything past this point is just
# these four functions called over and over with different arguments.

# Installs whichever of the given packages aren't already installed,
# skipping the ones dpkg already knows about. $@ = package names.
# Batches everything into a single apt-get install call instead of one call
# per package: apt resolves shared dependencies once instead of repeatedly,
# and you get one transaction in the apt history instead of a dozen.
apt_install_if_missing() {
    local missing=()
    for pkg in "$@"; do
        dpkg -s "$pkg" &>/dev/null || missing+=("$pkg")
    done
    if ((${#missing[@]})); then
        log_info "Installing: ${missing[*]}"
        sudo apt-get install -y "${missing[@]}"
    else
        log_info "Already installed, skipping: $*"
    fi
}

# Adds a third-party apt repo's signing key as an ascii-armored (.asc/.gpg
# --armor) key, the format most vendors publish. $1 = key URL, $2 =
# destination keyring path.
#
# Why not apt-key: apt-key is deprecated and, more importantly, was a
# security footgun, every key it held was trusted for every repo on the
# system, so one compromised or malicious repo's key could vouch for
# packages from any other repo too. The modern approach (used by every
# apt_add_keyring_*/apt_add_source_list pair below) puts each vendor's key
# in its own file and references it explicitly via signed-by= in that one
# repo's source line, so a key only ever vouches for the repo it belongs to.
apt_add_keyring_asc() {
    local key_url="$1" keyring="$2"
    if [[ ! -f "$keyring" ]]; then
        log_info "Adding keyring: $keyring"
        curl -fsSL "$key_url" | gpg --dearmor | sudo tee "$keyring" >/dev/null
    fi
}

# Same idea as apt_add_keyring_asc, but for vendors that publish their key
# already in gpg's binary format, no `gpg --dearmor` conversion needed, just
# download it straight to the keyring path. $1 = key URL, $2 = destination
# keyring path.
apt_add_keyring_bin() {
    local key_url="$1" keyring="$2"
    if [[ ! -f "$keyring" ]]; then
        log_info "Adding keyring: $keyring"
        sudo curl -fsSLo "$keyring" "$key_url"
    fi
}

# Writes a one-line apt source file if it doesn't already contain the given
# deb line, then refreshes apt so the new repo is usable right away. $1 =
# sources.list.d file, $2 = deb line (normally including a
# signed-by=<keyring path> pointing at whatever apt_add_keyring_* wrote).
# Written by hand instead of using `add-apt-repository`: that tool doesn't
# handle custom signed-by lines well and would pull in
# software-properties-common as a dependency just for this, a plain file
# write does the same job with nothing extra needed.
apt_add_source_list() {
    local list_file="$1" deb_line="$2"
    if [[ ! -f "$list_file" ]] || ! grep -qF "$deb_line" "$list_file"; then
        log_info "Adding apt source: $list_file"
        echo "$deb_line" | sudo tee "$list_file" >/dev/null
        sudo apt-get update
    fi
}

# For apps that only ship a bare .deb file with no apt repo behind it at
# all (Discord below). Downloads to a temp file and installs with
# apt-get, not dpkg -i, on purpose: apt-get install on a local .deb path
# still resolves and installs any missing dependencies automatically, while
# `dpkg -i` alone would leave the package half-broken and require a
# separate `apt --fix-broken install` afterward. $1 = dpkg package name to
# check, $2 = .deb download URL.
apt_install_deb_url_if_missing() {
    local pkg="$1" url="$2" tmp_deb
    if dpkg -s "$pkg" &>/dev/null; then
        log_info "$pkg already installed, skipping"
        return
    fi
    tmp_deb="$(mktemp --suffix=.deb)"
    log_info "Downloading $pkg from $url"
    # No -s here on purpose, unlike the small keyring downloads elsewhere in
    # this file: Discord's .deb file is large enough (tens to
    # ~100+ MB) that a silent download can sit there for a while with
    # nothing on screen. --progress-bar keeps a live download indicator
    # visible instead.
    curl -f --progress-bar -Lo "$tmp_deb" "$url"
    sudo apt-get install -y "$tmp_deb"
    rm -f "$tmp_deb"
}

# ---------------------------------------------------------------------------
# 1. System update
# ---------------------------------------------------------------------------
# Always do this first. Updating and upgrading before installing anything
# new means every step below is working against current package metadata
# and current versions, instead of fighting a stale cache or installing on
# top of an already-outdated base system.
log_info "System update"
sudo apt-get update
sudo apt-get upgrade -y
sudo apt-get autoremove -y

# ---------------------------------------------------------------------------
# 2. Base dev tools
# ---------------------------------------------------------------------------
# The baseline every other step, and honestly most day-to-day work, ends up
# assuming exists: a compiler toolchain, Python, git, and the headers a lot
# of pip packages need to build native extensions against (libpcap-dev in
# particular is a common one for anything touching packet capture).
log_info "Base dev tools"
apt_install_if_missing curl git perl python3 python3-pip build-essential manpages-dev libpcap-dev

# ---------------------------------------------------------------------------
# 3. Browsers
# ---------------------------------------------------------------------------
log_info "Brave browser"
apt_add_keyring_bin "https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg" /usr/share/keyrings/brave-browser-archive-keyring.gpg
apt_add_source_list /etc/apt/sources.list.d/brave-browser-release.list \
    "deb [signed-by=/usr/share/keyrings/brave-browser-archive-keyring.gpg] https://brave-browser-apt-release.s3.brave.com/ stable main"
apt_install_if_missing brave-browser

# ---------------------------------------------------------------------------
# 4. Productivity apps
# ---------------------------------------------------------------------------
# The apps installed on every machine of mine, day one. Notice the install
# method isn't identical line to line, that's not inconsistency, it's each
# app using whichever method its own vendor actually supports well: a real
# signed apt repo where one exists (Slack, VS Code, Spotify, Signal), a bare
# .deb with no repo behind it at all when that's all the vendor ships
# (Discord), and ProtonVPN's own special case just below (a bootstrap
# package that adds a repo, rather than being the app itself). Follow which
# helper each block below actually calls to see which category it falls
# into.
log_info "Discord (official .deb, no vendor checksum or signature published anywhere for it, TLS transport is the ceiling of verification available here, confirmed directly, not assumed)"
apt_install_deb_url_if_missing discord "https://discord.com/api/download?platform=linux&format=deb"

log_info "Slack"
apt_add_keyring_asc "https://packagecloud.io/slacktechnologies/slack/gpgkey" /usr/share/keyrings/slack-archive-keyring.gpg
apt_add_source_list /etc/apt/sources.list.d/slack.list \
    "deb [signed-by=/usr/share/keyrings/slack-archive-keyring.gpg] https://packagecloud.io/slacktechnologies/slack/debian/ jessie main"
apt_install_if_missing slack-desktop

log_info "Visual Studio Code"
apt_add_keyring_asc "https://packages.microsoft.com/keys/microsoft.asc" /usr/share/keyrings/packages.microsoft.gpg
apt_add_source_list /etc/apt/sources.list.d/vscode.list \
    "deb [arch=amd64 signed-by=/usr/share/keyrings/packages.microsoft.gpg] https://packages.microsoft.com/repos/vscode stable main"
apt_install_if_missing code

log_info "ProtonVPN"
# Doesn't use apt_install_deb_url_if_missing like the others above: the
# downloaded .deb only bootstraps ProtonVPN's own apt repo, it isn't the app
# itself, so "already done" has to mean "the repo file exists" instead of
# "the dpkg package is installed". The actual app installs on the next line.
PROTONVPN_KEYRING="/usr/share/keyrings/protonvpn-stable-archive-keyring.gpg"
if [[ ! -f /etc/apt/sources.list.d/protonvpn-stable.list ]]; then
    proton_deb="$(mktemp --suffix=.deb)"
    curl -fsSLo "$proton_deb" "https://repo.protonvpn.com/debian/dists/stable/main/binary-all/protonvpn-stable-release_1.0.8_all.deb"
    sudo apt-get install -y "$proton_deb"
    sudo apt-get update
    rm -f "$proton_deb"

    # The bootstrap package silently drops its own keyring via its postinst
    # script rather than this script importing a key it chose itself, so
    # verify what actually landed matches ProtonVPN's own published key
    # instead of trusting that postinst blindly. Fetched fresh here, not
    # hardcoded, so this keeps working automatically if ProtonVPN ever
    # rotates the key.
    expected_fpr="$(curl -fsSL https://repo.protonvpn.com/debian/public_key.asc | gpg --with-colons --with-fingerprint --show-keys 2>/dev/null | awk -F: '/^fpr:/ {print $10; exit}')"
    actual_fpr="$(gpg --with-colons --with-fingerprint --show-keys "$PROTONVPN_KEYRING" 2>/dev/null | awk -F: '/^fpr:/ {print $10; exit}')"
    if [[ -z "$expected_fpr" || "$expected_fpr" != "$actual_fpr" ]]; then
        log_error "ProtonVPN keyring ($PROTONVPN_KEYRING) does not match ProtonVPN's published key, aborting rather than trusting an unverified repo"
        exit 1
    fi
fi
apt_install_if_missing proton-vpn-gnome-desktop

log_info "Spotify"
apt_add_keyring_asc "https://download.spotify.com/debian/pubkey_5E3C45D7B312C643.gpg" /usr/share/keyrings/spotify.gpg
apt_add_source_list /etc/apt/sources.list.d/spotify.list \
    "deb [signed-by=/usr/share/keyrings/spotify.gpg] https://repository.spotify.com stable non-free"
apt_install_if_missing spotify-client

log_info "Signal"
apt_add_keyring_asc "https://updates.signal.org/desktop/apt/keys.asc" /usr/share/keyrings/signal-desktop-keyring.gpg
apt_add_source_list /etc/apt/sources.list.d/signal-xenial.list \
    "deb [arch=amd64 signed-by=/usr/share/keyrings/signal-desktop-keyring.gpg] https://updates.signal.org/desktop/apt xenial main"
apt_install_if_missing signal-desktop

log_info "Claude Code"
apt_install_if_missing nodejs npm
# Claude Code isn't distributed via apt, it's an npm global install, so it
# gets its own command_exists check rather than going through
# apt_install_if_missing like everything else in this section. Checking
# explicitly (instead of just always running npm install -g, which would
# also work but re-runs unnecessarily) keeps the "already done, skip it"
# behavior consistent with every other step in this script, and the log
# message tells you the update command since there's no apt upgrade path
# that would catch this one.
#
# Deliberately not run under sudo: a plain `sudo npm install -g` would run
# any postinstall/lifecycle script in this package, or anything in its
# dependency tree, as root, more privilege than an npm install actually
# needs. Pointing npm's global prefix at a directory this user owns means
# `npm install -g` never needs root, for this package or any future one.
# The PATH addition goes through an /etc/profile.d drop-in, the same
# mechanism ensure_snapd already uses for snap binaries, rather than editing
# ~/.bashrc/~/.zshrc directly, since shell customization is
# Terminal-Customization's job, not this script's.
NPM_GLOBAL_DIR="$HOME/.npm-global"
mkdir -p "$NPM_GLOBAL_DIR"
npm config set prefix "$NPM_GLOBAL_DIR"
if [[ ! -f /etc/profile.d/npm-global-path.sh ]]; then
    log_info "Adding npm global bin to PATH (system-wide, /etc/profile.d)"
    echo 'export PATH="$HOME/.npm-global/bin:$PATH"' | sudo tee /etc/profile.d/npm-global-path.sh >/dev/null
fi
export PATH="$NPM_GLOBAL_DIR/bin:$PATH"
if ! command_exists claude; then
    npm install -g @anthropic-ai/claude-code
else
    log_info "Claude Code already installed (run 'npm update -g @anthropic-ai/claude-code' to update)"
fi

# ---------------------------------------------------------------------------
# 5. Quality-of-life tools
# ---------------------------------------------------------------------------
# Small utilities that make the box nicer to actually live in day to day: a
# lightweight text editor for quick edits, better process/disk visibility
# than the bare coreutils give you, a friendlier pager, two terminal
# emulators, and enough of an office suite to open something someone
# emails you without reaching for another machine.
log_info "Quality-of-life tools"
apt_install_if_missing gedit tree htop glances most libreoffice terminator

# Ghostty doesn't publish a .deb or an apt repo, and despite reserving a
# Flathub app id (com.mitchellh.ghostty), it was never actually published
# there either, confirmed directly: that app id 404s on Flathub and its
# search returns nothing. Every remaining Linux option ghostty.org itself
# lists is a third-party "Community Binary" it explicitly warns carries
# tampering risk, "not official packages... implicitly accept the risk of a
# third party", except Snap: ghostty.org states the Snap build itself runs
# through Ghostty's own CI, not a stranger's. That's the one used here.
log_info "Ghostty (no apt package, no real Flatpak, using Snap)"
snap_install_if_missing ghostty ghostty
configure_ghostty_defaults

# ---------------------------------------------------------------------------
# 6. Pin favorites
# ---------------------------------------------------------------------------
# Pins the key daily-driver apps to the GNOME Shell dash, alongside
# whatever's already pinned there, rather than replacing the list outright.
# Each .desktop ID below was checked against the actual installed package,
# not guessed, apt/dnf packages, Flatpak, and Snap each name their .desktop
# file differently for the same app: Discord's official .deb registers
# discord.desktop, Slack's apt package registers slack.desktop, ProtonVPN's
# meta-package pulls in proton-vpn-gtk-app which registers
# proton.vpn.app.gtk.desktop, and Ghostty via Snap registers
# ghostty_ghostty.desktop, snapd's own naming convention
# (<snap-name>_<app-name>.desktop), not a plain ghostty.desktop.
log_info "Pinning key apps to GNOME favorites"
pin_gnome_favorites \
    brave-browser.desktop \
    ghostty_ghostty.desktop \
    discord.desktop \
    slack.desktop \
    spotify.desktop \
    proton.vpn.app.gtk.desktop \
    signal-desktop.desktop \
    code.desktop

# ---------------------------------------------------------------------------
# 7. Terminal customization
# ---------------------------------------------------------------------------
# Only clones the repo here, deliberately doesn't run or configure anything
# from it. Shell prompt/plugin setup is a matter of personal taste that
# changes far more often than a system provisioning script should, keeping
# that logic in its own repo means updating your shell config never
# requires touching (or re-running) this script. See that repo's own
# README for how to actually apply it once it's cloned.
log_info "Terminal customization"
clone_terminal_customization

# ---------------------------------------------------------------------------
# 8. ~/Dev folder
# ---------------------------------------------------------------------------
# A blank slate for your own projects. Deliberately separate from /opt
# (reserved for the tool installs this script itself manages), so nothing
# you create here is ever at risk of being touched by a future re-run.
log_info "Dev folder"
mkdir -p "$HOME/Dev"

# ---------------------------------------------------------------------------
# 9. Sudo lecture / pwfeedback
# ---------------------------------------------------------------------------
# See add_sudo_lecture_config further up for what this actually configures
# and why it's done as a sudoers.d drop-in.
add_sudo_lecture_config

# ---------------------------------------------------------------------------
# 10. Final update pass
# ---------------------------------------------------------------------------
# Runs again at the end, not just at the start, because several steps above
# added new apt repos. Those repos' own packages (and anything else that
# became available in the meantime) wouldn't be picked up by the update at
# the top of this script, catching it now means the very first `apt
# upgrade` you run by hand after this finishes isn't a surprisingly large one.
log_info "Final update pass"
sudo apt-get update
sudo apt-get upgrade -y
sudo apt-get autoremove -y

# ---------------------------------------------------------------------------
# 11. Reboot prompt
# ---------------------------------------------------------------------------
# See confirm_reboot_prompt further up for why a reboot is actually worth
# offering here rather than just ending the script.
confirm_reboot_prompt
