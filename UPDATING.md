# Keeping a machine updated

Each target has an update script next to its setup script:

| Target | Script | Covers |
|---|---|---|
| 🐧 GNOME | [`Gnome_Setup/Gnome_Update.sh`](Gnome_Setup/Gnome_Update.sh) | apt, snaps, flatpaks |
| 🎩 Fedora | [`Fedora_Setup/Fedora_Update.sh`](Fedora_Setup/Fedora_Update.sh) | dnf, snaps, flatpaks, the Signal AppImage |
| 🐉 Kali | [`Kali_Setup/Kali_Update.sh`](Kali_Setup/Kali_Update.sh) | apt, snaps, pipx, exploitdb, ~35 git clones under `/opt`, pinned-release report |

They exist because no single package manager covers everything these scripts install. Each app comes from whichever route its own vendor supports, and those routes don't share an update mechanism. On Fedora, `dnf upgrade` quietly misses Slack, Spotify and Obsidian (snaps) and Signal (an AppImage). On Kali the gap is wider and matters more: the tool repos, the exploit database and the priv-esc scripts are the parts that actually go stale, and a six-month-old exploit database on a pentest box is worse than merely old.

## Running one by hand

```bash
./Fedora_Setup/Fedora_Update.sh              # everything
./Fedora_Setup/Fedora_Update.sh --dry-run    # print what would run, change nothing
./Kali_Setup/Kali_Update.sh --only clones    # just the git repos under /opt
./Kali_Setup/Kali_Update.sh --skip os        # everything except the apt upgrade
./Kali_Setup/Kali_Update.sh --help
```

`--only` and `--skip` are repeatable and match either the section number or its name, so `--skip 3` and `--skip flatpak` mean the same thing. Run `--help` for the section list, which differs per target.

Run them as your normal user, never with `sudo`. They call `sudo` themselves, and only for the commands that actually need it. Sudo is acquired the first time it's genuinely needed, so `--dry-run` and root-free sections like `--only pins` never prompt at all.

### What they deliberately don't do

- **They never move a pinned version.** Kali pins CyberChef and the PEASS-ng release and commits sha256 hashes alongside them. Section `pins` reports when a pin has fallen behind upstream and leaves it alone, because bumping it means editing `CYBERCHEF_VERSION` or `PEASS_TAG` in `Kali_Setup.sh` *and* updating the committed hashes. Auto-bumping would leave the repo describing something no longer on disk.
- **They never install anything new.** That's the setup script's job. If a section reports a tool missing, run the setup script.
- **They can't update Discord on apt.** Discord publishes a bare `.deb` with no repo behind it, so there's no `apt upgrade` path. It self-updates when you launch it.
- **`snap refresh` is mostly redundant.** snapd already auto-refreshes about four times a day on a schedule held in its own state, not in a systemd timer. Including it just means the refresh also happens when you ask.

## Running one on a schedule

systemd timers rather than cron, for a few concrete reasons: Fedora no longer installs cron by default, `Persistent=` catches up a run missed while the machine was off (cron has no equivalent without anacron), and `RandomizedDelaySec=` avoids every machine hitting the mirrors at the same second.

### 1. Let the scheduled run use sudo without a password

A timer can't type a password. Without this step a scheduled run fails immediately with `sudo needs a password but there is no terminal to ask on`.

> **Warning — read this before you do it**
> A `NOPASSWD` rule for `dnf` or `apt-get` is **effectively passwordless root for your user**. Either one can install an arbitrary package, and packages run arbitrary scripts as root. Restricting the rule to the update script's path is no stronger unless that script is root-owned and not writable by you — otherwise you can simply edit what the rule lets you run as root.
>
> That is a real trade, not a formality. It is reasonable on a single-user laptop you already unlock, and not reasonable on a shared or exposed box. If you'd rather not take it, skip to [Without a NOPASSWD rule](#without-a-nopasswd-rule).

Add a drop-in with `visudo`, which refuses to save a file that would break sudo:

```bash
sudo visudo -f /etc/sudoers.d/99-linux-system-setup-update
```

On Fedora:

```
cameronww7 ALL=(root) NOPASSWD: /usr/bin/dnf, /usr/bin/snap, /usr/bin/flatpak
```

On Debian/Ubuntu/Kali:

```
cameronww7 ALL=(root) NOPASSWD: /usr/bin/apt-get, /usr/bin/snap, /usr/bin/flatpak
```

Replace the username with your own. Note this is a *separate* file from the `99-linux-system-setup` drop-in the setup scripts write for the sudo lecture, so re-running a setup script won't overwrite it and removing it won't disturb the lecture.

Check it took effect:

```bash
sudo -n true && echo "passwordless sudo works"
```

### 2. Write the service and timer units

