#!/usr/bin/env bash
# Fedora_Setup.sh - provisions a fresh Fedora desktop running GNOME with
# everything needed for day-to-day development and daily use: system
# updates, core dev tools, a browser, the productivity apps in daily
# rotation, and a few quality-of-life packages.
#
# This script mirrors Gnome_Setup.sh section-for-section on purpose, same
# machine role, same install order, same reasoning behind every decision,
# just through dnf/rpm instead of apt/deb because that's what Fedora uses.
# If you're editing one of these two scripts, check whether the same change
# makes sense in the other one too, and if you're trying to understand why
# something here is done a certain way, Gnome_Setup.sh's comments likely
# already explain the apt-world equivalent of the same reasoning.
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
#     helpers below also appear in Gnome_Setup.sh and Kali_Setup.sh, so a
#     fix to one of them has to be made in each script that has it. That
#     trade was made on purpose, reading one file top to bottom is worth
#     more here than never repeating a function. If you change a helper,
#     grep the sibling scripts for the same name.
#
# Usage: ./Fedora_Setup.sh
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
# Gnome_Setup.sh and Kali_Setup.sh. See the note in the header about why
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

# Installs flatpak itself if it's not present, then adds the Flathub remote
# if it's missing. Flathub specifically, rather than some other flatpak
# remote, because it's the de facto default: it's where nearly every app
# that publishes a flatpak actually publishes it, and it's the one every
# flatpak_install_if_missing call in this script assumes exists.
# Called internally by flatpak_install_if_missing, no need to call this one
# directly.
ensure_flatpak_flathub() {
    command_exists flatpak || {
        log_info "Installing flatpak"
        sudo dnf install -y flatpak
    }
    if ! flatpak remote-list 2>/dev/null | grep -q '^flathub'; then
        log_info "Adding Flathub remote"
        sudo flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
    fi
}

