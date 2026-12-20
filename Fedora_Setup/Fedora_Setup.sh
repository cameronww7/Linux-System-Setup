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

# --- network defaults ------------------------------------------------------
# Every fetch in this script goes through these. Defined once as arrays and
# expanded at each call site rather than repeated inline, so there's one place
# to change the retry policy.
#
# Retries matter more than they look: this script is almost entirely network
# operations against a dozen different vendors, and a single transient DNS or
# TLS blip would otherwise abort the whole run under `set -e`.
CURL_OPTS=(-fsSL --retry 3 --retry-delay 2 --retry-connrefused --connect-timeout 15 --max-time 600)

# Without this, a git clone or pull against a repo that has been renamed,
# deleted, or made private stops and waits forever on a `Username for
# 'https://github.com':` prompt instead of failing. Exported because it has
# to reach the git subprocesses, not just this shell.
export GIT_TERMINAL_PROMPT=0

# --- failure reporting, cleanup, preflight ---------------------------------
# These sections run strictly in order, and until now a failure partway
# through was close to silent: the script stopped with bash's raw error and
# no indication of which section died or that everything after it had been
# skipped. The ERR trap below turns that into a named, numbered report.
CURRENT_SECTION=""
_TMPFILES=()
_TMPDIRS=()
SUDO_KEEPALIVE_PID=""

# Registers a temp file or directory for removal on exit, however the script
# exits. Previously every mktemp here was cleaned up only on the success
# path, so a failed download or install left a .deb of up to ~100MB in /tmp.
#
# These are called separately after mktemp rather than wrapped in a
# mktemp-and-register helper on purpose: such a helper only works when its
# output is captured with $( ), which runs it in a subshell, so the array
# append would happen in the subshell and be lost. Registering explicitly in
# the caller is slightly more typing and actually works. Directories are
# tracked apart from files because they need rm -rf, not rm -f.
register_tmpfile() { _TMPFILES+=("$1"); }
register_tmpdir()  { _TMPDIRS+=("$1"); }

