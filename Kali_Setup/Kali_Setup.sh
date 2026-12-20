#!/usr/bin/env bash
# Kali_Setup.sh - provisions a fresh Kali Linux box for pentest work: recon
# and enumeration tools, a privilege-escalation script tree for both Linux
# and Windows targets, and payload/recon scripts. Does NOT install desktop
# productivity apps like Discord or Slack, that's what Gnome_Setup.sh and
# Fedora_Setup.sh are for, this script is purely about the tooling.
#
# Why a script instead of a manual checklist: setting up a pentest box by
# hand means remembering dozens of tools, their install methods, and the
# handful of manual fixes each one needs (wordlist encoding, build paths
# that aren't the repo root, etc). Miss one and you find out mid-engagement.
# This script is that checklist, automated and safe to re-run, so "set up a
# new Kali box" is one command and a cup of coffee instead of a half-day of
# chasing down tools one at a time.
#
# A few design decisions worth understanding before you edit this file:
#   - Idempotent: every install/config/clone step below checks "is this
#     already done?" before doing anything. That means you can re-run this
#     script any time, after a failure partway through, to pick up a new
#     tool someone added later, to catch a machine up that's fallen behind,
#     and it will only do the work that's still actually needed instead of
#     erroring out on things that already exist or duplicating clones.
#   - Standalone: this file has no dependencies on the rest of the repo.
#     It doesn't source anything, doesn't read any data files, and doesn't
#     care where it lives on disk. Copy just this one .sh to a machine and
#     run it. Every helper it needs is defined below.
#   - That standalone-ness is deliberate, and it costs something: the
#     general helpers below also appear in the sibling setup scripts, so a
#     fix to one of them has to be made in each script that has it. That
#     trade was made on purpose, reading one file top to bottom is worth
#     more here than never repeating a function. If you change a helper,
#     grep the sibling scripts for the same name. The apt and pip helpers
#     further down are specific to Kali's much longer tool list.
#   - Shell/terminal customization (oh-my-zsh, zsh plugins, powerlevel10k,
#     .zshrc) is fully delegated to the Terminal-Customization repo cloned
#     further down, this script does not touch zsh, your shell config, or
#     any dotfiles at all. That's a deliberate separation: tooling and
#     shell config change on different schedules and shouldn't be coupled.
#
# Usage: ./Kali_Setup.sh
# Run as your normal user, NOT with sudo, see the EUID check just below for
# why that matters. Individual steps call sudo internally, only for the
# specific commands that actually need root, package installs, writing
# under /etc, and so on.

set -euo pipefail
# -e: stop immediately on any command that fails, instead of plowing ahead
#     with a half-finished tool install. Especially important here, this
#     script chains a lot of clone-then-build steps where a failure partway
#     through (a bad naabu build, say) shouldn't be masked by later steps
#     appearing to "succeed".
# -u: treat referencing an unset variable as an error, catches typos in
#     variable names (there are a lot of them in this file, PEASS_RELEASE,
#     SECLISTS_DIR, and friends) before they cause a confusing failure
#     somewhere downstream instead of right where the typo is.
# -o pipefail: a pipeline (a | b) fails if ANY stage fails, not just the
#     last one, so a failure early in a pipe can't get silently swallowed.

if [[ $EUID -eq 0 ]]; then
    # Running this whole script as root would mean every "user-scoped" step
    # below (pip installs without sudo not shown here since they do use
    # sudo, git clones under /opt and $HOME, the ~/HACKING and ~/Dev
    # folders, go installs) ends up owned by root instead of you, which is
    # exactly the kind of mess that's annoying to untangle later. Individual
    # commands below call sudo themselves for the specific things that
    # actually need root, so there's no reason to run the whole script
    # elevated.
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
WGET_OPTS=(--tries=3 --timeout=30 --retry-connrefused)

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
# Fedora_Setup.sh and Gnome_Setup.sh. See the note in the header about why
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

# --- apt-specific idempotency helpers (mirrors Gnome_Setup.sh) ------------
# These, plus pipx_install_if_missing just below, are how every install in
# this script stays idempotent. Read through them once, everything past
# this point is just these five functions called over and over with
# different arguments.

