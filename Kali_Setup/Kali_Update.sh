#!/usr/bin/env bash
# Kali_Update.sh - updates everything Kali_Setup.sh installed, across all
# the places it installed it from.
#
# Why this exists separately from `apt full-upgrade`: most of what makes a
# Kali box useful here isn't an apt package at all. Around 35 tool repos are
# git clones under /opt, pinned release artifacts sit beside them, and a
# couple of Python applications live in pipx venvs. None of those move when
# apt does. On a pentest box that matters more than usual: an exploit
# database or a priv-esc script that's six months stale is actively
# misleading rather than merely old.
#
# Design decisions worth knowing before you edit this file:
#   - Standalone, exactly like Kali_Setup.sh: no `source`, no data files,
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
# Usage: ./Kali_Update.sh [--dry-run] [--only SECTION] [--skip SECTION]
# Run as your normal user, NOT with sudo. It calls sudo internally.
#
#   --dry-run       print what would run, change nothing
#   --only  <n|name>  run only this section (repeatable)
#   --skip  <n|name>  skip this section (repeatable)
#
# Sections: 1 os, 2 snap, 3 pipx, 4 exploitdb, 5 clones, 6 pins, 7 report

set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "[x] Run this script as your normal user, not with sudo. It sudos internally as needed." >&2
    exit 1
fi

# --- general helpers -------------------------------------------------------
# Duplicated from Kali_Setup.sh. If you fix one, grep for the other.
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
require_distro kali
(( DRY_RUN )) && log_warn "Dry run: nothing below will actually change."

# ---------------------------------------------------------------------------
# 1. OS packages (apt)
# ---------------------------------------------------------------------------
# full-upgrade, not upgrade, and that is Kali's own documented instruction
# rather than a preference. On a rolling distribution packages and their
# dependencies churn constantly and removals are routine, so plain `upgrade`,
# which never removes anything and silently holds packages back instead,
# leaves the system progressively further behind. Kali's docs say it "isn't
# really useful, and can even be counter-productive".
#
# This also fixes an inconsistency in Kali_Setup.sh, which used full-upgrade
# at the start and plain upgrade in its own final pass.
#
# apt-get rather than apt: apt's manpage says its CLI "is designed as an
# end-user tool and its behaviour may change between versions".
if section 1 os; then
    run sudo apt-get update
    run sudo apt-get full-upgrade -y
    run sudo apt-get autoremove -y
fi

# ---------------------------------------------------------------------------
# 2. Snap packages
# ---------------------------------------------------------------------------
# Ghostty is the only snap Kali_Setup.sh installs. snapd already auto-
# refreshes about four times a day on its own schedule, so this mostly just
# brings that forward.
if section 2 snap; then
    if command_exists snap; then
        run sudo snap refresh
    else
        log_info "snap not installed, nothing to refresh"
    fi
fi

# ---------------------------------------------------------------------------
# 3. pipx applications
# ---------------------------------------------------------------------------
# badchars and pwncat live in pipx venvs. Unprivileged on purpose, matching
# how Kali_Setup.sh installs them: running pipx under sudo would operate on
# root's pipx home instead of yours.
if section 3 pipx; then
    if command_exists pipx; then
        run pipx upgrade-all
    else
        log_info "pipx not installed, run Kali_Setup.sh first"
    fi
fi

# ---------------------------------------------------------------------------
# 4. exploitdb / searchsploit
# ---------------------------------------------------------------------------
# searchsploit -u pulls the exploit database itself, which is the part that
# actually goes stale between apt upgrades. It returns non-zero in several
# ordinary conditions, so a failure here is reported and tolerated rather
# than allowed to kill the rest of the run.
if section 4 exploitdb; then
    if command_exists searchsploit; then
        if (( DRY_RUN )); then
            printf '    would run: searchsploit -u\n'
        elif ! searchsploit -u; then
            log_warn "searchsploit -u returned non-zero, continuing anyway"
        fi
    else
        log_info "searchsploit not installed, run Kali_Setup.sh first"
    fi
fi

