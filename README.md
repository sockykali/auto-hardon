# 🔒 Auto-Hardon
### Kali / Debian Linux Hardening Tool

> Interactive hardening script for freshly installed Kali, Debian and Ubuntu machines and VMs. Pick a profile, untick anything you don't want, answer a handful of questions. Every file it touches is backed up first, and `--undo` puts it all back.

---

## Quick start

```bash
git clone https://github.com/sockykali/auto-hardon.git
cd auto-hardon
chmod +x auto-hardon.sh

sudo ./auto-hardon.sh          # pick a profile and steps interactively
sudo ./auto-hardon.sh -n       # rehearse: same questions, nothing changes
sudo ./auto-hardon.sh --undo   # roll back the last run
```

---

## Options

| Flag | Description |
|---|---|
| `-p`, `--profile NAME` | `workstation`, `pentest`, `server` or `paranoid` |
| `-s`, `--steps LIST` | Comma-separated steps to run, e.g. `sysctl,modules,system` (overrides the profile) |
| `-y`, `--yes` | No prompts — every question takes its default answer |
| `--paranoid` | Same as `--profile paranoid --yes`: every question is answered **yes** |
| `-n`, `--dry-run` | Ask everything, change nothing — prints the commands and files it *would* write |
| `-l`, `--log FILE` | Log file (default `/var/log/auto-hardon-<timestamp>.log`) |
| `--undo [TS]` | Restore files from the latest run's backup (or a specific timestamp) |
| `--text` | Plain-text menus instead of `whiptail` dialogs |
| `-h`, `--help` | Help |

---

## Profiles

