#!/usr/bin/env bash
# Fedora_Update.sh - updates everything Fedora_Setup.sh installed, across all
# the places it installed it from.
#
# Why this exists separately from `dnf upgrade`: Fedora_Setup.sh deliberately
# installs each app by whichever route its own vendor supports, and those
# routes don't share an update mechanism. A plain `dnf upgrade` catches Brave,
# VS Code, ProtonVPN, Ghostty and Claude Code, and silently misses Slack,
# Spotify and Obsidian (snaps) and Signal (AppImage). This script covers all
# of them in one pass.
#
# Design decisions worth knowing before you edit this file:
#   - Standalone, exactly like Fedora_Setup.sh: no `source`, no data files,
#     no dependency on where the repo lives. Copy this one .sh anywhere and
#     run it. The general helpers below are duplicated from the setup script
#     on purpose, see that file's header for the reasoning.
#   - Non-destructive by default. It upgrades packages and removes orphans.
#     It does not bump any pinned version, does not change which repos are
#     configured, and does not install anything new, that's the setup
#     script's job. Where a pin has fallen behind upstream it reports and
#     leaves it alone.
#   - Safe to run unattended, which is the point of the systemd timer
#     described in README.md. Nothing here prompts.
#
# Usage: ./Fedora_Update.sh [--dry-run] [--only SECTION] [--skip SECTION]
# Run as your normal user, NOT with sudo. It calls sudo internally.
#
#   --dry-run       print what would run, change nothing
#   --only  <n|name>  run only this section (repeatable)
#   --skip  <n|name>  skip this section (repeatable)
#
# Sections: 1 os, 2 snap, 3 flatpak, 4 appimage, 5 report

set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "[x] Run this script as your normal user, not with sudo. It sudos internally as needed." >&2
    exit 1
fi

# --- general helpers -------------------------------------------------------
# Duplicated from Fedora_Setup.sh. If you fix one, grep for the other.
log_info()  { printf '\n[*] %s\n' "$*"; }
log_warn()  { printf '\n[!] %s\n' "$*" >&2; }
log_error() { printf '\n[x] %s\n' "$*" >&2; }

command_exists() { command -v "$1" &>/dev/null; }

CURRENT_SECTION=""
SUDO_KEEPALIVE_PID=""
_SUDO_READY=0
DRY_RUN=0
ONLY_SECTIONS=()
SKIP_SECTIONS=()

_cleanup() {
    if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    return 0
}

_on_error() {
    local code=$? line="$1" cmd="$2"
    log_error "FAILED in section ${CURRENT_SECTION:-preflight} at line $line (exit $code)"
    log_error "Command: $cmd"
    log_error "Later sections did NOT run. This script is safe to re-run."
}

enable_failure_trap() {
    trap '_on_error "$LINENO" "$BASH_COMMAND"' ERR
    trap '_cleanup' EXIT
}

require_distro() {
    local want id id_like
    if [[ "${SKIP_DISTRO_CHECK:-}" == "1" ]]; then
        log_warn "SKIP_DISTRO_CHECK=1 set, not verifying this is $*"
        return
    fi
    if [[ ! -r /etc/os-release ]]; then
        log_error "/etc/os-release is unreadable, cannot confirm this machine is $*."
        exit 1
    fi
    id="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-}")"
    id_like="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID_LIKE:-}")"
    for want in "$@"; do
        if [[ "$id" == "$want" || " $id_like " == *" $want "* ]]; then
            return
        fi
    done
    log_error "This script targets $*, but this machine reports ID=${id:-unknown}."
    exit 1
}

# Acquires sudo on first actual need, not up front. Called automatically by
# run() the first time it is handed a sudo command, so sections that need no
# root at all (--only pins, or any --dry-run) never prompt for a password
# they aren't going to use.
#
# The three cases matter separately for a script meant to run from a timer:
#   - sudo -n already works: either the timestamp is warm or there's a
#     NOPASSWD rule. Nothing to do, and this is the unattended path.
#   - no sudo yet but we have a terminal: prompt once, then keep the
#     timestamp warm so a long run doesn't stop halfway to ask again.
#   - no sudo and no terminal: fail here with an explanation, rather than
#     part-way through on a prompt nothing can answer. See README.md for the
#     NOPASSWD drop-in that makes scheduled runs work.
sudo_ensure() {
    (( _SUDO_READY )) && return 0
    if sudo -n true 2>/dev/null; then
        _SUDO_READY=1
        return 0
    fi
    if [[ ! -t 0 ]]; then
        log_error "sudo needs a password but there is no terminal to ask on."
        log_error "For scheduled runs, add the NOPASSWD drop-in described in README.md."
        exit 1
    fi
    log_info "Authenticating sudo up front so the rest of the run doesn't stop to ask"
    if ! sudo -v; then
        log_error "sudo authentication failed."
        exit 1
    fi
    _SUDO_READY=1
    ( while true; do
          sleep 50
          kill -0 "$$" 2>/dev/null || exit 0
          sudo -n true 2>/dev/null || exit 0
      done ) &
    SUDO_KEEPALIVE_PID=$!
}

