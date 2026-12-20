# 🐧 Gnome_Setup

For a Debian or Ubuntu-family machine running GNOME. Installs dev tools, Brave, and the daily-driver apps I use, all through apt.

## Prerequisites

- A Debian/Ubuntu-family distro with apt
- `sudo` access
- An internet connection

## Getting started

1. Move into this folder.
   ```sh
   cd Gnome_Setup
   ```
2. Run the script as your normal user, not with `sudo`. It elevates internally only for the commands that need it.
   ```sh
   ./Gnome_Setup.sh
   ```
3. Let it run. It's safe to stop and re-run at any point, every step checks whether it's already done first. If it fails it names the section, line and command that failed.
4. Reboot when it asks.

The script is committed executable, so there's no `chmod +x` step. It's also fully standalone, no `source`, no data files, nothing read from elsewhere in the repo, so copying just `Gnome_Setup.sh` onto a machine works as well as cloning.

Afterwards, keep the machine current with [`Gnome_Update.sh`](Gnome_Update.sh) in this folder, see [`UPDATING.md`](../UPDATING.md). That matters here because a plain `apt upgrade` misses Slack, Obsidian and Ghostty (snaps) and Discord (a bare `.deb` with no repo behind it).

## What you get

**Base dev tools.** git, perl, python3 with pip3, build-essential, manpages-dev, and libpcap-dev, the basics you need to build things or write a quick script.

**Brave.** Installed straight from Brave's own signed apt repo, so it stays current whenever you run `apt upgrade`.

**The daily-driver apps:**

- **Discord**, for gaming and community voice or text chat.
- **Slack**, for work chat, from Slack's verified Snap. Their packagecloud apt repo is genuinely Slack-owned but isn't documented anywhere on slack.com, and its own GPG page contradictorily claims the repo has no signing keys, so this follows what Slack actually documents instead.
- **Visual Studio Code**, my everyday code editor, installed from Microsoft's official apt repo.
- **ProtonVPN**, for a VPN connection you can trust.
- **Spotify**, for music.
- **Signal**, for private messaging.
- **Claude Code**, for AI-assisted coding right from the terminal.

**Quality-of-life tools.** gedit for quick edits, tree and htop and glances for a better look at your files and system load, most as a friendlier pager than less, LibreOffice for anything that needs a full office suite, and two terminal emulators, terminator from apt and Ghostty from Snap. Ghostty doesn't publish an apt package, and despite reserving a Flathub app id, was never actually published there either, so Snap is the fallback here, it's the one Linux install option Ghostty's own project says is actually built by their own CI rather than a third party. Ghostty gets a starting config too: GitHub Dark (one of the themes it already ships bundled, no separate download involved) and a 140x40 startup window.

**Terminal-Customization.** Cloned to `/opt/Terminal-Customization` so it's ready to go, but nothing from it gets configured or run automatically. See the root README for how that's wired up.

