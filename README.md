# 🐧 Linux-System-Setup

My personal machine provisioning scripts. Instead of clicking through the same installs every time I set up a new box, I run one script and it handles everything: system updates, dev tools, browsers, and the apps I use every day.

![Shell](https://img.shields.io/badge/shell-bash-4EAA25?style=flat-square&logo=gnu-bash&logoColor=white)
![Package Managers](https://img.shields.io/badge/package%20managers-apt%20%7C%20dnf-0091BD?style=flat-square)
![Idempotent](https://img.shields.io/badge/idempotent-yes-3EC669?style=flat-square)
![License](https://img.shields.io/badge/license-MIT-brightgreen?style=flat-square)

## Pick your machine

| Target | What it is | Setup guide |
|---|---|---|
| 🐧 GNOME | Debian/Ubuntu-family desktop, mostly `apt` | [`Gnome_Setup/README.md`](Gnome_Setup/README.md) |
| 🎩 Fedora | Fedora GNOME desktop, mostly `dnf` | [`Fedora_Setup/README.md`](Fedora_Setup/README.md) |
| 🐉 Kali | Pentest box: recon tools, priv-esc scripts, payloads | [`Kali_Setup/README.md`](Kali_Setup/README.md) |

Each target has a matching `*_Update.sh` next to its setup script. See [`UPDATING.md`](UPDATING.md) for what they cover and how to put one on a schedule.

GNOME and Fedora install the same set of apps through their own package manager, so it doesn't matter which one you started on, the muscle memory carries over.

## What you actually get

- **One script per machine.** No clicking through app stores or copy-pasting install commands from memory.
- **Safe to re-run.** Every step checks whether it's already done before doing anything, so running the script again just catches you up instead of reinstalling everything from scratch.
- **Standalone.** Each script is one self-contained file. No `source`, no shared library, no data files, no dependency on where the repo lives. Copy a single `.sh` to a machine and run it. That costs some duplication between scripts, deliberately, so that reading any one of them top to bottom tells you the whole story.
- **Whatever route the vendor actually supports.** Not "native packages where possible", but specifically the route each app's own vendor publishes and stands behind, checked against their documentation rather than assumed. That means real vendor repos for Brave, VS Code, Signal, Spotify, ProtonVPN and Claude Code; vendor snaps for Slack, Spotify-on-Fedora and Obsidian, where no native package exists; a vendor-signed AppImage for Signal on Fedora, which has no rpm at all; and a bare `.deb`/`.rpm` for Discord, which runs no repo. Where the only option is third-party, the per-target README says so plainly instead of glossing it.
- **Tells you when it breaks.** A failure reports which numbered section died, on which line, and which command, and reminds you the script is safe to re-run.
- **The daily-driver app set.** Discord, Slack, VS Code, ProtonVPN, Spotify, Brave, Signal, Obsidian, and Claude Code, on both desktop targets.
- **Key apps pinned to the GNOME dash.** Merged into whatever's already pinned rather than replacing the list. `Gnome_Setup` and `Fedora_Setup` only, `Kali_Setup` doesn't install most of these apps or default to GNOME.
- **A `~/Dev` folder on every target.** A personal workspace for your own projects, kept separate from `/opt`, where every script clones its own tool installs. Kali also keeps its existing `~/HACKING` folder for engagement work, unrelated to `~/Dev`.

## How the pieces fit together

```
  Gnome_Setup/              Fedora_Setup/             Kali_Setup/
  ├── Gnome_Setup.sh        ├── Fedora_Setup.sh       ├── Kali_Setup.sh
  ├── Gnome_Update.sh       ├── Fedora_Update.sh      ├── Kali_Update.sh
  └── README.md             └── README.md             └── README.md

  apt + snaps,              dnf + snaps,              apt + snaps + pipx,
  daily-driver apps        daily-driver apps        pentest tooling
```

Six files, no shared code between them. This repo used to have a `lib/common.sh` that all three sourced; that's gone, along with the `SCRIPT_DIR`/`REPO_ROOT` dance that existed only to find it. Each script now carries its own copy of the general helpers (logging, the failure trap, git clone-or-pull, the sudo lecture, the reboot prompt).

That's a real trade, made on purpose. The cost is that fixing a shared helper means fixing it in up to six files. The benefit is that any one script is a complete, readable, copyable artifact, and that the per-app reasoning, key URLs, repo definitions and package lists stay visible in the file you're reading instead of behind a function name in another one. If you change a helper, grep the siblings for its name.

## Getting started

```bash
git clone https://github.com/cameronww7/Linux-System-Setup.git
cd Linux-System-Setup/<Gnome_Setup|Fedora_Setup|Kali_Setup>/
./<Gnome_Setup|Fedora_Setup|Kali_Setup>.sh   # don't run this with sudo, it calls sudo itself when it needs to
```

The scripts are committed executable, so no `chmod +x` step. And since each one is standalone, cloning is a convenience rather than a requirement, copying the single `.sh` you want onto the machine works just as well.

Each script refuses to run on the wrong distro before it changes anything, so pointing `Fedora_Setup.sh` at a Debian box stops immediately instead of failing halfway through. Set `SKIP_DISTRO_CHECK=1` if you're doing that deliberately.

> **Warning**
> These scripts have been reviewed carefully and their helpers unit-tested, but they still haven't been run end-to-end against a live install of any of the three targets. Try the first run on a disposable VM before trusting it on a machine you care about.
>
> Two things to check first on a real box, both flagged in comments at the relevant lines: the `.desktop` IDs for the snap- and rpm-installed apps follow documented conventions but haven't been confirmed against real packages, and Kali's move from pip to Kali's own `python3-*` packages changes which versions you get.

## If a run fails partway through

It'll tell you where. A failure prints the section number and name, the line, the exit code, and the failing command:

```
[x] FAILED in section 4 (Productivity apps) at line 819 (exit 7)
[x] Command: curl "${CURL_OPTS[@]}" -o "$signal_tmp/signal.AppImage" "https://..."
[x] Sections after this one did NOT run. This script is safe to re-run once the cause is fixed, it skips whatever already succeeded.
```

Sections run in order, so everything after the failure was skipped. Fix the cause and run the script again, it picks up where it left off rather than redoing what already worked.

## Keeping it updated

Run the matching `*_Update.sh`. Re-running a *setup* script also works and will catch up anything newly added, but the update script is the one that covers every install route, including the snaps, the AppImage, and Kali's git clones that no package manager touches.

See [`UPDATING.md`](UPDATING.md) for the full picture, including `--dry-run`, per-section flags, and how to run one on a systemd timer.

## Terminal customization

Shell setup (prompt, plugins, `.zshrc`) isn't part of this repo. It lives in a separate project I maintain, [Terminal-Customization](https://github.com/cameronww7/Terminal-Customization). Each script here clones that repo to `/opt/Terminal-Customization` so it's available, but doesn't configure or run anything from it. That's entirely up to Terminal-Customization to handle.

## A bit of history

This repo used to be two scripts that had drifted pretty far apart: a generic `Linux_Setup` and a `Kali_Setup` that had absorbed a separate old repo along the way. Both had picked up dead installs (Atom, a hardcoded old Go version), deprecated `apt-key` usage, and a handful of genuinely broken paths and commands. The 2026 rewrite fixed all of that, added the Fedora target, made every script idempotent, and split shell customization out into its own repo.

A later pass in December 2026 went after a different kind of drift, the kind that accumulates without anyone touching the file. Vendors had moved: Brave, Microsoft and Signal had migrated to deb822 `.sources`, Discord had started publishing an rpm, Anthropic had shipped real apt and dnf repos for Claude Code, and Spotify had rotated the signing key its apt repo is verified against, which had quietly broken that install outright. Kali had also made system `pip install` refuse to run at all (PEP 668), which would have aborted a Kali run around section 12 of 24. That pass fixed those, dropped `lib/common.sh` so each script stands alone, and added the update scripts.

## License

[MIT](LICENSE). Do whatever you want with it.