# Runs a command, or prints it under --dry-run. Only use this for simple
# commands: it can't represent a pipeline or a redirection, and pretending
# otherwise would make --dry-run lie about what's going to happen.
run() {
    if (( DRY_RUN )); then
        printf '    would run: %s\n' "$*"
        return 0
    fi
    [[ "$1" == "sudo" ]] && sudo_ensure
    "$@"
}

# Decides whether a section should execute, given --only/--skip. Matches on
# either the number or the name, so `--skip 3` and `--skip flatpak` are the
# same thing.
section() {
    local num="$1" name="$2" s
    CURRENT_SECTION="$num ($name)"
    if ((${#ONLY_SECTIONS[@]})); then
        for s in "${ONLY_SECTIONS[@]}"; do
            [[ "$s" == "$num" || "$s" == "$name" ]] && { log_info "Section $num: $name"; return 0; }
        done
        return 1
    fi
    for s in ${SKIP_SECTIONS[@]+"${SKIP_SECTIONS[@]}"}; do
        [[ "$s" == "$num" || "$s" == "$name" ]] && { log_info "Skipping section $num ($name)"; return 1; }
    done
    log_info "Section $num: $name"
    return 0
}

usage() {
    sed -n '/^# Usage:/,/^# Sections:/p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while (($#)); do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --only) [[ -n "${2:-}" ]] || usage 1; ONLY_SECTIONS+=("$2"); shift ;;
        --skip) [[ -n "${2:-}" ]] || usage 1; SKIP_SECTIONS+=("$2"); shift ;;
        -h|--help) usage 0 ;;
        *) log_error "Unknown argument: $1"; usage 1 ;;
    esac
    shift
done

# --- preflight -------------------------------------------------------------
enable_failure_trap
require_distro fedora
(( DRY_RUN )) && log_warn "Dry run: nothing below will actually change."

# ---------------------------------------------------------------------------
# 1. OS packages (dnf)
# ---------------------------------------------------------------------------
# --refresh expires cached metadata so repos are genuinely re-checked rather
# than dnf reusing metadata it still considers fresh. autoremove drops
# orphaned dependencies left behind by upgrades.
#
# Deliberately NOT `dnf system-upgrade`: moving between Fedora releases is a
# different, interactive, reboot-involving operation that has no business in
# an unattended script.
if section 1 os; then
    run sudo dnf upgrade --refresh -y
    run sudo dnf autoremove -y
fi

# ---------------------------------------------------------------------------
# 2. Snap packages
# ---------------------------------------------------------------------------
# Slack, Spotify and Obsidian come from snaps on this target, because none of
# them publish a Fedora-native package.
#
# Worth knowing: snapd already auto-refreshes about four times a day, and that
# schedule lives in snapd's own state rather than in a systemd timer, so this
# is not what keeps those three current. It just means the refresh happens on
# your schedule as well as snapd's.
if section 2 snap; then
    if command_exists snap; then
        run sudo snap refresh
    else
        log_info "snap not installed, nothing to refresh"
    fi
fi

# ---------------------------------------------------------------------------
# 3. Flatpak
# ---------------------------------------------------------------------------
# Fedora_Setup.sh no longer installs anything via Flatpak (every app it used
# to get from Flathub now has a vendor-supported route). This section is here
# for anything you've installed yourself since.
#
# Both invocations are needed: `flatpak update` covers the system-wide
# installation only, and a machine commonly has a --user one too.
if section 3 flatpak; then
    if command_exists flatpak; then
        run sudo flatpak update -y
        run flatpak update --user -y
        run sudo flatpak uninstall --unused -y
    else
        log_info "flatpak not installed, nothing to update"
    fi
fi

# ---------------------------------------------------------------------------
# 4. Signal AppImage
# ---------------------------------------------------------------------------
# Signal publishes no rpm, no dnf repo and no official Flatpak, so
# Fedora_Setup.sh installs its signed AppImage. That AppImage updates itself
# once running, so there is deliberately nothing to do here but report what's
# on disk, replacing it from this script would fight its own updater.
if section 4 appimage; then
    SIGNAL_BIN="/opt/Signal/signal-desktop.AppImage"
    if [[ -x "$SIGNAL_BIN" ]]; then
        log_info "Signal AppImage present ($(stat -c '%y' "$SIGNAL_BIN" | cut -d' ' -f1)), it self-updates, leaving it alone"
    else
        log_info "Signal AppImage not installed, run Fedora_Setup.sh to install it"
    fi
fi

# ---------------------------------------------------------------------------
# 5. Report
# ---------------------------------------------------------------------------
# Ends with the one thing a package upgrade can't do for you: tell you a
# reboot is needed. needs-restarting -r exits 1 when a reboot is required,
# which is informational here rather than a failure, hence the `|| true`.
if section 5 report; then
    if command_exists dnf; then
        if (( DRY_RUN )); then
            printf '    would run: dnf needs-restarting -r\n'
        elif ! dnf needs-restarting -r; then
            log_warn "A reboot is required to finish applying these updates."
        else
            log_info "No reboot required."
        fi
    fi
fi

log_info "Update finished."