# Installs whichever of the given packages aren't already installed,
# skipping the ones dpkg already knows about. $@ = package names.
# Batches everything into a single apt-get install call instead of one call
# per package: apt resolves shared dependencies once instead of repeatedly,
# and you get one transaction instead of a dozen. With the size of the
# pentest tool list below, this matters more here than anywhere else in
# this repo.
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

# Downloads an already-binary (not ascii-armored) gpg key straight to a
# keyring file. $1 = key URL, $2 = destination keyring path.
# Not apt-key: apt-key is deprecated and trusted every key it held for
# every repo on the system, one bad key could vouch for packages from any
# repo. Each vendor's key living in its own file, referenced by that one
# repo's signed-by= line, means a key only ever vouches for its own repo.
apt_add_keyring_bin() {
    local key_url="$1" keyring="$2"
    if [[ ! -f "$keyring" ]]; then
        log_info "Adding keyring: $keyring"
        sudo install -d -m 0755 "$(dirname "$keyring")"
        sudo curl "${CURL_OPTS[@]}" -o "$keyring" "$key_url"
    fi
}

# Same idea as apt_add_keyring_bin, but for vendors that publish their key
# ascii-armored instead of already binary, `gpg --dearmor` converts it
# before it's written to the keyring file. $1 = key URL, $2 = destination
# keyring path.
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

# Installs a Python *application* into its own isolated venv via pipx.
# $1 = name to check, $2 = install spec (pypi name or git+URL when they
# differ, see pwncat below).
#
# This replaced a pip_install_if_missing helper that ran
# `sudo python3 -m pip install`. That no longer works at all: Kali marks its
# system Python as externally-managed (PEP 668), so pip refuses to install
# into it, and under `set -e` the first such call aborted the whole run
# roughly halfway through. Most of what that helper installed turned out to
# be packaged by Kali itself and moved into the apt call further down; only
# genuine standalone applications are left here, which is what pipx is for.
#
# Deliberately no sudo: pipx installs per-user under ~/.local, and running it
# as root would put the venv in root's home where this user's shell can't see
# the resulting binary.
pipx_install_if_missing() {
    local pkg="$1" install_spec="${2:-$1}"
    # <<< rather than a pipe into grep -q: under pipefail that pipeline can
    # report 141 even on a match, since grep exits early and SIGPIPEs awk.
    if grep -qxF "$pkg" <<<"$(pipx list --short 2>/dev/null | awk '{print $1}')"; then
        log_info "$pkg already installed (pipx), skipping"
    else
        log_info "Installing (pipx): $pkg"
        pipx install "$install_spec"
    fi
}

# Downloads a pinned artifact and verifies it before it ever appears at its
# final path. $1 = URL, $2 = final destination, $3 = expected sha256.
#
# The download goes to a .part file and is only moved into place once the
# checksum matches. That ordering is the whole point. The previous code
# wget'd straight to the final filename and guarded the whole block on that
# filename existing, so an interrupted transfer left a truncated file sitting
# at the real path, and every later run then skipped both the re-download and
# the checksum check, using the bad file unverified forever. A checksum that
# only runs on the same invocation that downloaded is not much of a checksum.
download_verified() {
    local url="$1" dest="$2" expected="$3" tmp="${2}.part"
    if [[ -f "$dest" ]]; then
        log_info "$(basename "$dest") already present, skipping"
        return
    fi
    log_info "Downloading $(basename "$dest")"
    rm -f "$tmp"
    wget "${WGET_OPTS[@]}" -O "$tmp" "$url"
    verify_sha256_or_die "$tmp" "$expected"
    mv "$tmp" "$dest"
}