**Favorites pinned to the GNOME dash.** Brave, Ghostty, Discord, Slack, Spotify, ProtonVPN, Signal, Obsidian and VS Code get pinned automatically, merged into whatever's already pinned there rather than replacing the list, so it never removes an app you've pinned yourself. apt and Snap don't agree on how to name the same app's `.desktop` file (Ghostty's Snap registers as `ghostty_ghostty.desktop`, not `ghostty.desktop`). The apt-derived IDs were checked against real packages; `slack_slack.desktop` and `obsidian_obsidian.desktop` follow snapd's documented convention but haven't been confirmed on a live install yet, since both apps only just moved to Snap. A wrong ID pins a dead launcher and nothing worse. Only does anything in an actual GNOME session, skips quietly otherwise.

**A `~/Dev` folder**, a plain, empty folder in your home directory for your own projects. It's separate from `/opt`, which is where this script clones its own tools, `~/Dev` is yours to fill with whatever you're working on.

**Sudo pwfeedback and a lecture message.** Because typing your password should at least show asterisks.

## Good to know

> **Note**
> GitHub Desktop used to be installed here from the community-maintained [`shiftkey/desktop`](https://github.com/shiftkey/desktop) apt repo, since GitHub itself doesn't publish an official Linux build. That's gone now, the fork hasn't been updated in over a year and isn't worth carrying as a dependency, use `git` from the terminal instead (or install [GitHub's official `gh` CLI](https://cli.github.com/) separately, if you want one).

> **Note**
> ProtonVPN installs from a version-pinned `.deb`, because ProtonVPN doesn't offer a stable "latest" URL for it. If that install step starts failing, grab a current version from [their Linux download page](https://protonvpn.com/support/linux-vpn-tool/) and update the script. That bootstrap `.deb` drops its own apt keyring silently, so the script fetches ProtonVPN's published key fresh at runtime and checks its fingerprint against what actually landed on disk before trusting the repo it configured, instead of assuming an opaque postinst script did the right thing.

> **Note**
> Discord installs from the vendor's own official `.deb`, the install path the vendor actually recommends. It doesn't publish a checksum or signature for that file anywhere, checked directly, so trust here tops out at HTTPS transport security, there's no further verification step available on Discord's side. A Flatpak build exists and was checked (Flathub-signed), but the official `.deb` is the preferred install here.

> **Note**
> Claude Code installs via a user-owned npm prefix (`~/.npm-global`), not `sudo npm install -g`. A sudo'd npm install runs that package's (and its dependencies') postinstall scripts as root, more privilege than an npm install needs. The PATH addition lives in an `/etc/profile.d` drop-in rather than your shell rc file, consistent with this repo's shell customization staying out of Terminal-Customization's territory.

> **Note**
> Snap is used for Ghostty, Slack and Obsidian, so this script installs `snapd`. That's new infrastructure beyond the usual apt/Flatpak, added specifically because it's the only Linux install option for Ghostty that Ghostty's own project describes as built by their own CI rather than a third party, every other option (a community apt script, an AppImage) carries an explicit tampering-risk warning from Ghostty's own docs.

> **Note**
> Favorites pinning (`pin_gnome_favorites`, defined inside the script) only does anything if `gsettings` can actually reach a GNOME Shell session, it warns and skips rather than failing the script if you're running this over SSH or from a bare TTY before your first graphical login. Run the script again from an actual desktop session afterward if that happens and you still want the pins.

> **Note**
> Ghostty's defaults only get set the first time, `configure_ghostty_defaults` (defined inside the script) checks `~/.config/ghostty/config` for each key it writes (`theme`, `window-width`, `window-height`) and leaves any you've since set by hand alone, filling in only the ones that are missing.

> **Note**
> **Spotify was broken here and is now fixed.** This script fetched signing key `5E3C45D7B312C643`, but Spotify's apt repo is signed by `5384CE82BA52C83A`. The old key is still downloadable, so nothing failed at fetch time, the repo just couldn't be verified at `apt-get update`. Found by fetching the repo's own `InRelease` and reading which key actually signed it, which is now the check applied to every repo this script adds.

> **Note**
> Brave, VS Code and Signal now install via deb822 `.sources` files rather than one-line `.list` entries, because all three vendors migrated their published instructions and Brave's own installer deletes the legacy `.list`. Brave and Signal publish the file, so it's fetched verbatim; Microsoft documents the stanza but doesn't host the file, so that one is written out. Each step removes the superseded `.list`, since having both produces duplicate-source warnings.

> **Note**
> Claude Code comes from Anthropic's apt repo now, not npm. That deleted the whole `$HOME/.npm-global` prefix and `/etc/profile.d` PATH drop-in this script used to carry purely to avoid `sudo npm install -g`. `nodejs`/`npm` are still installed, but as general dev tools, nothing here depends on them.

> **Note**
> If a run fails, it names the section, line and command, and every later section was skipped. Fix the cause and re-run. Set `SKIP_DISTRO_CHECK=1` to run this somewhere that isn't Debian/Ubuntu.

Atom, the VirtualBox guest additions, and a hardcoded Go 1.16 install used to be part of this script. They're gone now: Atom is discontinued, VirtualBox wasn't actually in use, and Go is better installed straight from apt if you ever need it.