Two units, same basename. A `.timer` activates the `.service` next to it. These are user units, so they live in `~/.config/systemd/user/` and run as you, which is what you want for the per-user parts (`flatpak --user`, pipx, the git clones you own).

`~/.config/systemd/user/linux-system-update.service`:

```ini
[Unit]
Description=Update everything Linux-System-Setup installed
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
# Absolute path: a timer has no notion of your shell's working directory.
ExecStart=%h/Dev/Linux-System-Setup/Fedora_Setup/Fedora_Update.sh
```

`~/.config/systemd/user/linux-system-update.timer`:

```ini
[Unit]
Description=Weekly Linux-System-Setup update

[Timer]
OnCalendar=Sun 10:00
# Run once on next boot if the machine was off when this was due. Fires once
# to catch up, not once per missed occurrence, and does nothing the very
# first time the timer is started.
Persistent=true
# Spread the start over up to an hour so every machine doesn't hit the
# mirrors at the same instant.
RandomizedDelaySec=1h

[Install]
WantedBy=timers.target
```

Adjust `ExecStart` to wherever you cloned the repo and whichever target this machine is.

### 3. Enable it

```bash
systemctl --user daemon-reload
systemctl --user enable --now linux-system-update.timer
sudo loginctl enable-linger "$USER"
```

`enable-linger` is not optional. Without it a user timer only runs while you have an active login session, which means `Persistent=true` catches up at your next login rather than at boot — defeating the point on a laptop that spends time powered off. Confirm it:

```bash
loginctl show-user "$USER" --property=Linger   # expect Linger=yes
```

### 4. Check it

```bash
systemctl --user list-timers                        # next and last run
systemctl --user status linux-system-update.service
journalctl --user-unit=linux-system-update.service -n 50
journalctl --user-unit=linux-system-update.service -f   # follow a live run
```

Validate a unit before trusting it. systemd silently ignores some non-critical errors when activating a timer, so a typo can leave you with a timer that looks enabled and never fires:

```bash
systemd-analyze --user verify ~/.config/systemd/user/linux-system-update.timer
systemd-analyze calendar 'Sun 10:00'    # confirm the schedule means what you think
```

> **If you later retime it with a drop-in**
> `OnCalendar=` accumulates rather than replaces. An override must reset it with a bare `OnCalendar=` line first, or the timer fires on both the old and new schedules:
> ```ini
> [Timer]
> OnCalendar=
> OnCalendar=Wed 03:00
> ```

### Without a NOPASSWD rule

Two options if you don't want passwordless sudo:

**Split the privileged part out.** Put the root-needing sections in a system timer (units in `/etc/systemd/system/`, run as root, no sudo involved) and the rest in the user timer above:

```bash
# system timer, as root:  ExecStart=/path/to/Fedora_Update.sh --only os
# user timer, as you:     ExecStart=/path/to/Fedora_Update.sh --skip os
```

Note the script refuses to run as root by design, so the system-timer half needs `User=cameronww7` plus the NOPASSWD rule anyway, or a wrapper that calls the package manager directly. This is cleaner in principle and more moving parts in practice.

**Or just run it by hand.** A weekly `./Fedora_Update.sh` with a password prompt is a perfectly good answer, and it's the only option here with no privilege trade at all.

## Letting the distro handle OS packages instead

Both families ship vendor-maintained tooling for the OS-package portion specifically, and it handles GPG, logging, power conditions and scheduling better than a hand-rolled script because it's the path the distro actually tests:

- **Fedora:** `dnf5-plugin-automatic`, enabled with `systemctl enable --now dnf5-automatic.timer`. Note it defaults to notify-only — it installs nothing until you set `apply_updates = yes` in `/etc/dnf/automatic.conf`. The old dnf4 split units (`dnf-automatic-install.timer` and friends) have been removed, so older guides are wrong here.
- **Debian/Ubuntu:** `unattended-upgrades`, usually already installed and enabled, driven by `apt-daily.timer` and `apt-daily-upgrade.timer` (both already ship `Persistent=true`). Put your changes in `/etc/apt/apt.conf.d/52unattended-upgrades-local`, not the package-owned `50unattended-upgrades`, or you'll get conffile conflicts on every upgrade. It defaults to refusing to run on battery (`Unattended-Upgrade::OnlyOnACPower "false";` changes that) and is scoped to security origins by default.

Neither touches Flatpak, Snap, pipx, or Kali's git clones, which is exactly where these scripts earn their place. A reasonable split is to let the distro own OS packages and schedule the update script with `--skip os`.

One caveat for Kali specifically: `unattended-upgrades` is origin-filtered to security updates, which is not what Kali's rolling model wants. Kali documents `apt full-upgrade` across everything, so leave Kali's OS packages to `Kali_Update.sh`.