| Profile | For | Steps ticked by default |
|---|---|---|
| **workstation** | Daily-driver desktop / laptop | update, accounts, firewall, ssh, services, sysctl, modules, system, apparmor, autoupdates, umask, lynis |
| **pentest** *(default on Kali)* | Kali for engagements — keeps IP forwarding, keeps telnet/rsh clients, no auto-upgrades, SSH forwarding allowed | update, accounts, firewall, ssh, services, sysctl, modules, system, umask, lynis |
| **server** | Always-on box reached over the network | everything except ipv6 and clamav |
| **paranoid** | Maximum lockdown, no questions | everything — SSH purged (unless you're connected over it), USB storage blocked, IPv6 off, no inbound ports |

After picking a profile you get a checklist to add or remove steps.

---

## What each step does

| Step | What it does |
|---|---|
| **update** | `apt full-upgrade` + `autoremove` (keeps your config files on conflicts) |
| **accounts** | Flags accounts whose password is still `kali`, `toor` or the username and offers to change it · flags `NOPASSWD` sudo and offers to remove you from `kali-trusted` · optionally locks root's password (only if you have sudo) |
| **firewall** | UFW deny-in / allow-out. **SSH is allowed (rate-limited) before the firewall is enabled** if you're connected over SSH. Won't wipe existing rules unless you say so. Prompts for 80/443/custom ports. Warns that Docker bypasses UFW |
| **ssh** | Keep & harden, disable, or purge. Hardening goes in `/etc/ssh/sshd_config.d/00-auto-hardon.conf` (see below), is validated with `sshd -t`, and is **rolled back automatically if sshd rejects it** |
| **services** | Offers to disable known-unneeded services that are enabled (avahi, cups-browsed, rpcbind, snmpd, inetd…), plus anything else listening on a non-loopback address. Socket units are disabled too so they can't re-activate the service. Removes legacy cleartext servers (telnetd, rsh-server, nis) and optionally clients |
| **sysctl** | Kernel parameters (below). Asks whether you need IP forwarding (Docker/VPN/pivoting) instead of silently breaking it |
| **modules** | Blocks dccp, sctp, rds, tipc, cramfs, freevxfs, hfs, hfsplus, jffs2. Optional: usb-storage |
| **system** | Core dumps off · `/dev/shm` mounted `nodev,nosuid,noexec` · Ctrl+Alt+Del reboot masked · tighter permissions on cron, `sshd_config`, `grub.cfg` |
| **fail2ban** | SSH jail on the **actual** SSH port, systemd backend, escalating bans. Written to `jail.d/auto-hardon.local`, so your `jail.local` is untouched |
| **auditd** | Installs auditd with a baseline ruleset: identity files, sudoers, sshd config, cron, systemd units, sysctl, kernel module loads, sudo/su use. Search with `ausearch -k <key>` |
| **apparmor** | Installs AppArmor + profiles and enables it; if the kernel has it off, adds `apparmor=1 security=apparmor` to GRUB |
| **autoupdates** | `unattended-upgrades`. On Kali it adds the `origin=Kali` pattern — Debian's defaults never match Kali, so without it nothing would ever upgrade. Defaults to **no** on Kali (rolling release) |
| **umask** | `027` in `/etc/profile.d/` **and** `/etc/login.defs` |
| **banner** | Legal warning in `/etc/issue`, `/etc/issue.net`, `/etc/motd` — and actually shown over SSH via `Banner` |
| **ipv6** | Disables IPv6 on all interfaces except loopback |
| **clamav** | ClamAV + automatic signature updates |
| **rkhunter** | Baseline + scan, with known Kali/Debian false positives annotated |
| **lynis** | Full audit; the **hardening index** (and the previous run's score) is shown in the summary |

---

## SSH hardening

Modern Debian/Kali/Ubuntu read `sshd_config.d/*.conf` **before** the rest of `sshd_config`, and sshd keeps the *first* value it sees. Editing `sshd_config` directly is therefore unreliable — a drop-in like `50-cloud-init.conf` with `PasswordAuthentication yes` silently wins. auto-hardon writes `00-auto-hardon.conf` so its settings come first:

```
PermitRootLogin           no            # prohibit-password if you're running as root with no sudo user
MaxAuthTries              3
MaxSessions               4
LoginGraceTime            30
ClientAliveInterval       300
ClientAliveCountMax       2
PermitEmptyPasswords      no
PermitUserEnvironment     no
HostbasedAuthentication   no
IgnoreRhosts              yes
UseDNS                    no
LogLevel                  VERBOSE
DisableForwarding         yes           # prompted (default no on the pentest profile)
KexAlgorithms / Ciphers / MACs          # modern set, filtered to what your sshd supports
```

Prompted:
- **Key-only login** — only offered if `~/.ssh/authorized_keys` actually contains a key. No key, no lockout.
- **`AllowUsers <you>`**
- **Port change** — validated, checked for conflicts, opened in UFW *before* the restart, old rule removed after.

---

## Kernel parameters

Written to `/etc/sysctl.d/99-auto-hardon.conf`:

```
net.ipv4.ip_forward = 0                     # only if you said you don't need forwarding
net.ipv4.conf.*.accept_source_route = 0     # + IPv6
net.ipv4.conf.*.accept_redirects = 0        # + secure_redirects, send_redirects, IPv6
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.conf.*.log_martians = 1
net.ipv4.conf.*.rp_filter = 2               # loose — strict breaks VPNs / multi-homed hosts
kernel.randomize_va_space = 2
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.perf_event_paranoid = 3
kernel.yama.ptrace_scope = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
kernel.kexec_load_disabled = 1
kernel.sysrq = 0
dev.tty.ldisc_autoload = 0
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0
```

`accept_ra = 0` (ignore IPv6 router advertisements) is optional, since it breaks IPv6 autoconfiguration.

---

## Backups & undo

Before any file is changed it's copied to `/var/backups/auto-hardon/<timestamp>/`, and files the script creates are recorded too.

```bash
sudo ./auto-hardon.sh --undo                    # latest run
sudo ./auto-hardon.sh --undo 20250101_120000    # a specific run
sudo ./auto-hardon.sh --undo -n                 # show what would be restored
```

Undo restores/removes every file, reloads sysctl, sshd, auditd and fail2ban, and prints the things it can't reverse on its own (package installs, disabled services, group changes) as commands you can run. Run it repeatedly to step back through earlier runs.

---

## Safety

- Runs never abort halfway: a failing command is logged, listed under **Needs your attention**, and the run continues.
- **CTRL+C** skips the rest of the current step; press it twice to exit.
- If you're connected over SSH (detected even through `sudo`), the firewall keeps your SSH port open and SSH is never removed — not even in paranoid mode.
- The log is colour-free and `chmod 600`.

---

## Requirements

- Debian-based Linux (Kali, Debian 11+, Ubuntu 22.04+)
- `bash` 4+
- root / `sudo`
- `whiptail` for dialog menus (optional — falls back to text menus)

---

## Disclaimer

Provided as-is for systems you own or are authorised to administer. Try it in a VM or with `--dry-run` first. If you're removing SSH, make sure you have another way in.

---

## License

MIT