# Fallback install path for apps that don't publish a native dnf package for
# Fedora (checked case by case in each caller, search this file for "Flatpak"
# to see exactly which apps and why).
# $1 = flatpak app id. $2 (optional) = the binary name that app's official
# installer normally puts on $PATH (e.g. "discord", "slack"). When given,
# checked via command_exists first so a copy installed some other way (the
# vendor's own .rpm, a manual download, a snap) is recognized instead of
# Flatpak installing a second, separate copy alongside it. A flatpak install
# exports its own launcher through flatpak, not onto $PATH, so this check
# and the flatpak-list check below don't overlap or double-count.
flatpak_install_if_missing() {
    local app_id="$1" bin_name="${2:-}"
    if [[ -n "$bin_name" ]] && command_exists "$bin_name"; then
        log_info "$bin_name already installed outside flatpak, skipping $app_id"
        return
    fi
    ensure_flatpak_flathub
    if flatpak list --app --columns=application 2>/dev/null | grep -qxF "$app_id"; then
        log_info "$app_id already installed (flatpak), skipping"
    else
        log_info "Installing $app_id via flatpak"
        sudo flatpak install -y flathub "$app_id"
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

# --- dnf-specific idempotency helpers --------------------------------------
# These four helpers are how every dnf-based install below stays idempotent.
# Read through them once, everything past this point is just these four
# functions called over and over with different arguments, the same
# structure as the apt helpers in Gnome_Setup.sh, adapted to dnf/rpm.

# Installs whichever of the given packages aren't already installed,
# skipping the ones rpm already knows about. $@ = package names.
# Batches everything into a single dnf install call instead of one call per
# package: dnf resolves shared dependencies once instead of repeatedly, and
# you get one transaction instead of a dozen.
dnf_install_if_missing() {
    local missing=()
    for pkg in "$@"; do
        rpm -q "$pkg" &>/dev/null || missing+=("$pkg")
    done
    if ((${#missing[@]})); then
        log_info "Installing: ${missing[*]}"
        sudo dnf install -y "${missing[@]}"
    else
        log_info "Already installed, skipping: $*"
    fi
}

# Installs a dnf "group" (a bundle of related packages dnf tracks as a
# single unit, like Development Tools below). $1 = group ID, the short
# kebab-case identifier (e.g. "development-tools"), NOT the display name
# ("Development Tools") shown by `dnf group list`. Confirmed by testing
# directly: dnf5's `group install` subcommand only resolves by ID, unlike
# dnf4's `groupinstall`, which matched on the display name. Passing the
# display name fails outright with "No match for argument", it doesn't
# fall back to a fuzzy/name match.
#
# Unlike dnf_install_if_missing, there's no separate "already installed?"
# pre-check here, on purpose, after two rounds of trying to add one: a
# `dnf group list --installed | grep` pre-check isn't actually cheap (it
# still needs a full repo metadata reload, the same "Updating and loading
# repositories..." step any dnf command pays for), so it bought nothing
# over just running the real install, and its own status output was
# getting silently swallowed by the pipe into grep, which is exactly the
# kind of unexplained silent pause that looks like a hang. Confirmed by
# testing directly that it's also not reliable: it reported a group as
# not-installed when it actually already was. `dnf group install` is
# already idempotent on its own, running it against an already-installed
# group just prints "Group ... is already installed" / "Nothing to do."
# and exits 0, with normal visible dnf output the whole time, so it's
# simpler and more honest to just always call it.
# Uses the space-separated "group install" subcommand form rather than the
# older concatenated "groupinstall", since dnf5 (the default on modern
# Fedora, where plain `dnf` IS dnf5) dropped the concatenated form entirely.
# "group install" works on both dnf5 and legacy dnf4.
dnf_group_install() {
    local group="$1"
    log_info "Installing group: $group"
    sudo dnf group install -y "$group"
}

# For apps distributed as a standalone rpm URL rather than through a repo
# (the ProtonVPN bootstrap package below). Just hands the URL straight to
# dnf rather than downloading it manually first, dnf can install directly
# from a URL and will resolve and pull in any dependencies that rpm needs
# on its own. $1 = package name to check, $2 = rpm URL, $3
# (optional) = the vendor's public GPG key URL.
#
# $3 matters more than it looks: ProtonVPN's rpm actually is signed,
# confirmed directly with `rpm -K` against the real downloaded file, but
# without $3 the signing key was never imported, so dnf/rpm had no way to
# check that signature and silently installed it unverified every run.
# Importing the real key first (confirmed against ProtonVPN's own
# published key URL, fingerprint matches what the downloaded rpm is
# actually signed with) turns this into a real verified install instead
# of a blind-trust one, `rpm -K` flips from
# "SIGNATURES NOT OK" to "digests signatures OK" once the key's imported.
dnf_install_rpm_url_if_missing() {
    local pkg="$1" url="$2" gpgkey_url="${3:-}"
    if rpm -q "$pkg" &>/dev/null; then
        log_info "$pkg already installed, skipping"
        return
    fi
    if [[ -n "$gpgkey_url" ]]; then
        log_info "Importing signing key for $pkg"
        sudo rpm --import "$gpgkey_url"
    fi
    log_info "Installing $pkg from $url"
    sudo dnf install -y "$url"
}

# Enables a Fedora COPR (Cool Other Package Repo) if it isn't already
# enabled. A COPR is Fedora Project infrastructure (builds run on Fedora's
# own COPR build servers, from a public, inspectable spec, GPG-signed with
# a COPR-issued per-project key), but it's still an individual's personal
# repo, not reviewed or held to any quality/security bar by Fedora itself,
# explicitly disclaimed in COPR's own FAQ. Lower-trust than an official
# Fedora or RPM Fusion repo, or even a vendor's own official repo, treat it
# accordingly, this is the one place in this script that reaches for one,
# and only after confirming directly that nothing higher in the chain (an
# official repo, RPM Fusion, Flathub) actually has the package. $1 = COPR
# name in owner/project form (e.g. "scottames/ghostty").
dnf_copr_enable_if_missing() {
    local copr="$1" repo_file
    repo_file="/etc/yum.repos.d/_copr:copr.fedorainfracloud.org:${copr/\//:}.repo"
    if [[ -f "$repo_file" ]]; then
        log_info "COPR already enabled, skipping: $copr"
        return
    fi
    log_info "Enabling COPR (community-maintained, lower-trust than official repos): $copr"
    sudo dnf copr enable -y "$copr"
}

# Writes a .repo file under /etc/yum.repos.d/ if one doesn't already exist
# at that path, importing the vendor's gpg key first so dnf trusts packages
# from it. This is dnf's equivalent of Gnome_Setup.sh's
# apt_add_keyring_*/apt_add_source_list pair, one function instead of two
# because dnf's repo file format bundles the key reference and repo
# metadata together, there's no separate apt-style keyring file to manage.
# $1 = /etc/yum.repos.d/*.repo path, $2 = repo file contents, $3 = gpg key
# URL to import.
dnf_write_repo_if_absent() {
    local repo_file="$1" content="$2" gpgkey_url="$3"
    if [[ -f "$repo_file" ]]; then
        log_info "Repo already present: $repo_file"
        return
    fi
    log_info "Adding dnf repo file: $repo_file"
    sudo rpm --import "$gpgkey_url"
    echo "$content" | sudo tee "$repo_file" >/dev/null
    # -y matters here specifically, not just for consistency with every
    # other dnf call in this script: dnf5 does its own separate key-trust
    # check for repo_gpgcheck (verifying repomd.xml itself, on top of the
    # rpm --import above, which only covers individual package signatures),
    # and re-fetches/imports the key from the repo's own gpgkey= URL to do
    # it. Without -y, dnf5 prints "Signing key not found" and waits on a
    # y/N import prompt that never gets an answer in a non-interactive run,
    # confirmed by reproducing it directly: the exact same repo config
    # succeeds immediately once -y is present.
    sudo dnf makecache -y
}

# ---------------------------------------------------------------------------
# 1. System update
# ---------------------------------------------------------------------------
# Always do this first. Updating and upgrading before installing anything
# new means every step below is working against current package metadata
# and current versions, instead of fighting a stale cache or installing on
# top of an already-outdated base system. --refresh forces dnf to actually
# re-check upstream metadata instead of trusting whatever it last cached.
log_info "System update"
sudo dnf upgrade --refresh -y
sudo dnf autoremove -y

# ---------------------------------------------------------------------------
# 2. Base dev tools
# ---------------------------------------------------------------------------
# The baseline every other step, and honestly most day-to-day work, ends up
# assuming exists: a compiler toolchain (the Development Tools group,
# Fedora's equivalent of Debian's build-essential), Python, git, and the
# headers a lot of pip packages need to build native extensions against
# (libpcap-devel in particular is a common one for anything touching packet
# capture).
log_info "Base dev tools"
dnf_install_if_missing curl git perl python3 python3-pip man-pages libpcap-devel
dnf_group_install "development-tools"

# ---------------------------------------------------------------------------
# 3. Browsers
# ---------------------------------------------------------------------------
log_info "Brave browser"
dnf_write_repo_if_absent /etc/yum.repos.d/brave-browser.repo \
"[brave-browser]
name=Brave Browser
baseurl=https://brave-browser-rpm-release.s3.brave.com/x86_64/
enabled=1
gpgcheck=1
gpgkey=https://brave-browser-rpm-release.s3.brave.com/brave-core.asc" \
"https://brave-browser-rpm-release.s3.brave.com/brave-core.asc"
dnf_install_if_missing brave-browser

# ---------------------------------------------------------------------------
# 4. Productivity apps
# ---------------------------------------------------------------------------
# Same app list as Gnome_Setup.sh, but Fedora's ecosystem doesn't have an
# official rpm/dnf-repo option for every one of them, so the install method
# splits into three trust tiers here, in priority order, dnf/RPM Fusion
# first, Flatpak second, Snap/COPR only when neither above has it, a raw
# binary/script never (nothing below needs one):
#   - A real vendor-published dnf repo (Brave, VS Code, and ProtonVPN's own
#     bootstrap repo below). Not Fedora's own repos and not RPM Fusion, but
#     the vendor's own signed infrastructure, still meaningfully different
#     from, and more trustworthy than, an individual's unreviewed COPR.
#   - A signed rpm from a direct URL when that's all the vendor ships
#     (ProtonVPN's bootstrap package), the signing key is imported and
#     verified first, see dnf_install_rpm_url_if_missing's $3 above,
#     confirmed directly with `rpm -K` that it's genuinely signed and
#     that this is the vendor's real key.
#   - Flatpak/Flathub for apps with no native Fedora package at all
#     (Discord, Slack, Spotify, Signal). Checked each one's actual
#     manifest via Flathub's API (not assumed): none request the broad
#     --filesystem=host grant, but Discord, Slack, and Signal do request
#     --device=all (full device access, reasonable for apps doing
#     voice/video/screen-share, still worth knowing it's not a narrow
#     grant), and Discord's sockets list plain "x11" alongside "wayland"
#     rather than the safer "fallback-x11" the other three use, meaning it
#     can always reach X11 even under Wayland. Real sandboxing, not
#     equivalent to a native package's unrestricted access, but not a
#     rubber stamp either, know what's actually granted before calling
#     Flatpak "the safe choice."
log_info "Discord (no official rpm, using Flatpak, requests --device=all + unrestricted x11)"
flatpak_install_if_missing com.discordapp.Discord discord

log_info "Slack (no stable versioned rpm URL from Slack, using Flatpak, requests --device=all)"
flatpak_install_if_missing com.slack.Slack slack

log_info "Visual Studio Code"
dnf_write_repo_if_absent /etc/yum.repos.d/vscode.repo \
"[code]
name=Visual Studio Code
baseurl=https://packages.microsoft.com/yumrepos/vscode
enabled=1
gpgcheck=1
gpgkey=https://packages.microsoft.com/keys/microsoft.asc" \
"https://packages.microsoft.com/keys/microsoft.asc"
dnf_install_if_missing code

log_info "ProtonVPN"
# Two-step install: the rpm below only bootstraps ProtonVPN's own dnf repo,
# it isn't the app itself (dnf_install_rpm_url_if_missing checks for the
# protonvpn-stable-release package, not proton-vpn-gnome-desktop). The
# check-update --refresh forces dnf to pick up that new repo's metadata
# immediately, otherwise the dnf_install_if_missing call below could still
# be looking at stale cache and fail to find the actual app package.
fedora_ver="$(rpm -E %fedora)"
dnf_install_rpm_url_if_missing protonvpn-stable-release \
    "https://repo.protonvpn.com/fedora-${fedora_ver}-stable/protonvpn-stable-release/protonvpn-stable-release-1.0.4-1.noarch.rpm" \
    "https://repo.protonvpn.com/fedora-${fedora_ver}-stable/public_key.asc"
log_info "Refreshing package metadata for the new ProtonVPN repo"
# Not silenced with &>/dev/null on purpose: this hits every enabled repo
# over the network, not just ProtonVPN's, so it can take a real few
# seconds, and with output fully suppressed there'd be nothing on screen
# the whole time it's running. || true is still needed either way: exit
# code 100 here just means "updates are available", a normal outcome, not
# a failure, and set -e would otherwise treat it as one.
sudo dnf check-update --refresh || true
dnf_install_if_missing proton-vpn-gnome-desktop

# Best-scoped Flatpak of the four in this section: devices is just "dri"
# (GPU access, not full device access), filesystem grants are read-only
# and limited to Music/Pictures, and it uses the safer "fallback-x11"
# socket instead of unconditional x11.
log_info "Spotify (no official Fedora repo, using Flatpak, narrowly scoped permissions)"
flatpak_install_if_missing com.spotify.Client spotify

log_info "Signal (no official rpm, using Flatpak - Signal-cooperative on Flathub, requests --device=all)"
flatpak_install_if_missing org.signal.Signal signal-desktop

log_info "Claude Code"
dnf_install_if_missing nodejs npm
# Claude Code isn't distributed via dnf, it's an npm global install, so it
# gets its own command_exists check rather than going through
# dnf_install_if_missing like everything else in this section. Checking
# explicitly (instead of just always running npm install -g, which would
# also work but re-runs unnecessarily) keeps the "already done, skip it"
# behavior consistent with every other step in this script, and the log
# message tells you the update command since there's no dnf upgrade path
# that would catch this one.
if ! command_exists claude; then
    sudo npm install -g @anthropic-ai/claude-code
else
    log_info "Claude Code already installed (run 'sudo npm update -g @anthropic-ai/claude-code' to update)"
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
dnf_install_if_missing gedit tree htop glances most libreoffice terminator

# Ghostty isn't actually in Fedora's official repos or RPM Fusion
# (confirmed directly, `dnf search ghostty` and `dnf list ghostty` both
# come up empty, an earlier version of this comment claimed otherwise and
# was wrong), and it isn't on Flathub either, despite reserving the app id
# com.mitchellh.ghostty for a submission that was never actually
# completed (confirmed directly: that app id 404s on Flathub and its
# search returns nothing).
#
# Following dnf > Flatpak > Snap > raw binary priority, the next thing to
# check before reaching for Snap is a Fedora COPR. scottames/ghostty
# checks out: its packages build on Fedora's own COPR infrastructure (not
# the maintainer's personal machine) from a public spec at
# github.com/scottames/copr, and are signed with a COPR-issued per-project
# key, confirmed directly via COPR's API and by importing and checking
# that key's fingerprint. Still lower-trust than an official repo, Fedora
# explicitly disclaims any quality/security review over COPR contents,
# and unlike Snap here Ghostty's own project doesn't specifically vouch
# for this build the way it does for the Snap's CI provenance, but a
# vetted COPR outranks Snap in the priority order regardless, so that's
# what's used. (For reference: the alternative would've been Snap,
# confinement "classic", i.e. no sandboxing attempted at all, not
# "degraded strict", terminal emulators need classic either way since
# they have to spawn arbitrary shells.)
log_info "Ghostty (no real dnf/RPM-Fusion package, no real Flatpak, using Fedora COPR: lower-trust than official repos)"
dnf_copr_enable_if_missing scottames/ghostty
dnf_install_if_missing ghostty
configure_ghostty_defaults

# ---------------------------------------------------------------------------
# 6. Pin favorites
# ---------------------------------------------------------------------------
# Pins the key daily-driver apps to the GNOME Shell dash, alongside
# whatever's already pinned there, rather than replacing the list outright.
# Each .desktop ID below was checked against the actual installed package,
# not guessed, dnf and Flatpak name their .desktop file differently for the
# same app: ProtonVPN's meta-package pulls in proton-vpn-gtk-app which
# registers proton.vpn.app.gtk.desktop, and Ghostty's COPR build registers
# com.mitchellh.ghostty.desktop, the reserved app id it never actually
# published to Flathub, still baked into the package it does ship.
log_info "Pinning key apps to GNOME favorites"
pin_gnome_favorites \
    brave-browser.desktop \
    com.mitchellh.ghostty.desktop \
    com.discordapp.Discord.desktop \
    com.slack.Slack.desktop \
    com.spotify.Client.desktop \
    proton.vpn.app.gtk.desktop \
    org.signal.Signal.desktop \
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
# added new dnf repos. Those repos' own packages (and anything else that
# became available in the meantime) wouldn't be picked up by the update at
# the top of this script, catching it now means the very first `dnf
# upgrade` you run by hand after this finishes isn't a surprisingly large one.
log_info "Final update pass"
sudo dnf upgrade --refresh -y
sudo dnf autoremove -y

# ---------------------------------------------------------------------------
# 11. Reboot prompt
# ---------------------------------------------------------------------------
# See confirm_reboot_prompt further up for why a reboot is actually worth
# offering here rather than just ending the script.
confirm_reboot_prompt
