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
# apt_add_keyring_*/apt_*_sources pair below) puts each vendor's key
# in its own file and references it explicitly via signed-by= in that one
# repo's source line, so a key only ever vouches for the repo it belongs to.
apt_add_keyring_asc() {
    local key_url="$1" keyring="$2"
    if [[ ! -f "$keyring" ]]; then
        log_info "Adding keyring: $keyring"
        # The destination directory is not guaranteed to exist on a minimal
        # install (/etc/apt/keyrings in particular is absent on a fresh
        # Debian), and tee won't create it.
        sudo install -d -m 0755 "$(dirname "$keyring")"
        curl "${CURL_OPTS[@]}" "$key_url" | gpg --dearmor | sudo tee "$keyring" >/dev/null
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
        sudo install -d -m 0755 "$(dirname "$keyring")"
        sudo curl "${CURL_OPTS[@]}" -o "$keyring" "$key_url"
    fi
}

# Both source helpers below write deb822 (.sources) files rather than the
# older one-line `deb [signed-by=...] URL suite component` format in a .list
# file. That's not a style preference: Brave, Microsoft and Signal have all
# migrated their published instructions to deb822, and Brave's own installer
# now deletes the legacy .list on upgrade. The two formats mean the same
# thing to apt, but having both present for one vendor produces duplicate
# -source warnings, which is why each call below passes the old .list path
# to be cleaned up.
#
# Neither uses `add-apt-repository`: that tool doesn't handle custom
# signed-by lines well and would pull in software-properties-common as a
# dependency just for this.

# Installs a vendor-published .sources file verbatim. $1 = .sources URL,
# $2 = destination, $3 (optional) = superseded .list file to remove.
# Preferred over hand-writing the same content: the suite, components,
# architectures and Signed-By path all come from the vendor, so they can't
# drift out of date here the way a transcribed deb line can.
apt_add_sources_url() {
    local sources_url="$1" dest="$2" old_list="${3:-}"
    if [[ -n "$old_list" && -f "$old_list" ]]; then
        log_info "Removing superseded apt source: $old_list"
        sudo rm -f "$old_list"
    fi
    if [[ ! -f "$dest" ]]; then
        log_info "Adding apt source from vendor (deb822): $dest"
        sudo curl "${CURL_OPTS[@]}" -o "$dest" "$sources_url"
        sudo apt-get update
    fi
}