# Fails loudly if a downloaded file's sha256 doesn't match what's expected.
# $1 = file path, $2 = expected sha256. Used for the linPEAS/winPEAS
# binaries below, which PEASS-ng doesn't publish a vendor checksum for at
# all (checked its GitHub releases directly, no .sha256/SHASUMS asset
# exists), so these are hashes this repo computed and commits to itself at
# pin time, not vendor-attested ones. Still worth having: it catches a
# corrupted download or a byte-for-byte change in the pinned release
# (accidental or otherwise) instead of silently running whatever came back.
verify_sha256_or_die() {
    local file="$1" expected="$2" actual
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        log_error "$file: sha256 mismatch (expected $expected, got $actual), aborting rather than using an unverified file"
        rm -f "$file"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# 1. System update
# --- preflight -------------------------------------------------------------
# Everything above this point only defines things. This is the first code
# that runs, and it runs before anything is installed or written.
enable_failure_trap
require_distro kali
require_commands curl git gpg dpkg wget
sudo_begin

# ---------------------------------------------------------------------------
section 1 "System update"
# Always do this first. Updating and upgrading before installing anything
# new means every step below is working against current package metadata
# instead of fighting a stale cache. full-upgrade (not a plain upgrade) is
# used deliberately here, Kali's rolling-release model occasionally needs
# to remove or replace packages to resolve a dependency change, which a
# plain `apt upgrade` refuses to do and would just leave half-upgraded.
log_info "System update"
sudo apt-get update
sudo apt-get full-upgrade -y
sudo apt-get autoremove -y

# ---------------------------------------------------------------------------
# 2. Shared /opt setup
# ---------------------------------------------------------------------------
section 2 "Shared /opt setup"
# Sets /opt group-writable so the unprivileged mkdir -p/git clone calls in
# later sections (CyberChef, priv-esc tree, payload scripts) don't need sudo.
log_info "Preparing /opt for tool clones"
ensure_opt_dir

# ---------------------------------------------------------------------------
# 3. Browsers
# ---------------------------------------------------------------------------
section 3 "Browsers"
log_info "Brave browser"
apt_add_keyring_bin "https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg" /usr/share/keyrings/brave-browser-archive-keyring.gpg
apt_add_sources_url "https://brave-browser-apt-release.s3.brave.com/brave-browser.sources" \
    /etc/apt/sources.list.d/brave-browser.sources \
    /etc/apt/sources.list.d/brave-browser-release.list
apt_install_if_missing brave-browser

# ---------------------------------------------------------------------------
# 4. Office tools
# ---------------------------------------------------------------------------
section 4 "Office tools"
log_info "LibreOffice"
apt_install_if_missing libreoffice

# ---------------------------------------------------------------------------
# 5. Build/dev toolchain
# ---------------------------------------------------------------------------
section 5 "Build/dev toolchain"
# Not just "nice to have", several tools later in this script are built
# from source rather than installed as packages (naabu and assetfinder need
# Go, PimpMyKali-era tooling needed a JDK for some Java-based tools), and
# libffi-dev/libssl-dev are common build requirements for Python packages
# with native extensions (pwntools and impacket below both lean on them).
# gcc-mingw-w64 specifically is for cross-compiling Windows payloads/binaries
# from this Linux box, a very pentest-specific need the other two setup
# scripts don't have any reason to carry.
log_info "Build/dev toolchain"
apt_install_if_missing build-essential manpages-dev libpcap-dev libffi-dev libssl-dev gcc-mingw-w64 default-jdk golang-go

# ---------------------------------------------------------------------------
# 6. Python3 + pip3
# ---------------------------------------------------------------------------
section 6 "Python3 + pip3"
# A huge amount of the pentest tooling in this script (Python pip tools
# section, AutoRecon, pwncat, and more) is Python-based, so this needs to
# be solid early. python3-dev specifically (headers, not just the
# interpreter) is what lets pip build native-extension packages like
# pwntools from source instead of failing partway through.
log_info "Python3 + pip3"
apt_install_if_missing git python3 python3-pip python3-dev curl

# ---------------------------------------------------------------------------
# 7. Fonts
# ---------------------------------------------------------------------------
section 7 "Fonts"
# Purely cosmetic, but worth having before Terminal-Customization sets up a
# themed prompt later: powerline-style prompts and icon fonts render as
# broken boxes without glyph fonts like these already present on the system.
log_info "Fonts"
apt_install_if_missing fonts-powerline fonts-hack fonts-font-awesome fonts-powerlinesymbols

# ---------------------------------------------------------------------------
# 8. VSCode
# ---------------------------------------------------------------------------
section 8 "VSCode"
log_info "Visual Studio Code"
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

# ---------------------------------------------------------------------------
# 9. Basic/system tools
# ---------------------------------------------------------------------------
section 9 "Basic/system tools"
# Not pentest-specific, just the everyday utilities a box like this needs:
# better process/disk visibility than the bare coreutils give you, a
# friendlier pager, remote-access clients (ssh, rdesktop, freerdp-x11) for
# jumping onto other boxes mid-engagement, ansible/autojump/acpi for
# general convenience, and two terminal emulators.
log_info "Basic/system tools"
apt_install_if_missing gedit tree htop glances most ssh rdesktop freerdp-x11 ansible autojump acpi terminator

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
# 10. Pentest tool apt packages
# ---------------------------------------------------------------------------
section 10 "Pentest tool apt packages"
# Note: seclists is intentionally NOT installed here via apt - the
# danielmiessler/SecLists git clone in the Payload/recon scripts section
# below is kept current and is the single source of truth for wordlists
# (avoids the old apt+git duplicate). Described by name, not section number,
# so a future renumbering can't quietly make this comment wrong again.
# snmpwalk/svwar dropped - not real standalone package names (they ship
# inside the snmp/sipvicious packages already listed below). khtmltopdf
# dropped as a non-existent duplicate of wkhtmltopdf.
log_info "Pentest tool apt packages"
apt_install_if_missing gobuster sslscan nikto joomscan wpscan smbmap enum4linux dnsrecon odat \
    ffuf nbtscan nmap onesixtyone oscanner smbclient snmp sipvicious tnscmd10g whatweb \
    smtp-user-enum nishang finalrecon feroxbuster impacket-scripts redis-tools wkhtmltopdf crunch

# Windows-Exploit-Suggester dependency. Kali packages this, so it comes from
# apt rather than pip.
apt_install_if_missing python3-xlrd

# ---------------------------------------------------------------------------
# 11. searchsploit
# ---------------------------------------------------------------------------
section 11 "searchsploit"
log_info "searchsploit"
apt_install_if_missing exploitdb
searchsploit -u

# ---------------------------------------------------------------------------
# 12. Python pip tools
# ---------------------------------------------------------------------------
section 12 "Python pip tools"
# Every one of these except badchars turned out to be packaged by Kali
# already, checked against Kali's own kali-rolling package index rather than
# assumed. Distro packages are the supported route, they get security updates
# with the rest of the system, and they sidestep PEP 668 entirely.
#
# impacket as a library (python3-impacket, for scripting and imports) is
# still distinct from the impacket-scripts apt package of standalone CLI
# tools installed above. Both are intentionally kept.
log_info "Python libraries (from Kali's own packages)"
apt_install_if_missing python3-termcolor python3-requests python3-dnspython \
    python3-psutil python3-pwntools python3-impacket

# badchars is the one with no Kali package in any form (confirmed against the
# package index), and it's a standalone CLI generator rather than a library,
# so pipx is the right home for it.
log_info "Python applications (pipx)"
apt_install_if_missing pipx
pipx_install_if_missing badchars

# ---------------------------------------------------------------------------
# 13. CyberChef
# ---------------------------------------------------------------------------
section 13 "CyberChef"
log_info "CyberChef"
# CyberChef ships as a static, offline-capable single-page app, not a
# package or a git repo, so a version-pinned release zip is the intended
# way to install it, downloaded once and unzipped in place.
CYBERCHEF_DIR="/opt/CyberChef"
CYBERCHEF_VERSION="v9.32.3"
mkdir -p "$CYBERCHEF_DIR"
# The unzip is guarded on a version stamp rather than on index.html existing.
# With the old guard, bumping CYBERCHEF_VERSION downloaded the new zip and
# then skipped the unzip, because index.html was already there from the
# previous version, so the pin moved but the installed app didn't. The stamp
# makes "which version is actually unpacked here" explicit and checkable.
CYBERCHEF_ZIP="$CYBERCHEF_DIR/CyberChef_${CYBERCHEF_VERSION}.zip"
CYBERCHEF_STAMP="$CYBERCHEF_DIR/.installed-version"
if [[ ! -f "$CYBERCHEF_ZIP" ]]; then
    log_info "Downloading CyberChef ${CYBERCHEF_VERSION}"
    wget "${WGET_OPTS[@]}" -O "$CYBERCHEF_ZIP.part" \
        "https://github.com/gchq/CyberChef/releases/download/${CYBERCHEF_VERSION}/CyberChef_${CYBERCHEF_VERSION}.zip"
    mv "$CYBERCHEF_ZIP.part" "$CYBERCHEF_ZIP"
fi
if [[ ! -f "$CYBERCHEF_STAMP" ]] || [[ "$(cat "$CYBERCHEF_STAMP")" != "$CYBERCHEF_VERSION" ]]; then
    log_info "Unpacking CyberChef ${CYBERCHEF_VERSION}"
    unzip -o "$CYBERCHEF_ZIP" -d "$CYBERCHEF_DIR"
    printf '%s\n' "$CYBERCHEF_VERSION" > "$CYBERCHEF_STAMP"
else
    log_info "CyberChef ${CYBERCHEF_VERSION} already unpacked, skipping"
fi

# ---------------------------------------------------------------------------
# 14. Enumeration tools
# ---------------------------------------------------------------------------
section 14 "Enumeration tools"
# Where the "Pentest tool apt packages" section above installed individual
# scanning tools, these three are automation wrappers around them, they
# chain nmap and friends together into a full recon workflow instead of
# you running each tool by hand.
#
# AutoRecon used to be installed from git via pip. Kali packages it directly,
# and it's the same upstream project: Tib3rius/AutoRecon now redirects to
# AutoRecon/AutoRecon, which is the Homepage on Kali's package. Confirmed the
# redirect rather than assuming the names matched.
log_info "AutoRecon - https://github.com/AutoRecon/AutoRecon"
apt_install_if_missing autorecon

log_info "nmapAutomator - https://github.com/21y4d/nmapAutomator"
git_clone_or_update "https://github.com/21y4d/nmapAutomator.git" /opt/_Tools/nmapAutomator
sudo chmod +x /opt/_Tools/nmapAutomator/nmapAutomator.sh
sudo ln -sf /opt/_Tools/nmapAutomator/nmapAutomator.sh /usr/local/bin/nmapAutomator.sh

log_info "naabu - https://github.com/projectdiscovery/naabu"
git_clone_or_update "https://github.com/projectdiscovery/naabu.git" /opt/_Tools/naabu
# naabu's main package lives under v2/cmd/naabu in its repo, not the repo
# root, so `go install .../naabu@latest` won't find it. Building manually
# from that subpath and copying the binary out is the reliable path here.
(
    cd /opt/_Tools/naabu/v2/cmd/naabu
    go build
    sudo cp naabu /usr/local/bin/
)
naabu -version

# ---------------------------------------------------------------------------
# 15. Terminal customization
# ---------------------------------------------------------------------------
section 15 "Terminal customization"
log_info "Terminal customization"
clone_terminal_customization

# ---------------------------------------------------------------------------
# 16. Priv-esc tool tree
# ---------------------------------------------------------------------------
section 16 "Priv-esc tool tree"
log_info "Priv-esc file structure"
# Folders are created up front, split by OS and then by script type
# (executable/PowerShell/other), so every git_clone_or_update call below has
# a predictable, already-existing home to land in instead of dumping
# everything in one flat directory.
mkdir -p /opt/__PRIV_ESC/_WINDOWS/_EXECUTABLE
mkdir -p /opt/__PRIV_ESC/_WINDOWS/_POWERSHELL
mkdir -p /opt/__PRIV_ESC/_WINDOWS/_OTHER
mkdir -p /opt/__PRIV_ESC/_LINUX

log_info "Win/Lin priv-esc scripts"
git_clone_or_update "https://github.com/AlessandroZ/BeRoot.git" /opt/__PRIV_ESC/BeRoot-AlessandroZ

log_info "Linux priv-esc scripts"
# Pinned to a specific PEASS-ng release tag, same pattern as CyberChef
# above, instead of /releases/latest/download, which would silently pull in
# whatever's newest on every re-run with nothing to review first. PEASS-ng
# doesn't publish a checksum file in its releases (checked directly, no
# .sha256/SHASUMS asset exists), so verify_sha256_or_die above checks
# against hashes this repo computed itself at pin time, not a vendor one.
#
# Bumping PEASS_TAG means updating the four hashes below too. The files are
# keyed by name rather than by tag, so a bump needs the old files removed to
# take effect; download_verified logs "already present, skipping" in that
# case rather than pretending it fetched the new release.
PEASS_TAG="20260814-55a4f278"
PEASS_RELEASE="https://github.com/carlospolop/PEASS-ng/releases/download/${PEASS_TAG}"
LINPEAS_DIR="/opt/__PRIV_ESC/_LINUX/0-Start_linPEAS-carlospolop"
mkdir -p "$LINPEAS_DIR"
download_verified "$PEASS_RELEASE/linpeas.sh" "$LINPEAS_DIR/linpeas.sh" \
    "06f94651d916b4f0faca4433517e01af50f8ae97f18c9e65e3148b5032445f57"

git_clone_or_update "https://github.com/rebootuser/LinEnum.git" /opt/__PRIV_ESC/_LINUX/1_LinEnum-rebootuser
git_clone_or_update "https://github.com/redcode-labs/Citadel.git" /opt/__PRIV_ESC/_LINUX/Citadel-redcode-labs
git_clone_or_update "https://github.com/redcode-labs/Bashark" /opt/__PRIV_ESC/_LINUX/Bashark-redcode-labs
git_clone_or_update "https://github.com/mzet-/linux-exploit-suggester.git" /opt/__PRIV_ESC/_LINUX/2_linux-exploit-suggester-mzet-
git_clone_or_update "https://github.com/sleventyeleven/linuxprivchecker.git" /opt/__PRIV_ESC/_LINUX/linuxprivchecker-Py-sleventyeleven
git_clone_or_update "https://github.com/diego-treitos/linux-smart-enumeration.git" /opt/__PRIV_ESC/_LINUX/linux-smart-enumeration-diego-treitos
git_clone_or_update "https://github.com/ohpe/juicy-potato.git" /opt/__PRIV_ESC/_LINUX/juicy-potato-ohpe

log_info "Windows priv-esc scripts"
WINPEAS_DIR="/opt/__PRIV_ESC/_WINDOWS/0-Start_winPEAS-carlospolop"
mkdir -p "$WINPEAS_DIR"
download_verified "$PEASS_RELEASE/winPEAS.bat" "$WINPEAS_DIR/winPEAS.bat" \
    "11e4ea92ce2465f3d30c5a56fd4aeba2aecaf4d1c2670ac42bd61c4db2becf87"
download_verified "$PEASS_RELEASE/winPEASx64.exe" "$WINPEAS_DIR/winPEASx64.exe" \
    "5077beb3ac63049ff67c436b26f781a2bd08c7d7b182308ac868bef135b76840"
download_verified "$PEASS_RELEASE/winPEASx86.exe" "$WINPEAS_DIR/winPEASx86.exe" \
    "ba1d155fe2eb8243b45e9c1f5c13c482697f196e3a012e81dbe021f780f49dc1"

git_clone_or_update "https://github.com/AonCyberLabs/Windows-Exploit-Suggester.git" /opt/__PRIV_ESC/_WINDOWS/_OTHER/Windows-Exploit-Suggester-AonCyberLabs
WES_NOTES="/opt/__PRIV_ESC/_WINDOWS/_OTHER/howToUpdateWindowsExploiter.txt"
# Windows-Exploit-Suggester needs its database updated before it's useful
# and takes a systeminfo dump as input, neither is obvious from the tool
# itself, so the two commands you actually need get written down here.
if [[ ! -f "$WES_NOTES" ]]; then
    cat > "$WES_NOTES" <<-'EOF'
	./windows-exploit-suggester.py --update
	./windows-exploit-suggester.py --database 2014-06-06-mssb.xlsx --systeminfo win7sp1-systeminfo.txt
	EOF
fi

git_clone_or_update "https://github.com/pentestmonkey/windows-privesc-check.git" /opt/__PRIV_ESC/_WINDOWS/_OTHER/windows-privesc-check-pentestmonkey
git_clone_or_update "https://github.com/absolomb/WindowsEnum.git" /opt/__PRIV_ESC/_WINDOWS/2_WindowsEnum-absolomb
git_clone_or_update "https://github.com/M4ximuss/Powerless.git" /opt/__PRIV_ESC/_WINDOWS/_OTHER/Powerless-M4ximuss
git_clone_or_update "https://github.com/bitsadmin/wesng.git" /opt/__PRIV_ESC/_WINDOWS/_OTHER/wesng-bitsadmin
git_clone_or_update "https://github.com/rasta-mouse/Sherlock.git" /opt/__PRIV_ESC/_WINDOWS/_POWERSHELL/Sherlock-rasta-mouse
git_clone_or_update "https://github.com/rasta-mouse/Watson.git" /opt/__PRIV_ESC/_WINDOWS/_EXECUTABLE/Watson-rasta-mouse
git_clone_or_update "https://github.com/abatchy17/WindowsExploits.git" /opt/__PRIV_ESC/_WINDOWS/_OTHER/WindowsExploits-abatchy17
git_clone_or_update "https://github.com/7Ragnarok7/Windows-Exploit-Suggester-2.git" /opt/__PRIV_ESC/_WINDOWS/1_Windows-Exploit-Suggester-2-7Ragnarok7
# Full repo clone - git can't clone a GitHub /tree/ subpath URL directly;
# only the Privesc/ subfolder is typically used, but sparse-checkout isn't
# worth the added complexity here.
git_clone_or_update "https://github.com/PowerShellMafia/PowerSploit.git" /opt/__PRIV_ESC/_WINDOWS/_POWERSHELL/PowerSploit-PowerShellMafia
git_clone_or_update "https://github.com/frizb/Windows-Privilege-Escalation" /opt/__PRIV_ESC/_WINDOWS/_OTHER/Windows-Privilege-Escalation-frizb
git_clone_or_update "https://github.com/SecWiki/windows-kernel-exploits" /opt/__PRIV_ESC/_WINDOWS/_OTHER/windows-kernel-exploits-SecWiki
git_clone_or_update "https://github.com/GhostPack/SharpUp" /opt/__PRIV_ESC/_WINDOWS/_EXECUTABLE/windows-SharpUp-GhostPack
git_clone_or_update "https://github.com/GhostPack/Seatbelt" /opt/__PRIV_ESC/_WINDOWS/_EXECUTABLE/Seatbelti-GhostPack
git_clone_or_update "https://github.com/411Hall/JAWS" /opt/__PRIV_ESC/_WINDOWS/_POWERSHELL/JAWS-411Hall

# ---------------------------------------------------------------------------
# 17. Payload/recon scripts
# ---------------------------------------------------------------------------
section 17 "Payload/recon scripts"
log_info "Payload/recon scripts"
mkdir -p /opt/_Payload_Scripts
git_clone_or_update "https://github.com/swisskyrepo/PayloadsAllTheThings.git" /opt/_Payload_Scripts/PayloadsAllTheThings-swisskyrepo
git_clone_or_update "https://github.com/g0tmi1k/msfpc" /opt/_Payload_Scripts/MSFvenom-Payload-Creator-g0tmi1k
git_clone_or_update "https://github.com/ShutdownRepo/shellerator.git" /opt/_Payload_Scripts/shellerator-ShutdownRepo
git_clone_or_update "https://github.com/Gr1mmie/sumrecon.git" /opt/_Payload_Scripts/sumrecon-Gr1mmie

SECLISTS_DIR="/opt/_Payload_Scripts/SecLists-danielmiessler"
git_clone_or_update "https://github.com/danielmiessler/SecLists" "$SECLISTS_DIR"

# Stays on pipx deliberately, and this one is a trap worth spelling out:
# Kali ships a package literally called `pwncat`, but it is cytopia/pwncat
# ("netcat on steroids"), a completely unrelated tool to calebstewart/pwncat
# (the post-exploitation platform wanted here). Confirmed against Kali's
# package index, the Homepage field names cytopia. Installing the apt package
# would silently give you the wrong program under the right name.
log_info "pwncat (calebstewart) - NOT the cytopia/pwncat in Kali's repos"
pipx_install_if_missing pwncat "git+https://github.com/calebstewart/pwncat.git"

log_info "gimmeSH"
git_clone_or_update "https://github.com/A3h1nt/gimmeSH" /opt/_Tools/gimmeSH
sudo chmod +x /opt/_Tools/gimmeSH/gimmeSH.sh
sudo ln -sf /opt/_Tools/gimmeSH/gimmeSH.sh /usr/local/bin/gimmeSH.sh

log_info "assetfinder - https://github.com/tomnomnom/assetfinder"
go install github.com/tomnomnom/assetfinder@latest

# ---------------------------------------------------------------------------
# 18. Mega dir-busting wordlist
# ---------------------------------------------------------------------------
section 18 "Mega dir-busting wordlist"
MEGA_DIRBUSTER="/opt/_Payload_Scripts/mega-dirbuster.txt"
if [[ ! -f "$MEGA_DIRBUSTER" ]]; then
    # Merges the highest-value SecLists web-content wordlists into one
    # sorted, deduplicated file, so dir-busting tools only need one -w
    # target instead of picking a single list and hoping it's the right one.
    log_info "Building mega-dirbuster.txt"
    sort -u "$SECLISTS_DIR"/Discovery/Web-Content/{big.txt,common.txt,directory-list-2.3*,raft-large-directories.txt,raft-large-files.txt,raft-medium-directories.txt,raft-medium-files.txt,raft-small-directories.txt,RobotsDisallowed-Top1000.txt} \
        > "$MEGA_DIRBUSTER"
fi

# ---------------------------------------------------------------------------
# 19. rockyou.txt UTF-8 fix
# ---------------------------------------------------------------------------
section 19 "rockyou.txt UTF-8 fix"
ROCKYOU_DIR="$SECLISTS_DIR/Passwords/Leaked-Databases"
if [[ ! -f "$ROCKYOU_DIR/rockyou.txt" ]]; then
    log_info "Extracting rockyou.txt"
    tar -xzvf "$ROCKYOU_DIR/rockyou.txt.tar.gz" -C "$ROCKYOU_DIR"
fi
if [[ ! -f "$ROCKYOU_DIR/rockyou-UTF8.txt" ]]; then
    # rockyou.txt ships Latin-1 (ISO-8859-1) encoded, which breaks tools
    # that assume UTF-8 input. Keeping a converted copy alongside the
    # original avoids surprising failures without touching the source file.
    log_info "Converting rockyou.txt to UTF-8"
    iconv -f ISO-8859-1 -t UTF-8//TRANSLIT "$ROCKYOU_DIR/rockyou.txt" -o "$ROCKYOU_DIR/rockyou-UTF8.txt"
fi

# ---------------------------------------------------------------------------
# 20. ~/HACKING working directory
# ---------------------------------------------------------------------------
section 20 "HACKING working directory (in $HOME)"
# Scratch space for whatever engagement you're currently working on, loot,
# scan output, notes, anything. 2775 (group-writable, setgid) matches the
# same reasoning as /opt in ensure_opt_dir: usable without needing sudo for
# every file, without being world-writable either.
install -d -m 2775 "$HOME/HACKING"

# ---------------------------------------------------------------------------
# 21. ~/Dev folder
# ---------------------------------------------------------------------------
section 21 "Dev folder (in $HOME)"
# A blank slate for your own scripts and projects that aren't tied to a
# specific engagement, deliberately separate from both ~/HACKING (scratch
# space for engagement work) and /opt (reserved for the tool installs this
# script itself manages), so nothing you create here is ever at risk of
# being touched by a future re-run.
log_info "Dev folder"
mkdir -p "$HOME/Dev"

# ---------------------------------------------------------------------------
# 22. Sudo lecture / pwfeedback
# ---------------------------------------------------------------------------
section 22 "Sudo lecture / pwfeedback"
# See add_sudo_lecture_config further up for what this actually configures
# and why it's done as a sudoers.d drop-in. Worth having on a
# box like this in particular, you'll be typing your password after nearly
# every other command.
add_sudo_lecture_config

# ---------------------------------------------------------------------------
# 23. Final update pass
# ---------------------------------------------------------------------------
section 23 "Final update pass"
# Runs again at the end, not just at the start, because several steps above
# added new apt repos (Brave, VS Code). Those repos' own packages wouldn't
# be picked up by the update at the top of this script, catching it now
# means the very first `apt upgrade` you run by hand after this finishes
# isn't a surprisingly large one.
log_info "Final update pass"
sudo apt-get update
sudo apt-get upgrade -y
sudo apt-get autoremove -y

# ---------------------------------------------------------------------------
# 24. Reboot prompt
# ---------------------------------------------------------------------------
section 24 "Reboot prompt"
# See confirm_reboot_prompt further up for why a reboot is actually worth
# offering here rather than just ending the script.
confirm_reboot_prompt