# ---------------------------------------------------------------------------
# 5. Cloned tool repos under /opt
# ---------------------------------------------------------------------------
# Kali_Setup.sh clones around 35 tool repos into /opt. Rather than repeating
# that list here, where it would immediately start drifting out of sync, this
# discovers every git working tree under /opt and fast-forwards it. That also
# picks up anything you have cloned there by hand since.
#
# --ff-only for the same reason the setup script uses it: if a fast-forward
# isn't possible, because upstream rewrote history or you edited a file in
# place, that is something to look at rather than something to paper over
# with a merge commit.
#
# A repo that won't fast-forward is collected and reported at the end instead
# of aborting, since one dirty working tree shouldn't stop the other 34 from
# updating. This is the one place this script deliberately continues past a
# failure, hence the explicit `|| true`.
if section 5 clones; then
    if ! command_exists git; then
        log_info "git not installed, skipping"
    elif [[ ! -d /opt ]]; then
        log_info "/opt does not exist, nothing to update"
    else
        clone_failures=()
        clone_count=0
        while IFS= read -r -d '' gitdir; do
            repo="$(dirname "$gitdir")"
            clone_count=$((clone_count + 1))
            if (( DRY_RUN )); then
                printf '    would run: git -C %s pull --ff-only\n' "$repo"
                continue
            fi
            printf '    %s ... ' "$repo"
            if git -C "$repo" pull --ff-only --quiet 2>/dev/null; then
                printf 'ok\n'
            else
                printf 'FAILED\n'
                clone_failures+=("$repo")
            fi
        done < <(find /opt -maxdepth 5 -type d -name .git -print0 2>/dev/null || true)

        log_info "Checked $clone_count git clone(s) under /opt"
        if ((${#clone_failures[@]})); then
            log_warn "These would not fast-forward, check them by hand:"
            printf '      %s\n' "${clone_failures[@]}"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 6. Pinned downloads (report only)
# ---------------------------------------------------------------------------
# linPEAS/winPEAS and CyberChef are pinned to specific releases in
# Kali_Setup.sh, with sha256 hashes committed alongside them. That pinning is
# the point, so this deliberately does NOT update them: moving the version
# without updating the committed hashes would leave the repo describing
# something that is no longer on disk.
#
# What it does instead is tell you when a pin has fallen behind, so bumping
# it stays a deliberate, reviewed edit to Kali_Setup.sh.
if section 6 pins; then
    report_pin() {
        local name="$1" repo="$2" installed="$3" latest
        latest="$(curl -fsSL --max-time 20 "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null \
                  | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
        if [[ -z "$latest" ]]; then
            printf '    %-12s installed=%-24s latest=(lookup failed)\n' "$name" "$installed"
        elif [[ "$latest" == "$installed" ]]; then
            printf '    %-12s installed=%-24s up to date\n' "$name" "$installed"
        else
            printf '    %-12s installed=%-24s latest=%s  <-- pin is behind\n' "$name" "$installed" "$latest"
        fi
    }

    cyberchef_installed="(not installed)"
    [[ -f /opt/CyberChef/.installed-version ]] && cyberchef_installed="$(cat /opt/CyberChef/.installed-version)"
    peass_installed="(unknown)"
    [[ -f /opt/__PRIV_ESC/_LINUX/0-Start_linPEAS-carlospolop/linpeas.sh ]] && peass_installed="(pinned in Kali_Setup.sh)"

    if (( DRY_RUN )); then
        printf '    would check CyberChef and PEASS-ng pins against upstream\n'
    else
        report_pin CyberChef gchq/CyberChef "$cyberchef_installed"
        report_pin PEASS-ng carlospolop/PEASS-ng "$peass_installed"
        log_info "To move a pin, edit CYBERCHEF_VERSION or PEASS_TAG in Kali_Setup.sh"
        log_info "and update the committed sha256 hashes, then re-run it."
    fi
fi

# ---------------------------------------------------------------------------
# 7. Report
# ---------------------------------------------------------------------------
if section 7 report; then
    if [[ -f /var/run/reboot-required ]]; then
        log_warn "A reboot is required to finish applying these updates."
    else
        log_info "No reboot required."
    fi
fi

log_info "Update finished."