# Writes a deb822 .sources file from literal content, for vendors that
# document the stanza but don't host the file itself (Microsoft, Spotify and
# Anthropic all describe the repo in their docs without publishing a
# fetchable .sources). $1 = destination, $2 = file content,
# $3 (optional) = superseded .list file to remove.
apt_write_sources() {
    local dest="$1" content="$2" old_list="${3:-}"
    if [[ -n "$old_list" && -f "$old_list" ]]; then
        log_info "Removing superseded apt source: $old_list"
        sudo rm -f "$old_list"
    fi
    if [[ ! -f "$dest" ]] || ! printf '%s\n' "$content" | diff -q - "$dest" >/dev/null 2>&1; then
        log_info "Adding apt source (deb822): $dest"
        printf '%s\n' "$content" | sudo tee "$dest" >/dev/null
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
    register_tmpfile "$tmp_deb"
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
# --- preflight -------------------------------------------------------------
# Everything above this point only defines things. This is the first code
# that runs, and it runs before anything is installed or written.
enable_failure_trap
require_distro debian ubuntu
require_commands curl git gpg dpkg
sudo_begin

# ---------------------------------------------------------------------------
section 1 "System update"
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
section 2 "Base dev tools"
# The baseline every other step, and honestly most day-to-day work, ends up
# assuming exists: a compiler toolchain, Python, git, and the headers a lot
# of pip packages need to build native extensions against (libpcap-dev in
# particular is a common one for anything touching packet capture).
log_info "Base dev tools"
# nodejs/npm used to be installed further down as a dependency of Claude
# Code, which now comes from Anthropic's apt repo and needs neither. They're
# listed here instead so they're still present, but as a deliberate dev-tool
# choice rather than a leftover of an install method that's gone.
apt_install_if_missing curl git perl python3 python3-pip build-essential manpages-dev libpcap-dev nodejs npm

# ---------------------------------------------------------------------------
# 3. Browsers
# ---------------------------------------------------------------------------
section 3 "Browsers"
log_info "Brave browser"
# Brave runs a real apt repo and publishes both the keyring and the .sources
# file itself (brave.com/linux), so both are taken straight from the vendor
# rather than transcribed. Confirmed the repo's InRelease is signed by the
# key this keyring contains, not just that the key URL resolves.
apt_add_keyring_bin "https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg" /usr/share/keyrings/brave-browser-archive-keyring.gpg
apt_add_sources_url "https://brave-browser-apt-release.s3.brave.com/brave-browser.sources" \
    /etc/apt/sources.list.d/brave-browser.sources \
    /etc/apt/sources.list.d/brave-browser-release.list
apt_install_if_missing brave-browser

# ---------------------------------------------------------------------------
# 4. Productivity apps
# ---------------------------------------------------------------------------
section 4 "Productivity apps"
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

log_info "Slack (vendor-documented route is the verified Snap, see comment)"
# This used to install from packagecloud.io/slacktechnologies/slack. That
# repo is genuinely owned by Slack and still actively pushed, but it is not
# linked or documented from slack.com anywhere, its packagecloud setup docs
# are stale (they still reference `apt-key` and Ubuntu trusty), and its own
# GPG page contradictorily claims the repo has no signing keys.
#
# What Slack actually documents at slack.com/downloads/linux is a bare .deb
# or the Snap. The Snap wins here: published by Slack's own verified store
# account, linked directly from that download page, and it auto-updates,
# whereas the .deb self-updates via a bundled cron job that Slack warns
# breaks on Debian 12 / Ubuntu 24.04+ for versions below 4.35.121.
#
# Note Slack for Linux is still officially beta and Slack states it supports
# "Ubuntu and RHEL" only.
snap_install_if_missing slack slack

log_info "Visual Studio Code"
# Keyring path and key choice both come from Microsoft's own docs: the key is
# microsoft.asc at /usr/share/keyrings/microsoft.gpg. Deliberately NOT the
# newer microsoft-2025.asc, which applies only to repos created after April
# 2025, the VS Code repo is older and still signed by the original key.
# Verified: this repo's InRelease is signed by EB3E94ADBE1229CF, which is the
# key microsoft.asc contains.
#
# Written rather than fetched because Microsoft documents the stanza but does
# not publish a fetchable vscode.sources (confirmed: that URL does not serve,
# while sibling paths on the same host do).
apt_add_keyring_asc "https://packages.microsoft.com/keys/microsoft.asc" /usr/share/keyrings/microsoft.gpg
apt_write_sources /etc/apt/sources.list.d/vscode.sources \
"Types: deb
URIs: https://packages.microsoft.com/repos/code
Suites: stable
Components: main
Architectures: amd64 arm64
Signed-By: /usr/share/keyrings/microsoft.gpg" \
    /etc/apt/sources.list.d/vscode.list
apt_install_if_missing code

log_info "ProtonVPN"
# Doesn't use apt_install_deb_url_if_missing like the others above: the
# downloaded .deb only bootstraps ProtonVPN's own apt repo, it isn't the app
# itself, so "already done" has to mean "the repo file exists" instead of
# "the dpkg package is installed". The actual app installs on the next line.
# Proton publishes a SHA256 for this bootstrap package, and explicitly tells
# you NOT to GPG-verify the .deb itself: it signs the release package and the
# repository with two different keys, so a signature check on the .deb fails
# by design. The checksum is therefore the vendor-sanctioned integrity check.
#
# Critically it runs BEFORE the package is installed. The previous version of
# this block installed first and compared keyring fingerprints afterwards,
# which meant the postinst had already run as root by the time anything was
# checked, and because the whole block is guarded on the repo file existing,
# a failed check left the untrusted repo in place and every later run skipped
# verification entirely. Verifying first and refusing to install on mismatch
# removes both problems.
PROTONVPN_DEB_VERSION="1.0.10"
PROTONVPN_DEB_SHA256="c8a9fffb4ebdd63db08ce7f11c9b0ac394064ae6a210feb9ab63a0f7d8d060a7"
if [[ ! -f /etc/apt/sources.list.d/protonvpn-stable.list ]]; then
    proton_deb="$(mktemp --suffix=.deb)"
    register_tmpfile "$proton_deb"
    curl "${CURL_OPTS[@]}" -o "$proton_deb" \
        "https://repo.protonvpn.com/debian/dists/stable/main/binary-all/protonvpn-stable-release_${PROTONVPN_DEB_VERSION}_all.deb"
    proton_actual="$(sha256sum "$proton_deb" | awk '{print $1}')"
    if [[ "$proton_actual" != "$PROTONVPN_DEB_SHA256" ]]; then
        rm -f "$proton_deb"
        log_error "ProtonVPN bootstrap .deb sha256 mismatch (expected $PROTONVPN_DEB_SHA256, got $proton_actual), refusing to install it"
        exit 1
    fi
    sudo apt-get install -y "$proton_deb"
    rm -f "$proton_deb"
    sudo apt-get update
fi
apt_install_if_missing proton-vpn-gnome-desktop

log_info "Spotify"
# The key here was wrong and this step was failing: the script used to fetch
# pubkey_5E3C45D7B312C643, but Spotify's repo is signed by 5384CE82BA52C83A.
# The old key is still downloadable, so this didn't fail at fetch time, it
# failed later at `apt-get update` with an unverifiable repo. Confirmed by
# fetching the repo's InRelease and reading which key actually signed it.
#
# Spotify's own docs put the key in /etc/apt/trusted.gpg.d/, which would
# trust it for every repo on the system. Kept in its own keyring with
# signed-by instead, so it can only ever vouch for Spotify's repo.
#
# Worth knowing: Spotify says the Linux client "is currently not a platform
# that we actively support" and targets the latest Ubuntu LTS.
apt_add_keyring_asc "https://download.spotify.com/debian/pubkey_5384CE82BA52C83A.asc" /usr/share/keyrings/spotify.gpg
apt_write_sources /etc/apt/sources.list.d/spotify.sources \
"Types: deb
URIs: https://repository.spotify.com
Suites: stable
Components: non-free
Signed-By: /usr/share/keyrings/spotify.gpg" \
    /etc/apt/sources.list.d/spotify.list
apt_install_if_missing spotify-client

log_info "Signal"
# Signal publishes its .sources file directly, so it's fetched rather than
# transcribed. The `xenial` suite in it is a historical label Signal never
# renamed, not a version constraint, and amd64 is the only architecture they
# build for. Note the destination filename differs from the old
# signal-xenial.list, hence the cleanup argument.
apt_add_keyring_asc "https://updates.signal.org/desktop/apt/keys.asc" /usr/share/keyrings/signal-desktop-keyring.gpg
apt_add_sources_url "https://updates.signal.org/static/desktop/apt/signal-desktop.sources" \
    /etc/apt/sources.list.d/signal-desktop.sources \
    /etc/apt/sources.list.d/signal-xenial.list
apt_install_if_missing signal-desktop

log_info "Claude Code"
# Installed from Anthropic's own apt repo. This used to be an npm global
# install, which needed ~40 lines of scaffolding: a $HOME/.npm-global prefix,
# an /etc/profile.d PATH drop-in, and an `npm config set prefix` that
# overwrote whatever global prefix the user already had. All of that existed
# only to avoid `sudo npm install -g`, which Anthropic's docs explicitly warn
# against because it runs package lifecycle scripts as root. A first-party
# signed repo makes the whole problem go away.
#
# Verified the repo's InRelease is signed by 31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE,
# the key served at the URL below.
#
# Two consequences worth knowing. nodejs/npm are no longer required by
# anything in this script, so they moved up into the base dev tools section
# as an explicit choice. And a repo-installed Claude Code does not
# self-update the way the native installer does, by Anthropic's own
# documentation, so it updates with the rest of apt, which is exactly what
# Gnome_Update.sh is for.
apt_add_keyring_bin "https://downloads.claude.ai/keys/claude-code.asc" /etc/apt/keyrings/claude-code.asc
apt_write_sources /etc/apt/sources.list.d/claude-code.sources \
"Types: deb
URIs: https://downloads.claude.ai/claude-code/apt/stable
Suites: stable
Components: main
Signed-By: /etc/apt/keyrings/claude-code.asc"
apt_install_if_missing claude-code

log_info "Obsidian (no vendor apt repo, using the vendor's own Snap)"
# Obsidian ships a bare .deb with no repo behind it, so a .deb install would
# never see an update. The Snap is published by Obsidian's own store account
# (obsidianmd) and is linked from obsidian.md/download. Deliberately not the
# Flatpak: that listing has a verified app ID but is community-packaged, and
# Obsidian's own page labels it "Community maintained" while Flathub states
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
section 6 "Pin favorites"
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
# Slack and Obsidian now come from snaps rather than apt, and snapd's naming
# convention is <snap>_<app>.desktop, so Slack's ID changed from
# slack.desktop and Obsidian's is new. Everything else still comes from apt
# and keeps the ID previously confirmed against the real package.
#
# NOTE: the two snap-derived IDs below follow snapd's documented convention
# but have not been confirmed against a live install yet, unlike the apt ones.
# A wrong ID pins a dead launcher and nothing worse.
pin_gnome_favorites \
    brave-browser.desktop \
    ghostty_ghostty.desktop \
    discord.desktop \
    slack_slack.desktop \
    spotify.desktop \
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
section 11 "Reboot prompt"
# See confirm_reboot_prompt further up for why a reboot is actually worth
# offering here rather than just ending the script.
confirm_reboot_prompt
