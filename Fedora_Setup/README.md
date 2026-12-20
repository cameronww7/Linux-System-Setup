# 🎩 Fedora_Setup

For a Fedora machine running GNOME. It mirrors `Gnome_Setup/` app for app, just through dnf instead of apt. If you want the reasoning behind what's installed, that folder's README has the full rundown.

## Prerequisites

- Fedora with dnf (the script checks, and refuses to run elsewhere unless you set `SKIP_DISTRO_CHECK=1`)
- `sudo` access
- An internet connection

## Getting started

1. Move into this folder.
   ```sh
   cd Fedora_Setup
   ```
2. Run the script as your normal user, not with `sudo`. It elevates internally only for the commands that need it.
   ```sh
   ./Fedora_Setup.sh
   ```
3. Let it run. It's safe to stop and re-run at any point, every step checks whether it's already done first. If it fails it names the section, line and command that failed.
4. Reboot when it asks.

The script is committed executable, so there's no `chmod +x` step. It's also fully standalone, no `source`, no data files, nothing read from elsewhere in the repo, so copying just `Fedora_Setup.sh` onto a machine works as well as cloning.

Afterwards, keep the machine current with [`Fedora_Update.sh`](Fedora_Update.sh) in this folder, see [`UPDATING.md`](../UPDATING.md). That matters more here than it looks: a plain `dnf upgrade` misses Slack, Spotify and Obsidian (snaps) and Signal (an AppImage).

## What you get

