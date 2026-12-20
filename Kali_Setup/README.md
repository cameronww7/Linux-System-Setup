# 🐉 Kali_Setup

For a Kali Linux pentest box. This one is focused entirely on tooling: recon and enumeration tools, a privilege-escalation script tree, and payload scripts. It doesn't install any desktop productivity apps like Discord or Slack, that's what `Gnome_Setup/` and `Fedora_Setup/` are for. It also doesn't touch zsh or shell configuration at all. That's handled by a separate project I maintain, [Terminal-Customization](https://github.com/cameronww7/Terminal-Customization), which this script clones but doesn't configure or run.

## Prerequisites

- Kali Linux
- `sudo` access
- An internet connection

## Getting started

1. Move into this folder.
   ```sh
   cd Kali_Setup
   ```
2. Run the script as your normal user, not with `sudo`. It elevates internally only for the commands that need it.
   ```sh
   ./Kali_Setup.sh
   ```
3. Let it run. It's safe to stop and re-run at any point: existing git clones get pulled instead of re-cloned, existing packages get skipped, and nothing gets duplicated. If it fails it names the section, line and command, which matters here, there are 24 sections.
4. Reboot when it asks.

The script is committed executable, so there's no `chmod +x` step. It's also fully standalone, no `source`, no data files, nothing read from elsewhere in the repo, so copying just `Kali_Setup.sh` onto a machine works as well as cloning.

Afterwards, keep the box current with [`Kali_Update.sh`](Kali_Update.sh) in this folder, see [`UPDATING.md`](../UPDATING.md). That matters more here than on the desktop targets: apt alone misses the ~35 git clones under `/opt`, the pipx venvs, the exploit database and the pinned release artifacts, which are exactly the parts that hurt when they go stale on a pentest box.

## What you get

**Brave.** Installed from Brave's own signed apt repo, so it stays current whenever you run `apt upgrade`.

**LibreOffice**, for writing up reports without switching to another machine.

**Build and dev toolchain.** git, python3 with pip3, build-essential, the libffi and libssl dev headers, mingw-w64 for cross-compiling to Windows, a JDK, and Go, since a handful of the tools below get built from source rather than installed as packages.

**Fonts.** fonts-powerline, fonts-hack, fonts-font-awesome, and fonts-powerlinesymbols, so your prompt renders its glyphs correctly once Terminal-Customization sets one up.

**Editors.** VS Code and gedit.

**System and quality-of-life tools.** tree, htop, glances, and most for a better look at what's running, plus ssh, rdesktop, freerdp-x11, ansible, autojump, and acpi for the remote-access conveniences a pentest box tends to need. Two terminal emulators come along too, terminator from apt and Ghostty from Snap. Ghostty doesn't publish an apt package, and despite reserving a Flathub app id, was never actually published there either, so Snap is the fallback here, it's the one Linux install option Ghostty's own project says is actually built by their own CI rather than a third party. Ghostty gets a starting config too: GitHub Dark (one of the themes it already ships bundled, no separate download involved) and a 140x40 startup window.

**Recon and enumeration tools.** gobuster, sslscan, nikto, joomscan, wpscan, smbmap, enum4linux, dnsrecon, odat, ffuf, nbtscan, nmap, onesixtyone, oscanner, smbclient, snmp, sipvicious, tnscmd10g, whatweb, smtp-user-enum, nishang, finalrecon, feroxbuster, redis-tools, wkhtmltopdf, crunch, nmapAutomator, naabu, and AutoRecon, basically everything you'd reach for during the recon phase of an engagement.

**Exploitation tools.** searchsploit and exploitdb, impacket (both `impacket-scripts` for the CLI tools and `python3-impacket` for what you `import` in your own scripts, they're not duplicates), pwntools, and CyberChef.

**Python libraries for scripting**, all from Kali's own `python3-*` packages rather than pip: termcolor, requests, dnspython, psutil, pwntools, impacket, and xlrd (that last one is specifically a Windows-Exploit-Suggester dependency). `badchars` is the one with no Kali package at all, so it comes from pipx. See the notes below for why this changed.

**A privilege-escalation script tree**, cloned under `/opt/__PRIV_ESC/`: linPEAS/winPEAS, LinEnum, linux-exploit-suggester, Watson, Sherlock, PowerSploit, SharpUp, Seatbelt, and about 15 more Windows and Linux priv-esc references, organized into `_LINUX` and `_WINDOWS` subfolders.

**Payload and recon scripts**, cloned under `/opt/_Payload_Scripts/`: PayloadsAllTheThings, msfpc, shellerator, sumrecon, pwncat, gimmeSH, assetfinder, and SecLists. SecLists also feeds the generated `mega-dirbuster.txt` wordlist and the UTF-8-converted `rockyou-UTF8.txt`, so you get clean versions of both without touching them by hand.

**A `~/HACKING` working directory**, created and ready to use as scratch space for whatever engagement you're working on, plus a separate `~/Dev` folder for your own scripts and projects that aren't tied to a specific engagement.

**Sudo pwfeedback and a lecture message**, since you'll be typing your password after nearly every other command on a box like this.

## Good to know

> **Note**
> linPEAS and winPEAS pin a specific PEASS-ng release tag and verify each download's sha256 before using it, rather than pulling from GitHub's `/releases/latest/` redirect. PEASS-ng doesn't publish its own checksums for these files (checked directly, no `.sha256`/`SHASUMS` asset exists in its releases), so the hashes checked against are ones this repo computed itself at pin time, not a vendor-published guarantee, they still catch a corrupted download or an unexpected change to the pinned release. Bumping to a newer release means updating both the tag and the four hashes together.
>
> That claim used to be true only on a first run. Each download went straight to its final filename and the whole step was guarded on that filename existing, so an interrupted transfer left a truncated file in place and every later run skipped both the re-download *and* the checksum, using the bad file unverified from then on. Downloads now land in a `.part` file and are only moved into place once the hash matches, so the verification holds on re-runs too.

> **Note**
> Every other tool in the priv-esc tree and payload/recon scripts sections (25+ git clones) intentionally floats on each upstream repo's default branch, unpinned, and re-pulls on every re-run. That's a deliberate choice, not an oversight: these are living pentest tools that need new CVEs, modules, and fixes to stay useful for real engagements, and pinning 25+ single-maintainer repos to fixed commits would mean this script's freshness turns into manual upkeep forever. The tradeoff: a compromised upstream commit on any of them would get pulled in silently on the next run, same as it would with a manual `git pull` on any of these tools outside this script.

> **Note**
> SecLists is installed once through `git clone` and kept current on re-runs. There used to be a second, duplicate copy installed through apt too, that's gone now.

> **Note**
> Ghostty being installed via Snap means this script installs `snapd` too, still the only place in this script that touches Snap. That's new infrastructure beyond the usual apt, added specifically because it's the only Linux install option for Ghostty that Ghostty's own project describes as built by their own CI rather than a third party, every other option (a community apt script, an AppImage) carries an explicit tampering-risk warning from Ghostty's own docs.

> **Note**
> Ghostty's defaults only get set the first time, `configure_ghostty_defaults` (defined inside the script) checks `~/.config/ghostty/config` for each key it writes (`theme`, `window-width`, `window-height`) and leaves any you've since set by hand alone, filling in only the ones that are missing.

> **Note**
> **This script used to abort partway through on current Kali.** Every `pip install` ran as `sudo python3 -m pip install`, which Kali now refuses outright because its system Python is marked externally-managed (PEP 668). Under `set -e` the first one killed the run around section 12 of 24, so half the toolchain never installed. Checking each package against Kali's own `kali-rolling` index turned out to resolve most of it: `xlrd`, `termcolor`, `requests`, `dnspython`, `psutil`, `pwntools`, `impacket` and `autorecon` are all packaged by Kali and now come from apt. Only `badchars` and `pwncat` are left, via `pipx`, unprivileged.

> **Note**
> **`pwncat` is a name collision worth knowing about.** Kali ships a package called `pwncat`, but it's [cytopia/pwncat](https://github.com/cytopia/pwncat), "netcat on steroids", not [calebstewart/pwncat](https://github.com/calebstewart/pwncat), the post-exploitation platform this script installs. Installing the apt package would silently give you a different tool under the right name, so this one stays on pipx deliberately.

> **Note**
> If a run fails, it names the section, line and command, and every later section was skipped. Fix the cause and re-run. Set `SKIP_DISTRO_CHECK=1` to run this somewhere that isn't Kali.