_cleanup() {
    local f
    for f in ${_TMPFILES[@]+"${_TMPFILES[@]}"}; do
        [[ -n "$f" ]] && rm -f "$f"
    done
    for f in ${_TMPDIRS[@]+"${_TMPDIRS[@]}"}; do
        [[ -n "$f" && "$f" == /tmp/* ]] && rm -rf "$f"
    done
    if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    return 0
}

_on_error() {
    local code=$? line="$1" cmd="$2"
    log_error "FAILED in section ${CURRENT_SECTION:-preflight} at line $line (exit $code)"
    log_error "Command: $cmd"
    log_error "Sections after this one did NOT run. This script is safe to re-run once the cause is fixed, it skips whatever already succeeded."
}

enable_failure_trap() {
    trap '_on_error "$LINENO" "$BASH_COMMAND"' ERR
    trap '_cleanup' EXIT
}

# Records which section is executing, for the ERR trap above. Deliberately
# silent: each section already logs its own banner, and this only exists so a
# failure can name where it happened.
section() {
    CURRENT_SECTION="$1 ($2)"
}

# Refuses to run on the wrong distro. Worth doing before anything mutates,
# not because of the cosmetic "command not found" at the first package
# install, but because of what runs before that: on the wrong target a
# misinvoked run could otherwise reach the /opt ownership change and the
# sudoers drop-in write before it failed. Matches ID or ID_LIKE from
# /etc/os-release. SKIP_DISTRO_CHECK=1 overrides it for deliberate
# off-label runs.
require_distro() {
    local want id id_like
    if [[ "${SKIP_DISTRO_CHECK:-}" == "1" ]]; then
        log_warn "SKIP_DISTRO_CHECK=1 set, not verifying this is $*"
        return
    fi
    if [[ ! -r /etc/os-release ]]; then
        log_error "/etc/os-release is unreadable, cannot confirm this machine is $*. Set SKIP_DISTRO_CHECK=1 to run anyway."
        exit 1
    fi
    id="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-}")"
    id_like="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID_LIKE:-}")"
    for want in "$@"; do
        if [[ "$id" == "$want" || " $id_like " == *" $want "* ]]; then
            log_info "Target confirmed: $id"
            return
        fi
    done
    log_error "This script targets $*, but this machine reports ID=${id:-unknown} ID_LIKE=${id_like:-none}."
    log_error "Refusing to run rather than making changes and failing halfway. Set SKIP_DISTRO_CHECK=1 to override."
    exit 1
}

# Fails immediately if a command every later step depends on is absent,
# rather than at the first step that happens to need it.
require_commands() {
    local cmd missing=()
    for cmd in "$@"; do
        command_exists "$cmd" || missing+=("$cmd")
    done
    if ((${#missing[@]})); then
        log_error "Required command(s) not found: ${missing[*]}"
        exit 1
    fi
}

# Authenticates sudo once up front and keeps the timestamp warm for the rest
# of the run. Without this, a long unprivileged stretch (big clones, builds,
# downloads) can outlast sudo's default 15-minute timestamp, and the run then
# stops at a bare "[sudo] password for ..." prompt with no context, possibly
# long after you walked away. Also fails fast for a user who cannot sudo at
# all, which nothing previously checked.
sudo_begin() {
    log_info "Authenticating sudo up front so the rest of the run doesn't stop to ask"
    if ! sudo -v; then
        log_error "sudo authentication failed. This script needs sudo for package installs and writes under /etc."
        exit 1
    fi
    # Refreshes the timestamp every 50s, and exits on its own if the parent
    # script is gone, so it can't outlive the run even if the trap is missed.
    ( while true; do
          sleep 50
          kill -0 "$$" 2>/dev/null || exit 0
          sudo -n true 2>/dev/null || exit 0
      done ) &
    SUDO_KEEPALIVE_PID=$!
}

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
    # Checks owner as well as mode. The old guard looked only at the mode, so
    # an /opt already at 2775 but owned by someone else silently passed, while
    # a correct-owner-but-wrong-mode /opt got re-chowned on every run.
    # $USER isn't guaranteed to be exported (su, cron, some containers), and
    # under `set -u` an unset $USER would abort here, hence the fallback.
    local want_user="${USER:-$(id -un)}"
    if [[ ! -d /opt ]] \
        || [[ "$(stat -c '%a' /opt 2>/dev/null)" != "2775" ]] \
        || [[ "$(stat -c '%U' /opt 2>/dev/null)" != "$want_user" ]]; then
        log_info "Preparing /opt (group-writable, setgid, owned by $want_user)"
        sudo install -d -m 2775 -o "$want_user" -g "$(id -gn)" /opt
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

# Installs snapd if it's not present, then makes classic-confinement snaps
# actually work. Two things Fedora doesn't give you for free the way
# Debian/Ubuntu do, both confirmed by testing directly:
#   - Fedora doesn't wire up the /snap -> /var/lib/snapd/snap symlink. snapd
#     installs and runs fine without it, but every classic snap fails to
#     resolve its own libraries until that symlink exists.
#   - A freshly installed snapd needs a moment to finish first-boot
#     "seeding" before it will accept any install. Skip the wait and
#     `snap install` fails with "too early for operation, device not yet
#     seeded". `snap wait system seed.loaded` blocks until it's safe and
#     returns immediately if seeding already finished.
#
# Snap on Fedora is new to this script. It's here because three apps
# (Slack, Spotify, Obsidian) publish no Fedora-native package at all and
# their own vendors point at Snap as the supported Linux route. See each
# call site for the specific reasoning. Called internally by
# snap_install_if_missing.
ensure_snapd() {
    if ! command_exists snap; then
        log_info "Installing snapd"
        sudo dnf install -y snapd
        sudo systemctl enable --now snapd.socket
    fi
    # -e follows symlinks, so a dangling /snap symlink would read as "exists"
    # and get skipped while classic snaps still fail. -L catches that case.
    if [[ ! -e /snap && ! -L /snap ]]; then
        log_info "Linking /snap -> /var/lib/snapd/snap (Fedora needs this for classic snaps)"
        sudo ln -s /var/lib/snapd/snap /snap
    fi
    sudo snap wait system seed.loaded
}

# Install path for apps with no Fedora-native package. $1 = snap name,
# $2 (optional) = the binary name the app's own installer normally puts on
# $PATH, checked first so a copy installed some other way isn't duplicated.
# The "already installed" check queries snapd directly rather than using
# $2/command_exists for that half of the job: a snap's binary only reaches
# $PATH via a profile.d script a running shell hasn't re-sourced, so
# command_exists would wrongly report "not installed" immediately after a
# successful install in the same run.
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
    # Two separate `local` statements on purpose: within a single one,
    # config_dir is not yet assigned when config_file is expanded, which
    # silently produced config_file="/config".
    local config_dir="${HOME:?HOME is not set}/.config/ghostty"
    local config_file="$config_dir/config"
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
# --- preflight -------------------------------------------------------------
# Everything above this point only defines things. This is the first code
# that runs, and it runs before anything is installed or written.
enable_failure_trap
require_distro fedora
require_commands curl git gpg rpm
sudo_begin

# ---------------------------------------------------------------------------
section 1 "System update"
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
section 2 "Base dev tools"
# The baseline every other step, and honestly most day-to-day work, ends up
# assuming exists: a compiler toolchain (the Development Tools group,
# Fedora's equivalent of Debian's build-essential), Python, git, and the
# headers a lot of pip packages need to build native extensions against
# (libpcap-devel in particular is a common one for anything touching packet
# capture).
log_info "Base dev tools"
# nodejs/npm used to be installed further down as a dependency of Claude
# Code, which now comes from Anthropic's dnf repo and needs neither. They're
# listed here instead so they're still present, but as a deliberate dev-tool
# choice rather than a leftover of an install method that's gone.
dnf_install_if_missing curl git perl python3 python3-pip man-pages libpcap-devel nodejs npm
dnf_group_install "development-tools"

# ---------------------------------------------------------------------------
# 3. Browsers
# ---------------------------------------------------------------------------
section 3 "Browsers"
log_info "Brave browser"
# Brave publishes the .repo file itself, so it's fetched rather than
# transcribed. The vendor file uses $basearch, where this script previously
# hardcoded x86_64, so this also makes the repo correct on aarch64.
if [[ ! -f /etc/yum.repos.d/brave-browser.repo ]]; then
    log_info "Adding Brave dnf repo from vendor"
    sudo rpm --import https://brave-browser-rpm-release.s3.brave.com/brave-core.asc
    sudo curl "${CURL_OPTS[@]}" -o /etc/yum.repos.d/brave-browser.repo \
        https://brave-browser-rpm-release.s3.brave.com/brave-browser.repo
    sudo dnf makecache -y
fi
dnf_install_if_missing brave-browser

# ---------------------------------------------------------------------------
# 4. Productivity apps
# ---------------------------------------------------------------------------
section 4 "Productivity apps"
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
log_info "Discord (first-party rpm)"
# Discord now publishes a real .rpm, which it didn't when this script was
# written, so this no longer has to go through Flatpak. Confirmed the rpm
# endpoint resolves to a genuine first-party artifact.
#
# No signature or checksum is published for it, same as the .deb on the apt
# targets, so HTTPS transport is the ceiling of verification available here.
# That's a statement of fact about what Discord publishes, not an oversight.
# No gpgkey argument is passed below for exactly that reason.
#
# There's no Discord repo either, so this never sees an apt/dnf-style
# upgrade: the desktop client self-updates in place instead.
dnf_install_rpm_url_if_missing discord "https://discord.com/api/download?platform=linux&format=rpm"

log_info "Slack (no dnf repo from Slack, using the vendor's verified Snap)"
# Slack publishes no dnf repo. It offers a direct .rpm, but that's an .el8
# build and Slack's stated support matrix is "Ubuntu and RHEL", which doesn't
# include Fedora. The Snap comes from Slack's own verified store account, is
# linked from slack.com/downloads/linux, and auto-updates.
#
# Deliberately not the Flatpak this used to use: that listing is explicitly
# unverified and disclaims any affiliation with Slack.
snap_install_if_missing slack slack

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
    "https://repo.protonvpn.com/fedora-${fedora_ver}-stable/protonvpn-stable-release/protonvpn-stable-release-1.0.5-1.noarch.rpm" \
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
log_info "Spotify (no Fedora package exists, using the vendor's official Snap)"
# Spotify publishes no rpm and no dnf repo at all (repository.spotify.com has
# no rpm path). Its own download page lists exactly one cross-distro option it
# supports, the Snap, published by Spotify's verified store account.
#
# Deliberately not the Flatpak this used to use: Flathub states that listing
# is unverified and "not verified by, affiliated with, or supported by
# Spotify". Worth knowing either way that Spotify says the Linux client "is
# currently not a platform that we actively support".
snap_install_if_missing spotify spotify

log_info "Signal (no rpm, no dnf repo, no official Flatpak - using Signal's signed AppImage)"
# Signal is the one genuinely unsolved app on Fedora. It publishes no rpm, no
# dnf repo, and no official Flatpak, and has declined to for years (their
# stated reason is that they sign .debs with aptly, which has no rpm
# equivalent in their pipeline). The Flathub listing this script used to use
# is unverified and states outright that it "is not necessarily endorsed or
# officially maintained by the upstream developers".
#
# What Signal does publish for everyone else is an AppImage with a detached
# GPG signature, which is the only vendor-supported, vendor-signed route onto
# Fedora. So: fetch it, verify the signature against Signal's published
# signing key before trusting the binary, and only then put it in place.
#
# The AppImage self-updates once running, so this is install-only, no update
# step is needed in Fedora_Update.sh beyond reporting the version.
SIGNAL_DIR="/opt/Signal"
SIGNAL_BIN="$SIGNAL_DIR/signal-desktop.AppImage"
SIGNAL_KEY_FPR="4B16B7232DFAA439AD791002EF9F501F13EED94C"
if [[ ! -x "$SIGNAL_BIN" ]]; then
    ensure_opt_dir
    sudo install -d -m 0755 "$SIGNAL_DIR"
    signal_tmp="$(mktemp -d)"
    register_tmpdir "$signal_tmp"
    log_info "Downloading Signal AppImage + detached signature"
    curl "${CURL_OPTS[@]}" -o "$signal_tmp/signal.AppImage" \
        "https://updates.signal.org/desktop/signal-desktop.AppImage"
    curl "${CURL_OPTS[@]}" -o "$signal_tmp/signal.AppImage.gpg" \
        "https://updates.signal.org/desktop/signal-desktop.AppImage.gpg"
    curl "${CURL_OPTS[@]}" -o "$signal_tmp/appimage.asc" \
        "https://updates.signal.org/static/desktop/appimage.asc"

    # Verify in a throwaway keyring rather than the invoking user's real one,
    # so this never pollutes ~/.gnupg with a key the user didn't choose to
    # trust, and so a pre-existing copy of the key can't make this pass.
    log_info "Verifying Signal AppImage signature"
    export GNUPGHOME="$signal_tmp/gnupg"
    mkdir -p "$GNUPGHOME"
    chmod 0700 "$GNUPGHOME"
    gpg --batch --quiet --import "$signal_tmp/appimage.asc"
    # Fed via <<< rather than a pipe: under `set -o pipefail`, `cmd | grep -q`
    # can report 141 even on a successful match, because grep exits as soon as
    # it matches and SIGPIPEs gpg. That would turn a good signature into a
    # spurious "refusing to install".
    signal_status="$(gpg --batch --status-fd 1 --verify \
        "$signal_tmp/signal.AppImage.gpg" "$signal_tmp/signal.AppImage" 2>/dev/null || true)"
    if ! grep -q "VALIDSIG $SIGNAL_KEY_FPR" <<<"$signal_status"; then
        unset GNUPGHOME
        rm -rf "$signal_tmp"
        log_error "Signal AppImage signature did not verify against $SIGNAL_KEY_FPR, refusing to install it"
        exit 1
    fi
    unset GNUPGHOME

    sudo install -m 0755 "$signal_tmp/signal.AppImage" "$SIGNAL_BIN"
    rm -rf "$signal_tmp"

    # Signal's AppImage ships no .desktop entry and their own instructions
    # don't create one, so it never shows up in the GNOME overview or in the
    # favorites pinned further down. Upstream bug, worked around here.
    log_info "Writing Signal desktop entry"
    sudo install -d -m 0755 /usr/local/share/applications
    sudo tee /usr/local/share/applications/signal-desktop.desktop >/dev/null <<-DESKTOP
	[Desktop Entry]
	Name=Signal
	Exec=$SIGNAL_BIN --no-sandbox %U
	Terminal=false
	Type=Application
	Icon=signal-desktop
	Categories=Network;InstantMessaging;Chat;
	StartupWMClass=Signal
	DESKTOP
else
    log_info "Signal AppImage already installed, skipping (it self-updates)"
fi

log_info "Claude Code"
# Installed from Anthropic's own dnf repo. This previously ran
# `sudo npm install -g`, which Anthropic's docs explicitly warn against: it
# executes package lifecycle scripts as root, and a root-installed copy can
# never self-update because Claude Code runs npm unprivileged when updating.
# Gnome_Setup.sh had built a whole $HOME/.npm-global prefix to avoid exactly
# that, and this script never got it, so the two targets disagreed on a
# documented security position. A first-party signed repo removes the
# disagreement rather than copying the workaround across.
#
# Verified the repo metadata is signed by
# 31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE, the key served at the URL below.
#
# A repo-installed Claude Code does not self-update, per Anthropic's docs, so
# it updates with the rest of dnf. That's what Fedora_Update.sh is for.
if [[ ! -f /etc/yum.repos.d/claude-code.repo ]]; then
    log_info "Adding Claude Code dnf repo"
    sudo rpm --import https://downloads.claude.ai/keys/claude-code.asc
    sudo tee /etc/yum.repos.d/claude-code.repo >/dev/null <<-'REPO'
	[claude-code]
	name=Claude Code
	baseurl=https://downloads.claude.ai/claude-code/rpm/stable
	enabled=1
	gpgcheck=1
	gpgkey=https://downloads.claude.ai/keys/claude-code.asc
	REPO
    sudo dnf makecache -y
fi
dnf_install_if_missing claude-code

log_info "Obsidian (no rpm published at all, using the vendor's own Snap)"
# Obsidian publishes no rpm in any form, confirmed against their release
# feed. The Snap comes from Obsidian's own store account (obsidianmd) and is
# linked from obsidian.md/download. Deliberately not the Flatpak: that
# listing has a verified app ID but is community-packaged, and Flathub states
# it is "verified by the Obsidian team but isn't supported".
snap_install_if_missing obsidian obsidian

# ---------------------------------------------------------------------------
# 5. Quality-of-life tools
# ---------------------------------------------------------------------------
section 5 "Quality-of-life tools"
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
section 6 "Pin favorites"
# Pins the key daily-driver apps to the GNOME Shell dash, alongside
# whatever's already pinned there, rather than replacing the list outright.
# Each .desktop ID below was checked against the actual installed package,
# not guessed, dnf and Flatpak name their .desktop file differently for the
# same app: ProtonVPN's meta-package pulls in proton-vpn-gtk-app which
# registers proton.vpn.app.gtk.desktop, and Ghostty's COPR build registers
# com.mitchellh.ghostty.desktop, the reserved app id it never actually
# published to Flathub, still baked into the package it does ship.
log_info "Pinning key apps to GNOME favorites"
# These IDs changed when the install routes moved. Discord now comes from
# Discord's own rpm rather than Flatpak, so it registers discord.desktop
# instead of com.discordapp.Discord.desktop. Slack, Spotify and Obsidian come
# from snaps, and snapd's naming convention is <snap>_<app>.desktop. Signal's
# entry is the one this script writes itself, since the AppImage ships none.
#
# NOTE: unlike the previous set, these specific IDs have not yet been
# confirmed against real installed packages on a live Fedora box. The
# snapd-convention and rpm ones are predictable, but "predictable" is exactly
# what this repo has been bitten by before, so treat them as unverified until
# a real run confirms them. A wrong ID here pins a dead launcher; it doesn't
# break anything else.
pin_gnome_favorites \
    brave-browser.desktop \
    com.mitchellh.ghostty.desktop \
    discord.desktop \
    slack_slack.desktop \
    spotify_spotify.desktop \
    proton.vpn.app.gtk.desktop \
    signal-desktop.desktop \
    obsidian_obsidian.desktop \
    code.desktop

# ---------------------------------------------------------------------------
# 7. Terminal customization
# ---------------------------------------------------------------------------
section 7 "Terminal customization"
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
section 8 "Dev folder (in $HOME)"
# A blank slate for your own projects. Deliberately separate from /opt
# (reserved for the tool installs this script itself manages), so nothing
# you create here is ever at risk of being touched by a future re-run.
log_info "Dev folder"
mkdir -p "$HOME/Dev"

# ---------------------------------------------------------------------------
# 9. Sudo lecture / pwfeedback
# ---------------------------------------------------------------------------
section 9 "Sudo lecture / pwfeedback"
# See add_sudo_lecture_config further up for what this actually configures
# and why it's done as a sudoers.d drop-in.
add_sudo_lecture_config

# ---------------------------------------------------------------------------
# 10. Final update pass
# ---------------------------------------------------------------------------
section 10 "Final update pass"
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
section 11 "Reboot prompt"
# See confirm_reboot_prompt further up for why a reboot is actually worth
# offering here rather than just ending the script.
confirm_reboot_prompt