This mirrors [`Gnome_Setup`](../Gnome_Setup/README.md#what-you-get) almost exactly, just through dnf instead of apt. The dev tools, Terminal-Customization clone, `~/Dev` folder, and sudo message are the same idea, only the package names change: the `Development Tools` group instead of `build-essential`, `man-pages` instead of `manpages-dev`, `libpcap-devel` instead of `libpcap-dev`. Brave installs from Brave's own official dnf repo instead of an apt one, but same browser, same deal.

Quality-of-life tools are the same list too (gedit, tree, htop, glances, most, LibreOffice, terminator, Ghostty), except for how Ghostty gets installed, it isn't in Fedora's repos or RPM Fusion and isn't on Flathub at all, so it comes from a Fedora COPR instead. See [Where each app actually comes from](#where-each-app-actually-comes-from) for why, and why that differs from `Gnome_Setup`'s answer to the same problem.

Where things genuinely diverge is the daily-driver apps, because several vendors publish nothing Fedora-native at all:

| App | Comes from | Why |
|---|---|---|
| **Visual Studio Code** | Microsoft's dnf repo | Vendor runs a real repo |
| **ProtonVPN** | ProtonVPN's dnf repo | Vendor runs a real repo, bootstrapped by a signed rpm |
| **Claude Code** | Anthropic's dnf repo | Vendor runs a real repo (this used to be `sudo npm install -g`) |
| **Discord** | Discord's own `.rpm` | Vendor ships an rpm but no repo, so it self-updates in-app |
| **Slack** | Slack's verified Snap | No dnf repo; their `.rpm` is an `.el8` build and Fedora isn't in Slack's support matrix |
| **Spotify** | Spotify's official Snap | No rpm or dnf repo exists at all |
| **Obsidian** | Obsidian's own Snap | No rpm published in any form |
| **Signal** | Signal's signed AppImage | No rpm, no dnf repo, no official Flatpak |

Brave, Ghostty, Discord, Slack, Spotify, ProtonVPN, Signal, Obsidian and VS Code also get pinned to the GNOME dash, merged into whatever's already pinned rather than replacing the list. See [Where each app actually comes from](#where-each-app-actually-comes-from) for which `.desktop` IDs were verified against real packages and which are still unconfirmed.

## Where each app actually comes from

The rule here is not "prefer native packages", it's **use whatever route the app's own vendor publishes and supports**, checked against their documentation rather than assumed. On Fedora that produces an uncomfortable spread, because several vendors publish nothing for Fedora at all. Each case is spelled out below rather than averaged into a tidy priority list.

Every repo below was verified by fetching its metadata and confirming the key this script installs is the key that actually signs it, not merely that the key URL resolves. That check is what caught a broken install on the `Gnome_Setup` side.

**Fedora's own repos:** curl, git, perl, python3, python3-pip, man-pages, libpcap-devel, the `development-tools` group, gedit, tree, htop, glances, most, LibreOffice, terminator, nodejs, npm.

**The vendor's own dnf repo**, their signed infrastructure:

- **Brave**, from Brave's dnf repo. The `.repo` file is fetched from Brave rather than written here, so the base URL and key path come from the vendor. It uses `$basearch`, where this script previously hardcoded `x86_64`.
- **Visual Studio Code**, from Microsoft's dnf repo, key `microsoft.asc`. Deliberately not the newer `microsoft-2025.asc`, which applies only to repos created after April 2025, this one predates that and is still signed by the original key (confirmed: `EB3E94ADBE1229CF`).
- **Claude Code**, from Anthropic's own dnf repo. This used to be `sudo npm install -g`, which Anthropic's docs explicitly warn against, root npm runs package lifecycle scripts as root and a root-installed copy can never self-update.
- **ProtonVPN**, from ProtonVPN's dnf repo, bootstrapped by a signed release rpm. Fedora is the one platform where Proton publishes a GPG fingerprint to check against.

**The vendor's own rpm, no repo behind it:**

- **Discord** now publishes a first-party rpm, which it didn't when this script was written, so it no longer goes through Flatpak. No signature or checksum is published for it, so HTTPS transport is the ceiling of verification available, that's a fact about what Discord ships, not an oversight here. There's no repo either, so it never sees a `dnf upgrade`; the client self-updates in place.

**The vendor's own Snap**, for apps that publish nothing Fedora-native. This is new, and it reverses a previous position in this README that the script "doesn't touch Snap at all":

- **Spotify** publishes no rpm and no dnf repo (`repository.spotify.com` has no rpm path at all). Its download page lists the Snap, from Spotify's verified store account, as the cross-distro option it supports. Worth knowing Spotify also says the Linux client "is currently not a platform that we actively support".
- **Slack** publishes no dnf repo. It does offer a direct `.rpm`, but that's an `.el8` build and Slack's stated support matrix is "Ubuntu and RHEL", which doesn't include Fedora. The Snap comes from Slack's verified account and is linked from their download page.
- **Obsidian** publishes no rpm in any form, confirmed against their release feed. The Snap is published by Obsidian's own store account.

**A vendor-signed AppImage**, for the one app with no packaged route whatsoever:

- **Signal** publishes no rpm, no dnf repo, and no official Flatpak, and has declined to for years, their stated reason being that they sign `.deb`s with `aptly`, which has no rpm equivalent in their pipeline. The AppImage is the only vendor-supported, vendor-signed route onto Fedora. This script downloads it with its detached signature, verifies it against Signal's published key (`4B16B7232DFAA439AD791002EF9F501F13EED94C`) in a throwaway keyring before trusting it, and only then installs it. It also writes a `.desktop` entry by hand, because the AppImage ships none and Signal's own instructions don't create one.

**A Fedora COPR**, the genuine last resort, used only for **Ghostty**. Worth being blunt: Ghostty's own install documentation states the project "only officially distributes prebuilt binaries for macOS", so there is no vendor-supported Fedora route at all. `com.mitchellh.ghostty` is still unpublished on Flathub (confirmed, the API returns 404), and Fedora appears only under Ghostty's "Community Binaries" heading, which carries an explicit tampering warning. `scottames/ghostty` was checked before being used: it builds on Fedora's own COPR infrastructure from a public spec and is signed with a COPR-issued per-project key. Lower trust than everything above and Fedora disclaims any review of COPR contents, but it's a real auditable pipeline rather than an opaque binary.

### What this script no longer uses

**Flatpak**, at all. Discord, Slack, Spotify and Signal all used to come from Flathub. Three of those listings are explicitly unverified and disclaim any vendor affiliation, Spotify's says outright it is "not verified by, affiliated with, or supported by Spotify", and Signal's says it "is not necessarily endorsed or officially maintained by the upstream developers". A Flathub *verified* badge is also weaker than it looks: it proves app-ID ownership, not vendor maintenance. Discord's and Obsidian's listings are both verified and community-packaged, and Obsidian's page says plainly it is "verified by the Obsidian team but isn't supported".

**Pinning to the GNOME dash** needs the exact `.desktop` ID each package registers, which isn't predictable from the app name, dnf, Snap and a hand-written AppImage entry all name things differently. ProtonVPN's `proton-vpn-gnome-desktop` is an empty meta-package whose actual `.desktop` file (`proton.vpn.app.gtk.desktop`) belongs to the `proton-vpn-gtk-app` it depends on, and Ghostty's COPR build ships under the reserved-but-unpublished `com.mitchellh.ghostty.desktop`. Both were confirmed against real packages.

> **The IDs for the newly moved apps have not been.** Discord's rpm should register `discord.desktop`, and the snaps should follow snapd's `<snap>_<app>.desktop` convention, but "should" is exactly what this repo has been bitten by before. Treat `discord.desktop`, `slack_slack.desktop`, `spotify_spotify.desktop` and `obsidian_obsidian.desktop` as unconfirmed until a real run checks them. A wrong ID pins a dead launcher and breaks nothing else.

## Good to know

> **Note**
> GitHub Desktop used to be installed here from the community-maintained [`shiftkey/desktop`](https://github.com/shiftkey/desktop) rpm repo, since GitHub itself doesn't publish an official Linux build. That's gone now, the fork hasn't been updated in over a year and isn't worth carrying as a dependency, use `git` from the terminal instead (or install [GitHub's official `gh` CLI](https://cli.github.com/) separately, if you want one).

> **Note**
> ProtonVPN installs from a version-pinned `.rpm` matched to your Fedora release using `rpm -E %fedora`. This pin goes stale regularly, it has now been bumped twice (most recently `1.0.4-1` to `1.0.5-1`). If the step starts failing, get the current version from [Proton's Fedora install page](https://protonvpn.com/support/official-linux-vpn-fedora) and update the script. Note Proton's published GPG fingerprint for Fedora is per-release, so it changes when Fedora does.

> **Note**
> **This script does now use Snap**, which an earlier version of this README said it never would. Slack, Spotify and Obsidian publish nothing Fedora-native and point at their own Snaps as the supported route, so insisting on no-Snap meant installing community-packaged Flatpaks their vendors explicitly disclaim. The old blanket priority order (official repo > vendor repo > signed rpm > Flatpak > COPR > Snap) was ranking package *formats*; what actually matters is who stands behind the package. Ghostty still comes from the COPR rather than its Snap, because Ghostty's Snap is published by an external maintainer, see the section above.

> **Note**
> Favorites pinning (`pin_gnome_favorites`, defined inside the script) only does anything if `gsettings` can actually reach a GNOME Shell session, it warns and skips rather than failing the script if you're running this over SSH or from a bare TTY before your first graphical login. Run the script again from an actual desktop session afterward if that happens and you still want the pins.

> **Note**
> Ghostty gets a starting config: GitHub Dark, one of the themes it already ships bundled (confirmed via `ghostty +list-themes`), no separate download involved, plus a 140x40 startup window (`window-width`/`window-height`, in columns and rows). Only set the first time, `configure_ghostty_defaults` checks `~/.config/ghostty/config` for each of those keys first and leaves any you've since set by hand alone, filling in only the ones that are missing.

> **Note**
> Claude Code comes from Anthropic's dnf repo, not npm. A repo install doesn't self-update the way Anthropic's native installer does, so it updates with the rest of dnf, which is what `Fedora_Update.sh` is for. `nodejs`/`npm` are still installed, but only as general dev tools now, nothing in this script depends on them.

> **Note**
> If a run fails, it names the section, line and command, and everything after that section was skipped. Fix the cause and re-run. Set `SKIP_DISTRO_CHECK=1` to run this on something that isn't Fedora.
