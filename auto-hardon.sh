#!/usr/bin/env bash
# =============================================================================
#  auto-hardon.sh  —  Interactive hardening script for Kali / Debian Linux
#  Run as root. Pick a profile, tick the steps you want, answer a few prompts.
#  Every file it touches is backed up first; --undo restores them.
# =============================================================================

set -uo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
    echo "auto-hardon needs bash 4 or newer." >&2; exit 1
fi

VERSION="2.0"

# ── Colors (disabled if stdout is not a TTY) ──────────────────────────────────
if [[ -t 1 ]]; then
    R='\033[0;31m'   G='\033[0;32m'   Y='\033[1;33m'  B='\033[0;34m'
    C='\033[0;36m'   W='\033[1;37m'   DIM='\033[2m'   NC='\033[0m'
else
    R='' G='' Y='' B='' C='' W='' DIM='' NC=''
fi

# ── Runtime state ─────────────────────────────────────────────────────────────
TS="$(date +%Y%m%d_%H%M%S)"
DRY_RUN=false
AUTO_YES=false
PARANOID=false
FORCE_TEXT=false
PROFILE=""
STEPS_ARG=""
UNDO=false
UNDO_TS=""
SECTION_SKIP=false
APT_UPDATED=false
LOG_FILE="/var/log/auto-hardon-${TS}.log"
BACKUP_ROOT="/var/backups/auto-hardon"
BACKUP_DIR="${BACKUP_ROOT}/${TS}"
MANIFEST="${BACKUP_DIR}/manifest"
SSH_DROPIN="/etc/ssh/sshd_config.d/00-auto-hardon.conf"
SSH_BANNER_DROPIN="/etc/ssh/sshd_config.d/01-auto-hardon-banner.conf"
SSH_PORT=""
SSH_REMOVED=false
LYNIS_INDEX=""
LYNIS_PREV=""
declare -a APPLIED=() SKIPPED=() WARNINGS_LIST=()
export DEBIAN_FRONTEND=noninteractive

# ── Steps & profiles ──────────────────────────────────────────────────────────
STEP_IDS=(update accounts firewall ssh services sysctl modules system
          fail2ban auditd apparmor autoupdates umask banner ipv6
          clamav rkhunter lynis)
declare -A STEP_TITLE=(
    [update]="System update (apt full-upgrade)"
    [accounts]="Accounts: default passwords, sudo, root"
    [firewall]="Firewall (UFW)"
    [ssh]="SSH server: harden, or disable/remove"
    [services]="Listening services & legacy packages"
    [sysctl]="Kernel parameters (sysctl)"
    [modules]="Block unused kernel modules"
    [system]="Core dumps, /dev/shm, Ctrl+Alt+Del, permissions"
    [fail2ban]="fail2ban (SSH brute-force bans)"
    [auditd]="auditd with baseline rules"
    [apparmor]="AppArmor"
    [autoupdates]="Automatic updates"
    [umask]="Default umask 027"
    [banner]="Legal login banner (console + SSH)"
    [ipv6]="Disable IPv6"
    [clamav]="ClamAV antivirus"
    [rkhunter]="rkhunter rootkit scan"
    [lynis]="Lynis audit + hardening score"
)
declare -A PROFILE_DESC=(
    [workstation]="Daily-driver desktop/laptop"
    [pentest]="Kali for engagements — keeps forwarding & tools, no auto-upgrades"
    [server]="Always-on box reached over the network — full logging"
    [paranoid]="Everything, no prompts, SSH removed (unless you're connected over it)"
)
PROFILE_ORDER=(workstation pentest server paranoid)
declare -A PROFILE_STEPS=(
    [workstation]="update accounts firewall ssh services sysctl modules system apparmor autoupdates umask lynis"
    [pentest]="update accounts firewall ssh services sysctl modules system umask lynis"
    [server]="update accounts firewall ssh services sysctl modules system fail2ban auditd apparmor autoupdates umask banner rkhunter lynis"
    [paranoid]="${STEP_IDS[*]}"
)
declare -A SELECTED=()

# ── Help / usage ──────────────────────────────────────────────────────────────
usage() {
    printf '%b' "
${W}auto-hardon.sh v${VERSION}  —  Linux / Kali hardening${NC}

${W}USAGE${NC}
  sudo ./auto-hardon.sh [OPTIONS]

${W}OPTIONS${NC}
  ${C}-p, --profile NAME${NC}   workstation | pentest | server | paranoid
  ${C}-s, --steps LIST${NC}     Comma-separated steps to run (overrides the profile's list)
  ${C}-y, --yes${NC}            Don't prompt — accept each question's default answer
      ${C}--paranoid${NC}       Same as --profile paranoid --yes: answer YES to everything
  ${C}-n, --dry-run${NC}        Walk through the prompts, but change nothing
  ${C}-l, --log FILE${NC}       Log file (default: /var/log/auto-hardon-<ts>.log)
      ${C}--undo [TS]${NC}      Restore files from the latest (or given) run's backup
      ${C}--text${NC}           Plain text menus instead of whiptail dialogs
  ${C}-h, --help${NC}           Show this help

${W}PROFILES${NC}
$(for p in "${PROFILE_ORDER[@]}"; do printf '  %-12s %s\n' "$p" "${PROFILE_DESC[$p]}"; done)

${W}STEPS${NC}
$(for s in "${STEP_IDS[@]}"; do printf '  %-12s %s\n' "$s" "${STEP_TITLE[$s]}"; done)

${W}EXAMPLES${NC}
  ${DIM}sudo ./auto-hardon.sh${NC}                              # pick profile + steps interactively
  ${DIM}sudo ./auto-hardon.sh -n${NC}                           # rehearse it, change nothing
  ${DIM}sudo ./auto-hardon.sh -p server -y${NC}                 # server defaults, no prompts
  ${DIM}sudo ./auto-hardon.sh -s sysctl,modules,system -y${NC}  # just these steps
  ${DIM}sudo ./auto-hardon.sh --undo${NC}                       # roll back the last run

"
    exit 0
}

# ── Argument parsing ──────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)     usage ;;
        -y|--yes)      AUTO_YES=true; shift ;;
        --paranoid)    PARANOID=true; AUTO_YES=true; PROFILE=paranoid; shift ;;
        -n|--dry-run)  DRY_RUN=true; shift ;;
        -p|--profile)  [[ -n "${2:-}" ]] || { echo "ERROR: $1 needs a profile name"; exit 1; }
                       PROFILE="$2"; shift 2 ;;
        -s|--steps)    [[ -n "${2:-}" ]] || { echo "ERROR: $1 needs a list of steps"; exit 1; }
                       STEPS_ARG="$2"; shift 2 ;;
        -l|--log)      [[ -n "${2:-}" ]] || { echo "ERROR: $1 needs a file path"; exit 1; }
                       LOG_FILE="$2"; shift 2 ;;
        --undo)        UNDO=true
                       if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then UNDO_TS="$2"; shift; fi
                       shift ;;
        --text)        FORCE_TEXT=true; shift ;;
        *)             printf '%b\n' "${R}Unknown option: $1${NC}  Use -h for help."; exit 1 ;;
    esac
done

if [[ -n "$PROFILE" && -z "${PROFILE_DESC[$PROFILE]+x}" ]]; then
    echo "ERROR: unknown profile '$PROFILE' (workstation, pentest, server, paranoid)"; exit 1
fi
[[ "$PROFILE" == paranoid ]] && PARANOID=true

[[ "$EUID" -ne 0 ]] && { printf '%b\n' "${R}✘  This script must be run as root (sudo).${NC}"; exit 1; }

# ── Log file (colour codes stripped, root-only) ───────────────────────────────
if ! ( umask 077; touch "$LOG_FILE" ) 2>/dev/null; then
    LOG_FILE="/tmp/auto-hardon-${TS}.log"
    ( umask 077; touch "$LOG_FILE" )
fi
chmod 600 "$LOG_FILE"

# ── Core helpers ──────────────────────────────────────────────────────────────
_strip()   { sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g'; }
_log()     { local m; m="$(printf '%b' "$*")"; printf '%s\n' "$m"; printf '%s\n' "$m" | _strip >>"$LOG_FILE"; }
_lograw()  { printf '%s\n' "$*"; printf '%s\n' "$*" | _strip >>"$LOG_FILE"; }   # no escape processing
_logf()    { printf '%s\n' "$*" | _strip >>"$LOG_FILE"; }                       # log file only
_info()    { _log "${C}  ℹ  $*${NC}"; }
_ok()      { _log "${G}  ✔  $*${NC}"; APPLIED+=("$*"); }
_skip()    { _log "${DIM}  ─  Skipped: $*${NC}"; SKIPPED+=("$*"); }
_warn()    { _log "${Y}  ⚠  $*${NC}"; WARNINGS_LIST+=("$*"); }
_note()    { _log "${Y}  ⚠  $*${NC}"; }                                   # shown, not added to summary
_err()     { _log "${R}  ✘  $*${NC}"; WARNINGS_LIST+=("$*"); }

HAVE_TTY=false
{ : </dev/tty; } 2>/dev/null && HAVE_TTY=true
interactive() { [[ "$HAVE_TTY" == true && "$AUTO_YES" == false ]]; }

_RUN_PID=""
_sigint_handler() {
    if [[ "$SECTION_SKIP" == true ]]; then
        printf '%b\n' "\n${R}  ✘  CTRL+C — exiting.${NC}"
        exit 130
    fi
    SECTION_SKIP=true
    [[ -n "$_RUN_PID" ]] && kill "$_RUN_PID" 2>/dev/null
    printf '%b\n' "\n${Y}  ⚡  CTRL+C — skipping the rest of this step... (press again to exit)${NC}"
}
trap '_sigint_handler' INT

# run CMD [args…] — respects dry-run, logs output, warns on failure (never aborts the run)
_run() {
    local quiet="$1"; shift
    [[ "$SECTION_SKIP" == true ]] && return 1
    if [[ "$DRY_RUN" == true ]]; then
        _log "${DIM}    [dry-run] $*${NC}"; return 0
    fi
    _logf "    \$ $*"
    # Background + wait so CTRL+C reaches our trap immediately.
    "$@" >>"$LOG_FILE" 2>&1 </dev/null &
    _RUN_PID=$!
    local rc=0
    wait "$_RUN_PID" || rc=$?
    _RUN_PID=""
    if (( rc != 0 )); then
        [[ "$SECTION_SKIP" == true ]] && return 1
        [[ "$quiet" == true ]] || _err "Command failed (exit $rc): $*  — see log"
        return "$rc"
    fi
    return 0
}
run() { _run false "$@"; }
try() { _run true "$@"; }     # failure is expected / harmless

# ask "Question" [Y|N]  — returns 0 for yes. Default answer is used with --yes or no TTY.
ask() {
    local prompt="$1" def="${2:-N}" yn hint
    [[ "$SECTION_SKIP" == true ]] && return 1
    if [[ "$PARANOID" == true ]]; then
        _log "${DIM}  ? ${prompt}  → yes (paranoid)${NC}"; return 0
    fi
    if ! interactive; then
        _log "${DIM}  ? ${prompt}  → $( [[ $def == Y ]] && echo yes || echo no ) (default)${NC}"
        [[ "$def" == Y ]]; return
    fi
    [[ "$def" == Y ]] && hint="[Y/n]" || hint="[y/N]"
    while true; do
        printf '%b' "  ${Y}?${NC} ${W}${prompt}${NC} ${DIM}${hint}${NC} "
        if ! read -r yn </dev/tty; then
            echo; [[ "$SECTION_SKIP" == true ]] && return 1
            [[ "$def" == Y ]]; return
        fi
        [[ "$SECTION_SKIP" == true ]] && return 1
        case "$yn" in
            [Yy]*) _logf "  ? ${prompt} → yes"; return 0 ;;
            [Nn]*) _logf "  ? ${prompt} → no";  return 1 ;;
            "")    _logf "  ? ${prompt} → default ($def)"; [[ "$def" == Y ]]; return ;;
            *)     printf '%b\n' "    ${R}Please enter y or n.${NC}" ;;
        esac
    done
}

# ask_input "Prompt" — prints the answer (empty when non-interactive)
ask_input() {
    local ans=""
    interactive || { echo ""; return; }
    printf '%b' "  ${Y}?${NC} ${W}$1${NC} " >/dev/tty
    read -r ans </dev/tty || true
    echo "$ans"
}

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }
ssh_server_present() { [[ "$SSH_REMOVED" == false ]] && pkg_installed openssh-server; }

apt_update() {
    [[ "$APT_UPDATED" == true ]] && return 0
    run apt-get update -q && APT_UPDATED=true
}

apt_install() {
    local missing=() p
    for p in "$@"; do pkg_installed "$p" || missing+=("$p"); done
    (( ${#missing[@]} )) || return 0
    _info "Installing: ${missing[*]}"
    apt_update || return 1
    run apt-get install -y "${missing[@]}" || return 1
    undo_note "apt-get purge ${missing[*]}   # installed by auto-hardon"
}

unit_exists() { [[ -n "$(systemctl list-unit-files --no-legend "$1" 2>/dev/null)" ]]; }

# ── Backups & undo ────────────────────────────────────────────────────────────
_init_backup() {
    [[ -d "$BACKUP_DIR" ]] && return 0
    ( umask 077; mkdir -p "$BACKUP_DIR/files" )
    touch "$MANIFEST"
}

# backup_file PATH — call before modifying PATH (once per run per path)
backup_file() {
    local p="$1"
    [[ "$DRY_RUN" == true ]] && return 0
    _init_backup
    grep -qxF -- "B|$p" "$MANIFEST" && return 0
    grep -qxF -- "N|$p" "$MANIFEST" && return 0
    if [[ -e "$p" ]]; then
        mkdir -p "$BACKUP_DIR/files$(dirname "$p")"
        cp -a "$p" "$BACKUP_DIR/files$p"
        echo "B|$p" >>"$MANIFEST"
    else
        echo "N|$p" >>"$MANIFEST"
    fi
}

# restore_path PATH — put PATH back the way this run found it
restore_path() {
    local p="$1"
    if grep -qxF -- "B|$p" "$MANIFEST" 2>/dev/null; then
        cp -a "$BACKUP_DIR/files$p" "$p"
    elif grep -qxF -- "N|$p" "$MANIFEST" 2>/dev/null; then
        rm -f "$p"
    fi
}

# undo_note "command" — something --undo can't do itself; printed as a manual step
undo_note() {
    [[ "$DRY_RUN" == true ]] && return 0
    _init_backup
    echo "U|$*" >>"$MANIFEST"
}

# put_file PATH [MODE] <<EOF — back up, then write stdin to PATH
put_file() {
    local path="$1" mode="${2:-644}" content
    content="$(cat)"
    [[ "$SECTION_SKIP" == true ]] && return 1
    if [[ "$DRY_RUN" == true ]]; then
        _log "${DIM}    [dry-run] write ${path}${NC}"
        _logf "$content"
        return 0
    fi
    backup_file "$path"
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$content" >"$path"
    chmod "$mode" "$path"
    _logf "    wrote $path"
}

do_undo() {
    local dir
    if [[ -n "$UNDO_TS" ]]; then
        dir="$BACKUP_ROOT/$UNDO_TS"
    else
        dir="$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' ! -name '*.undone' 2>/dev/null | sort | tail -n1)"
    fi
    if [[ -z "$dir" || ! -f "$dir/manifest" ]]; then
        _err "No backup found${UNDO_TS:+ for $UNDO_TS}. Available:"
        ls -1 "$BACKUP_ROOT" 2>/dev/null | sed 's/^/      /'
        exit 1
    fi
    _log "\n${W}  Restoring files from ${dir}${NC}\n"
    local kind path notes=()
    while IFS='|' read -r kind path; do
        case "$kind" in
            B) if [[ "$DRY_RUN" == true ]]; then _log "${DIM}    [dry-run] restore $path${NC}"
               else cp -a "$dir/files$path" "$path" && _ok "Restored $path"; fi ;;
            N) if [[ "$DRY_RUN" == true ]]; then _log "${DIM}    [dry-run] remove $path${NC}"
               else rm -f "$path" && _ok "Removed $path (created by auto-hardon)"; fi ;;
            U) notes+=("$path") ;;
        esac
    done < <(tac "$dir/manifest")

    if [[ "$DRY_RUN" == false ]]; then
        _info "Reloading sysctl, systemd and (if present) sshd / auditd / fail2ban..."
        try sysctl --system
        try systemctl daemon-reload
        if command -v sshd >/dev/null && sshd -t 2>>"$LOG_FILE"; then
            try systemctl restart ssh || try systemctl restart sshd
        fi
        command -v augenrules >/dev/null && try augenrules --load
        systemctl is-active --quiet fail2ban 2>/dev/null && try systemctl restart fail2ban
    fi
    if (( ${#notes[@]} )); then
        _log "\n${Y}${W}  Not reverted automatically — run these yourself if you want them undone:${NC}"
        local n; for n in "${notes[@]}"; do _lograw "      $n"; done
    fi
    [[ "$DRY_RUN" == false ]] && mv "$dir" "${dir}.undone"
    _log "\n${G}  ✔  Undo complete. Reboot to clear kernel settings that were applied at runtime.${NC}\n"
    exit 0
}

# ── Environment detection ─────────────────────────────────────────────────────
OS_ID="unknown"; OS_NAME="unknown"
if [[ -r /etc/os-release ]]; then
    OS_ID="$(. /etc/os-release; echo "${ID:-unknown}")"
    OS_NAME="$(. /etc/os-release; echo "${PRETTY_NAME:-unknown}")"
fi
TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || whoami)}"

in_ssh_session() {
    [[ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]] && return 0
    # sudo strips SSH_* vars — walk up the process tree looking for sshd
    local pid=$$ comm
    while [[ -n "$pid" && "$pid" -gt 1 ]]; do
        comm="$(cat "/proc/$pid/comm" 2>/dev/null)" || break
        [[ "$comm" == sshd* ]] && return 0
        pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
    done
    return 1
}
SSH_SESSION=false; in_ssh_session && SSH_SESSION=true

ssh_svc() {
    if unit_exists ssh.service; then echo ssh; else echo sshd; fi
}
sshd_bin() { command -v sshd 2>/dev/null || echo /usr/sbin/sshd; }
sshd_active() {
    systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null \
        || systemctl is-active --quiet ssh.socket 2>/dev/null
}
current_ssh_port() {
    local p
    p="$("$(sshd_bin)" -T 2>/dev/null | awk 'tolower($1)=="port"{print $2; exit}')"
    echo "${p:-22}"
}
ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; }
apparmor_kernel_enabled() { grep -qs Y /sys/module/apparmor/parameters/enabled; }

# ── UI: banner, pre-flight, profile + step selection ─────────────────────────
show_banner() {
    _log "${G}   ______   __  __ ______ ______       __  __ ______  ______ ______ ______  __   __  ${NC}"
    _log "${G}  /\\  __ \\ /\\ \\/\\ \\__  _/\\  __ \\     /\\ \\_\\ \\  __ \\/\\  == /\\  __ /\\  __ \\/\\ \"-.\\  \\  ${NC}"
    _log "${G}  \\ \\  __ \\\\ \\ \\_\\ \\/_/\\ \\\\ \\ \\/\\ \\   \\ \\  __ \\ \\  __ \\ \\  __\\ \\ \\/\\ \\ \\ \\/\\ \\ \\ \\-.  \\ ${NC}"
    _log "${G}   \\ \\_\\ \\_\\\\ \\_____\\ \\ \\_\\\\ \\_____\\   \\ \\_\\ \\_\\ \\_\\ \\_\\ \\_\\  \\ \\_____\\ \\_____\\ \\_\\\\\"\\_\\ ${NC}"
    _log "${G}    \\/_/\\/_/ \\/_____/  \\/_/ \\/_____/    \\/_/\\/_/\\/_/\\/_/\\/_/   \\/_____/\\/_____/\\/_/ \\/_/ ${NC}"
    _log ""
    _log "${DIM}                      Kali / Debian Hardening Tool  v${VERSION}${NC}"
    _log ""
}

preflight() {
    local virt sshd_state ufw_state aa_state
    virt="$(systemd-detect-virt 2>/dev/null || true)"; [[ -z "$virt" ]] && virt="none"
    if pkg_installed openssh-server; then
        sshd_active && sshd_state="installed, running on port $(current_ssh_port)" || sshd_state="installed, not running"
    else
        sshd_state="not installed"
    fi
    if command -v ufw >/dev/null; then ufw_active && ufw_state="active" || ufw_state="installed, inactive"
    else ufw_state="not installed"; fi
    apparmor_kernel_enabled && aa_state="enabled" || aa_state="disabled"

    _log "${W}  System${NC}"
    _lograw "    OS ............ $OS_NAME"
    _lograw "    Kernel ........ $(uname -r)"
    _lograw "    Virtualisation  $virt"
    _lograw "    Target user ... $TARGET_USER"
    _lograw "    SSH server .... $sshd_state"
    _lograw "    Firewall ...... $ufw_state"
    _lograw "    AppArmor ...... $aa_state"
    _lograw "    Log ........... $LOG_FILE"
    _log ""
    [[ "$SSH_SESSION" == true ]] && _note "You're connected over SSH — the firewall and SSH steps will keep your session reachable"
    [[ "$DRY_RUN" == true ]]     && _note "DRY-RUN — you'll be asked everything, but nothing on this system changes"
    [[ "$PARANOID" == true ]]    && _note "PARANOID — every question is answered YES"
    [[ "$AUTO_YES" == true && "$PARANOID" == false ]] && _info "--yes: each question takes its default answer"
    [[ "$OS_ID" != kali && "$OS_ID" != debian && "$OS_ID" != ubuntu ]] && \
        _warn "Untested distro '$OS_ID' — Debian, Ubuntu and Kali are supported"
    _log ""
}

use_whiptail() { [[ "$FORCE_TEXT" == false ]] && interactive && command -v whiptail >/dev/null; }

choose_profile() {
    if [[ -n "$PROFILE" ]]; then return; fi
    local def=workstation; [[ "$OS_ID" == kali ]] && def=pentest
    if ! interactive; then PROFILE="$def"; return; fi

    if use_whiptail; then
        local items=() p sel
        for p in "${PROFILE_ORDER[@]}"; do items+=("$p" "${PROFILE_DESC[$p]}"); done
        sel="$(whiptail --title "auto-hardon" --default-item "$def" \
               --menu "What kind of machine is this?" 15 90 4 "${items[@]}" 2>&1 1>/dev/tty)" \
            || { _log "Cancelled."; exit 0; }
        PROFILE="$sel"
    else
        _log "${W}  What kind of machine is this?${NC}"
        local i=1 p
        for p in "${PROFILE_ORDER[@]}"; do
            _lograw "    $i) $(printf '%-12s' "$p") ${PROFILE_DESC[$p]}"; ((i++))
        done
        local defn=1; [[ "$def" == pentest ]] && defn=2
        local ans; ans="$(ask_input "Profile [$defn]:")"; ans="${ans:-$defn}"
        if [[ "$ans" =~ ^[1-4]$ ]]; then PROFILE="${PROFILE_ORDER[$((ans-1))]}"
        else PROFILE="$def"; _warn "Invalid choice — using '$def'"; fi
    fi
    if [[ "$PROFILE" == paranoid ]]; then
        ask "Paranoid answers YES to everything and removes SSH (unless you're on it). Continue?" N \
            || { _log "Cancelled."; exit 0; }
        PARANOID=true
    fi
    _log ""
}

choose_steps() {
    local s
    if [[ -n "$STEPS_ARG" ]]; then
        IFS=',' read -ra req <<<"$STEPS_ARG"
        for s in "${req[@]}"; do
            s="${s// /}"
            [[ -n "${STEP_TITLE[$s]+x}" ]] || { _err "Unknown step '$s' (see --help)"; exit 1; }
            SELECTED[$s]=1
        done
        return
    fi
    for s in ${PROFILE_STEPS[$PROFILE]}; do SELECTED[$s]=1; done
    interactive || return 0
    [[ "$PARANOID" == true ]] && return 0

    if use_whiptail; then
        local items=() sel
        for s in "${STEP_IDS[@]}"; do
            items+=("$s" "${STEP_TITLE[$s]}" "$( [[ -n "${SELECTED[$s]+x}" ]] && echo ON || echo OFF )")
        done
        sel="$(whiptail --title "auto-hardon — profile: $PROFILE" --separate-output \
               --checklist "Steps to run (space = toggle, enter = go):" 26 78 18 "${items[@]}" \
               2>&1 1>/dev/tty)" || { _log "Cancelled."; exit 0; }
        SELECTED=()
        while read -r s; do [[ -n "$s" ]] && SELECTED[$s]=1; done <<<"$sel"
    else
        local ans n i
        while true; do
            _log "${W}  Steps to run (profile: ${PROFILE})${NC}"
            i=1
            for s in "${STEP_IDS[@]}"; do
                _lograw "    [$( [[ -n "${SELECTED[$s]+x}" ]] && echo x || echo ' ' )] $(printf '%2d' "$i")  ${STEP_TITLE[$s]}"
                ((i++))
            done
            ans="$(ask_input "Toggle numbers (e.g. \"3 9 12\"), a = all, n = none, Enter = go:")"
            [[ -z "$ans" ]] && break
            case "$ans" in
                a|A) for s in "${STEP_IDS[@]}"; do SELECTED[$s]=1; done ;;
                n|N) SELECTED=() ;;
                *)   for n in $ans; do
                         if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#STEP_IDS[@]} )); then
                             s="${STEP_IDS[$((n-1))]}"
                             if [[ -n "${SELECTED[$s]+x}" ]]; then unset "SELECTED[$s]"; else SELECTED[$s]=1; fi
                         fi
                     done ;;
            esac
            _log ""
        done
    fi
    _log ""
}

# ═════════════════════════════════════════════════════════════════════════════
#  STEPS
# ═════════════════════════════════════════════════════════════════════════════

# ── System update ─────────────────────────────────────────────────────────────
step_update() {
    if ask "Update package lists and apply all upgrades (apt full-upgrade)?" Y; then
        apt_update \
          && run apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade \
          && run apt-get -y autoremove \
          && _ok "System packages updated"
    else
        _skip "System update"
    fi
}

# ── Accounts ──────────────────────────────────────────────────────────────────
change_password() {
    local u="$1" tries
    if [[ "$DRY_RUN" == true ]]; then _log "${DIM}    [dry-run] passwd $u${NC}"; return 0; fi
    if ! interactive; then _warn "Can't change the password for '$u' without a terminal — run: sudo passwd $u"; return 1; fi
    for tries in 1 2 3; do
        if passwd "$u" </dev/tty; then _ok "Password changed for '$u'"; return 0; fi
        _log "${Y}    Password not changed (attempt $tries/3)${NC}"
    done
    _warn "Password for '$u' was NOT changed"
    return 1
}

step_accounts() {
    # 1) Default / guessable passwords
    local weak=() user hash pw
    if command -v perl >/dev/null && [[ -r /etc/shadow ]]; then
        while IFS=: read -r user hash _; do
            [[ -z "$hash" || "$hash" == '!'* || "$hash" == '*'* ]] && continue
            for pw in kali toor "$user"; do
                if PW="$pw" H="$hash" perl -e 'exit(crypt($ENV{PW},$ENV{H}) eq $ENV{H} ? 0 : 1)' 2>/dev/null; then
                    weak+=("$user"); break
                fi
            done
        done </etc/shadow
    else
        _info "perl not available — skipping the default-password check"
    fi

    if (( ${#weak[@]} )); then
        for user in "${weak[@]}"; do
            if ! interactive; then
                _warn "Account '$user' has a default/guessable password (kali, toor or its username) — change it: sudo passwd $user"
                continue
            fi
            _note "Account '$user' has a default/guessable password (kali, toor or its username)"
            if ask "Change the password for '$user' now?" Y; then
                change_password "$user" || true
            else
                _warn "Account '$user' still has a default/guessable password — change it: sudo passwd $user"
            fi
        done
    else
        _info "No accounts with default passwords (kali / toor / username) found"
        if interactive && ask "Change the password for '$TARGET_USER' anyway?" N; then
            change_password "$TARGET_USER"
        fi
    fi

    # 2) Passwordless sudo
    local np
    np="$(grep -rlsE '^[^#]*NOPASSWD' /etc/sudoers /etc/sudoers.d/ 2>/dev/null | tr '\n' ' ')"
    if [[ -n "$np" ]]; then
        _warn "Passwordless sudo (NOPASSWD) is configured in: $np"
        if [[ "$TARGET_USER" != root ]] && getent group kali-trusted >/dev/null \
           && id -nG "$TARGET_USER" 2>/dev/null | grep -qw kali-trusted; then
            if ask "Remove '$TARGET_USER' from kali-trusted (sudo will ask for a password again)?" Y; then
                run gpasswd -d "$TARGET_USER" kali-trusted \
                  && { _ok "'$TARGET_USER' removed from kali-trusted (takes effect at next login)"
                       undo_note "gpasswd -a $TARGET_USER kali-trusted"; }
            else
                _skip "Passwordless sudo left as-is"
            fi
        else
            _info "Review with: sudo visudo -f <file>  (not changed automatically)"
        fi
    else
        _info "No passwordless sudo rules found"
    fi

    # 3) Root password
    local roothash
    roothash="$(awk -F: '$1=="root"{print $2}' /etc/shadow 2>/dev/null)"
    if [[ -n "$roothash" && "$roothash" != '!'* && "$roothash" != '*'* ]]; then
        if [[ "$TARGET_USER" != root ]] && id -nG "$TARGET_USER" 2>/dev/null | grep -qwE 'sudo|wheel'; then
            if ask "root has its own password. Lock it? ('$TARGET_USER' can still use sudo)" N; then
                run passwd -l root && { _ok "root password locked"; undo_note "passwd -u root"; }
            else
                _skip "root password lock"
            fi
        else
            _info "root has a password; left alone because '$TARGET_USER' isn't in the sudo group"
        fi
    else
        _info "root password is already locked"
    fi
}

# ── Firewall ──────────────────────────────────────────────────────────────────
ufw_delete_ssh_rules() {
    local port="$1"
    ufw_active || return 0
    try ufw delete limit "${port}/tcp"; try ufw delete allow "${port}/tcp"
    if [[ "$port" == 22 ]]; then try ufw delete allow ssh; try ufw delete limit ssh; fi
}

step_firewall() {
    if ! command -v ufw >/dev/null; then
        if ask "UFW is not installed. Install it?" Y; then
            apt_install ufw || { _skip "Firewall (UFW install failed)"; return 0; }
        else
            _skip "Firewall (UFW not installed)"; return 0
        fi
    fi

    if ufw_active; then
        _info "UFW is already active. Current rules:"
        ufw status numbered 2>/dev/null | sed 's/^/      /' | tee -a "$LOG_FILE"
        if ask "Wipe ALL existing UFW rules and start clean?" N; then
            run ufw --force reset && undo_note "UFW rules were reset — backups are in /etc/ufw/*.rules.<timestamp>"
        fi
    fi

    if ! ask "Set default policy (deny incoming, allow outgoing) and enable UFW?" Y; then
        _skip "UFW firewall"; return 0
    fi
    run ufw default deny incoming
    run ufw default allow outgoing

    # Allow SSH *before* enabling, so an SSH session never gets cut off.
    local port; port="$(current_ssh_port)"
    if [[ "$SSH_SESSION" == true ]]; then
        _info "You're on SSH — allowing port ${port}/tcp (rate-limited) before enabling"
        run ufw limit "${port}/tcp" comment ssh && _ok "UFW: SSH ${port}/tcp allowed (rate-limited)"
    elif ssh_server_present && [[ "$PARANOID" == false ]]; then
        local def=N; { sshd_active || [[ "$PROFILE" == server ]]; } && def=Y
        if ask "Allow incoming SSH on ${port}/tcp (rate-limited)?" "$def"; then
            run ufw limit "${port}/tcp" comment ssh && _ok "UFW: SSH ${port}/tcp allowed (rate-limited)"
        fi
    fi

    if [[ "$PARANOID" == true ]]; then
        _info "Paranoid — no other inbound ports opened"
    else
        ask "Allow HTTP (80/tcp)?"   N && run ufw allow 80/tcp  comment http  && _ok "UFW: HTTP allowed"
        ask "Allow HTTPS (443/tcp)?" N && run ufw allow 443/tcp comment https && _ok "UFW: HTTPS allowed"
        local extra p
        extra="$(ask_input "Any other ports to allow? (e.g. 8080/tcp 51820/udp — Enter for none):")"
        for p in ${extra//,/ }; do
            if [[ "$p" =~ ^[0-9]{1,5}(/(tcp|udp))?$ ]] && (( ${p%%/*} >= 1 && ${p%%/*} <= 65535 )); then
                run ufw allow "$p" && _ok "UFW: $p allowed"
            else
                _warn "Ignored invalid port '$p'"
            fi
        done
    fi

    run ufw logging low
    if run ufw --force enable; then
        _ok "UFW enabled (default deny incoming)"
        undo_note "ufw --force disable   # if UFW wasn't in use before"
    fi
    if command -v docker >/dev/null; then
        _warn "Docker is installed — published container ports bypass UFW (Docker writes its own iptables rules)"
    fi
    if [[ "$DRY_RUN" == false ]]; then
        ufw status verbose 2>/dev/null | sed 's/^/      /' | tee -a "$LOG_FILE"
    fi
}

# ── SSH ───────────────────────────────────────────────────────────────────────
ensure_sshd_include() {
    local cfg=/etc/ssh/sshd_config
    [[ -f "$cfg" ]] || return 0
    if ! grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/' "$cfg"; then
        _info "sshd_config has no Include for sshd_config.d — adding one at the top"
        if [[ "$DRY_RUN" == true ]]; then _log "${DIM}    [dry-run] add Include to $cfg${NC}"; return 0; fi
        backup_file "$cfg"
        sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' "$cfg"
        mkdir -p /etc/ssh/sshd_config.d
    fi
}

# supported_algos OPTION WANTED... — the wanted algorithms this sshd accepts, comma-joined
# (tested with sshd -t so only the server binary is needed)
supported_algos() {
    local opt="$1"; shift
    local out=() a sshd; sshd="$(sshd_bin)"
    [[ -x "$sshd" ]] || return 0
    for a in "$@"; do "$sshd" -t -o "${opt}=${a}" >/dev/null 2>&1 && out+=("$a"); done
    (IFS=,; echo "${out[*]}")
}

# ssh_apply FILE... — validate config; on failure roll back FILEs; on success restart
ssh_apply() {
    local svc; svc="$(ssh_svc)"
    if [[ "$DRY_RUN" == true ]]; then
        _log "${DIM}    [dry-run] sshd -t && systemctl restart ${svc}${NC}"; return 0
    fi
    if ! "$(sshd_bin)" -t >>"$LOG_FILE" 2>&1; then
        _err "sshd rejected the new config — rolling back (details in log)"
        local f; for f in "$@" /etc/ssh/sshd_config; do restore_path "$f"; done
        return 1
    fi
    run systemctl enable "$svc"
    if unit_exists ssh.socket && systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        # Socket-activated sshd (Ubuntu 22.10+): the port lives in the socket unit
        run systemctl daemon-reload
        run systemctl restart ssh.socket
        try systemctl try-restart "$svc"
    else
        run systemctl restart "$svc" || return 1
    fi
}

step_ssh() {
    local svc installed=false needed=false def=N
    svc="$(ssh_svc)"
    pkg_installed openssh-server && installed=true
    { [[ "$SSH_SESSION" == true ]] || sshd_active || [[ "$PROFILE" == server ]]; } && def=Y

    if [[ "$PARANOID" == true ]]; then
        if [[ "$SSH_SESSION" == true ]]; then
            _warn "Paranoid would remove SSH, but you're connected over it — hardening it instead"
            needed=true
        fi
    else
        ask "Does this machine need to accept incoming SSH connections?" "$def" && needed=true
    fi

    # ── Not needed: disable or remove ──
    if [[ "$needed" == false ]]; then
        if [[ "$installed" == false ]]; then _info "openssh-server isn't installed — nothing to do"; return 0; fi
        if [[ "$SSH_SESSION" == true ]]; then
            _warn "You're connected over SSH — stopping it will drop this session"
            ask "Stop SSH anyway?" N || { _skip "SSH (kept — you're connected over it)"; return 0; }
        fi
        local port; port="$(current_ssh_port)"
        local units=("$svc"); unit_exists ssh.socket && units+=(ssh.socket)
        if ask "Purge openssh-server completely?" N; then
            try systemctl disable --now "${units[@]}"
            run apt-get purge -y openssh-server && {
                SSH_REMOVED=true
                _ok "openssh-server removed"
                undo_note "apt-get install openssh-server"
                ufw_delete_ssh_rules "$port"
            }
        elif ask "Stop and disable the SSH service instead (keeps the package)?" Y; then
            run systemctl disable --now "${units[@]}" && {
                _ok "SSH service stopped and disabled"
                undo_note "systemctl enable --now ${units[*]}"
            }
        else
            _skip "SSH (left as-is)"
        fi
        return 0
    fi

    # ── Needed: install if missing, then harden ──
    if [[ "$installed" == false ]]; then
        if ! ask "openssh-server isn't installed. Install it?" Y; then
            _skip "SSH hardening (openssh-server not installed)"; return 0
        fi
        apt_install openssh-server || { _skip "SSH hardening (install failed)"; return 0; }
    fi

    local user="$TARGET_USER" lines=()
    if [[ "$user" == root ]]; then
        _warn "Running as root with no sudo user — using 'PermitRootLogin prohibit-password' so you aren't locked out"
        lines+=("PermitRootLogin prohibit-password")
    else
        lines+=("PermitRootLogin no")
    fi
    lines+=("MaxAuthTries 3" "MaxSessions 4" "LoginGraceTime 30"
            "ClientAliveInterval 300" "ClientAliveCountMax 2"
            "PermitEmptyPasswords no" "PermitUserEnvironment no"
            "HostbasedAuthentication no" "IgnoreRhosts yes"
            "PubkeyAuthentication yes" "UseDNS no" "PrintLastLog yes"
            "LogLevel VERBOSE")

    local fwd_def=Y; [[ "$PROFILE" == pentest ]] && fwd_def=N
    if ask "Disable all SSH forwarding (TCP tunnels, agent, X11)?" "$fwd_def"; then
        lines+=("DisableForwarding yes")
    else
        lines+=("X11Forwarding no")
    fi

    local kex ciphers macs
    kex="$(supported_algos KexAlgorithms mlkem768x25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com \
            curve25519-sha256 curve25519-sha256@libssh.org diffie-hellman-group16-sha512 diffie-hellman-group18-sha512)"
    ciphers="$(supported_algos Ciphers chacha20-poly1305@openssh.com aes256-gcm@openssh.com aes128-gcm@openssh.com \
            aes256-ctr aes192-ctr aes128-ctr)"
    macs="$(supported_algos MACs hmac-sha2-512-etm@openssh.com hmac-sha2-256-etm@openssh.com umac-128-etm@openssh.com)"
    [[ -n "$kex" ]]     && lines+=("KexAlgorithms $kex")
    [[ -n "$ciphers" ]] && lines+=("Ciphers $ciphers")
    [[ -n "$macs" ]]    && lines+=("MACs $macs")

    # Key-only auth — only offered when a key is actually installed
    local kbd=KbdInteractiveAuthentication home akeys keyonly=false
    if "$(sshd_bin)" -T >/dev/null 2>&1 && ! "$(sshd_bin)" -T 2>/dev/null | grep -qi '^kbdinteractiveauthentication'; then
        kbd=ChallengeResponseAuthentication   # OpenSSH < 8.7
    fi
    home="$(getent passwd "$user" | cut -d: -f6)"
    akeys="${home}/.ssh/authorized_keys"
    if [[ -s "$akeys" ]] && grep -qE '(^|[ ,])(ssh-(ed25519|rsa|dss)|ecdsa-sha2-|sk-)' "$akeys"; then
        if ask "SSH key(s) found for '$user'. Disable password login (key-only)?" Y; then
            lines+=("PasswordAuthentication no" "$kbd no")
            keyonly=true
        fi
    else
        _warn "No SSH keys in $akeys — keeping password login. Add one with ssh-copy-id, then re-run the ssh step"
        lines+=("$kbd no")
    fi

    if [[ "$user" != root ]] && ask "Only let '$user' log in over SSH (AllowUsers)?" Y; then
        lines+=("AllowUsers $user")
    fi

    local cur_port new_port=""
    cur_port="$(current_ssh_port)"
    if [[ "$PARANOID" == false ]] && ask "Move SSH off port ${cur_port}? (less log noise, not real security)" N; then
        new_port="$(ask_input "New SSH port (1024-65535):")"
        if ! [[ "$new_port" =~ ^[0-9]+$ ]] || (( new_port < 1024 || new_port > 65535 )); then
            _warn "Invalid port '${new_port}' — keeping ${cur_port}"; new_port=""
        elif [[ "$new_port" == "$cur_port" ]]; then
            new_port=""
        elif ss -Htln "sport = :$new_port" 2>/dev/null | grep -q .; then
            _warn "Port $new_port is already in use — keeping ${cur_port}"; new_port=""
        else
            lines+=("Port $new_port")
        fi
    fi

    ensure_sshd_include
    put_file "$SSH_DROPIN" 600 <<EOF
# Managed by auto-hardon.sh
# sshd uses the FIRST value it reads for most options. This file is named 00-*
# so it wins over later drop-ins (e.g. 50-cloud-init.conf) and sshd_config itself.
$(printf '%s\n' "${lines[@]}")
EOF

    # Open the new port before restarting, close the old one after
    if [[ -n "$new_port" ]] && ufw_active; then
        run ufw limit "${new_port}/tcp" comment ssh
    fi
    if ssh_apply "$SSH_DROPIN"; then
        _ok "SSH hardened via $SSH_DROPIN (config validated with sshd -t)"
        [[ "$keyonly" == true ]] && _ok "SSH password login disabled (key-only)"
        if [[ -n "$new_port" ]]; then
            SSH_PORT="$new_port"
            ufw_active && ufw_delete_ssh_rules "$cur_port"
            _ok "SSH moved to port $new_port"
            _warn "Test a NEW connection on port $new_port before closing this one"
        fi
    fi
    [[ -z "$SSH_PORT" ]] && SSH_PORT="$cur_port"
}

# ── Services ──────────────────────────────────────────────────────────────────
declare -A SVC_HANDLED=()

disable_service() {
    local svc="${1%.service}" desc="$2" def="$3" units=()
    [[ -n "${SVC_HANDLED[$svc]+x}" ]] && return 0
    SVC_HANDLED[$svc]=1
    if ask "Disable ${svc} — ${desc}?" "$def"; then
        local u
        for u in "$svc.service" "$svc.socket" "$svc.path"; do unit_exists "$u" && units+=("$u"); done
        run systemctl disable --now "${units[@]}" && {
            _ok "Disabled: ${units[*]}"
            undo_note "systemctl enable --now ${units[*]}"
        }
    else
        _skip "Service: ${svc}"
    fi
}

step_services() {
    local before=$(( ${#APPLIED[@]} + ${#SKIPPED[@]} ))
    # 1) Known services — only offered if enabled or running
    local entry svc desc def
    local known=(
        "avahi-daemon|mDNS / Bonjour network discovery|Y"
        "cups-browsed|network printer discovery|Y"
        "cups|printer spooler|N"
        "bluetooth|Bluetooth|N"
        "rpcbind|RPC portmapper (only needed for NFS)|Y"
        "nfs-server|NFS file server|N"
        "smbd|Samba file sharing|N"
        "nmbd|NetBIOS name service|Y"
        "vsftpd|FTP server|Y"
        "snmpd|SNMP agent|Y"
        "openbsd-inetd|inetd super-server (telnetd etc.)|Y"
        "inetutils-inetd|inetd super-server (telnetd etc.)|Y"
        "xinetd|xinetd super-server|Y"
        "exim4|mail server|N"
        "postfix|mail server|N"
        "apache2|Apache web server|N"
        "nginx|nginx web server|N"
        "postgresql|PostgreSQL (Metasploit starts it when needed)|N"
        "mariadb|MariaDB / MySQL|N"
        "xrdp|remote desktop server|N"
    )
    for entry in "${known[@]}"; do
        IFS='|' read -r svc desc def <<<"$entry"
        unit_exists "$svc.service" || continue
        if systemctl is-enabled --quiet "$svc" 2>/dev/null || systemctl is-active --quiet "$svc" 2>/dev/null; then
            disable_service "$svc" "$desc" "$def"
        fi
    done

    # 2) Anything else listening on a non-loopback address
    if command -v ss >/dev/null; then
        local listeners
        listeners="$(ss -Htulpn 2>/dev/null)"
        if [[ -n "$listeners" ]]; then
            _info "Currently listening:"
            awk '{printf "      %-5s %-28s %s\n", $1, $5, $7}' <<<"$listeners" | tee -a "$LOG_FILE"
        fi
        local proto local_addr proc pid unit
        local skip_units=" ssh.service sshd.service NetworkManager.service systemd-networkd.service systemd-resolved.service systemd-timesyncd.service chrony.service dhcpcd.service "
        while read -r proto _ _ _ local_addr _ proc; do
            case "$local_addr" in 127.*|"[::1]"*|"::1"*|*"%lo:"*|localhost*) continue ;; esac
            pid="$(grep -oE 'pid=[0-9]+' <<<"$proc" | head -n1 | cut -d= -f2)"
            [[ -z "$pid" ]] && continue
            unit="$(ps -o unit= -p "$pid" 2>/dev/null | tr -d ' ')"
            [[ "$unit" == *.service ]] || continue
            [[ "$skip_units" == *" $unit "* ]] && continue
            disable_service "$unit" "listening on ${local_addr} (${proto})" N
        done <<<"$listeners"
    fi

    # 3) Legacy cleartext packages
    local servers=(telnetd inetutils-telnetd telnetd-ssl rsh-server rsh-redone-server nis talkd)
    local clients=(telnet rsh-client rsh-redone-client talk)
    local p found=()
    for p in "${servers[@]}"; do pkg_installed "$p" && found+=("$p"); done
    if (( ${#found[@]} )); then
        if ask "Remove legacy cleartext servers (${found[*]})?" Y; then
            run apt-get purge -y "${found[@]}" && { _ok "Removed: ${found[*]}"; undo_note "apt-get install ${found[*]}"; }
        else
            _skip "Legacy servers"
        fi
    fi
    found=()
    for p in "${clients[@]}"; do pkg_installed "$p" && found+=("$p"); done
    if (( ${#found[@]} )); then
        local cdef=Y; [[ "$PROFILE" == pentest ]] && cdef=N
        if ask "Remove legacy cleartext clients (${found[*]})? (pentesters may want to keep these)" "$cdef"; then
            run apt-get purge -y "${found[@]}" && { _ok "Removed: ${found[*]}"; undo_note "apt-get install ${found[*]}"; }
        else
            _skip "Legacy clients"
        fi
    fi
    (( ${#APPLIED[@]} + ${#SKIPPED[@]} == before )) && _info "Nothing unnecessary is enabled or listening on the network"
    return 0
}

# ── Kernel parameters ─────────────────────────────────────────────────────────
step_sysctl() {
    local file=/etc/sysctl.d/99-auto-hardon.conf routing=false ra=false fwd_def=N
    [[ "$PROFILE" == pentest ]] && fwd_def=Y
    command -v docker >/dev/null && fwd_def=Y
    if [[ "$PARANOID" == false ]] && \
       ask "Does this machine need IP forwarding? (Docker, VPN server, VM NAT, pivoting)" "$fwd_def"; then
        routing=true
    fi
    ask "Ignore IPv6 router advertisements? (breaks IPv6 auto-config — only if IPv6 is static/unused)" N && ra=true

    local fwd_block="" ra_block=""
    if [[ "$routing" == false ]]; then
        fwd_block="# Not a router
net.ipv4.ip_forward = 0
net.ipv6.conf.all.forwarding = 0"
    else
        fwd_block="# IP forwarding left unchanged (needed for Docker / VPN / pivoting)"
    fi
    if [[ "$ra" == true ]]; then
        ra_block="net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0"
    fi

    put_file "$file" 644 <<EOF
# Managed by auto-hardon.sh

$fwd_block

# Source routing (spoofing)
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0

# ICMP redirects
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
$ra_block

# TCP: SYN-flood protection, TIME-WAIT assassination
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1

# ICMP noise
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1

# Log packets with impossible source addresses
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1

# Reverse-path filter in LOOSE mode (strict breaks VPNs / multi-homed hosts)
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2

# Memory / kernel info leaks
kernel.randomize_va_space = 2
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.perf_event_paranoid = 3

# Attack surface
kernel.yama.ptrace_scope = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
kernel.kexec_load_disabled = 1
kernel.sysrq = 0
dev.tty.ldisc_autoload = 0

# Filesystem
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0
EOF

    if [[ "$DRY_RUN" == false ]]; then
        if sysctl -p "$file" >>"$LOG_FILE" 2>&1; then
            _ok "Kernel parameters applied ($file)"
        else
            _ok "Kernel parameters written ($file)"
            _warn "Some parameters were rejected by this kernel (normal in containers) — see log"
        fi
    else
        _ok "Kernel parameters ($file)"
    fi
}

# ── Kernel modules ────────────────────────────────────────────────────────────
step_modules() {
    local mods=(dccp sctp rds tipc cramfs freevxfs hfs hfsplus jffs2) m content=""
    if ask "Block rarely-used protocols and filesystems from loading (${mods[*]})?" Y; then
        content="# Managed by auto-hardon.sh"
        for m in "${mods[@]}"; do content+=$'\n'"install $m /bin/false"$'\n'"blacklist $m"; done
        put_file /etc/modprobe.d/auto-hardon-blacklist.conf 644 <<<"$content" \
            && _ok "Blocked kernel modules: ${mods[*]}"
        local loaded=()
        for m in "${mods[@]}"; do grep -qw "^$m" /proc/modules 2>/dev/null && loaded+=("$m"); done
        (( ${#loaded[@]} )) && _warn "Already loaded (blocked from next boot): ${loaded[*]}"
    else
        _skip "Module blacklist"
    fi
    if ask "Also block USB storage devices (usb-storage)?" N; then
        put_file /etc/modprobe.d/auto-hardon-usb-storage.conf 644 <<'EOF'
# Managed by auto-hardon.sh
install usb-storage /bin/false
blacklist usb-storage
EOF
        _ok "USB storage blocked"
    fi
}

# ── Core dumps, /dev/shm, Ctrl+Alt+Del, permissions ──────────────────────────
step_system() {
    if ask "Disable core dumps? (they can leak passwords and keys from memory)" Y; then
        put_file /etc/security/limits.d/auto-hardon.conf 644 <<'EOF'
# Managed by auto-hardon.sh
*    hard    core    0
EOF
        put_file /etc/systemd/coredump.conf.d/auto-hardon.conf 644 <<'EOF'
# Managed by auto-hardon.sh
[Coredump]
Storage=none
ProcessSizeMax=0
EOF
        _ok "Core dumps disabled"
    else
        _skip "Core dumps"
    fi

    if ask "Mount /dev/shm with nodev,nosuid,noexec?" Y; then
        if grep -qE '^\s*[^#[:space:]]+\s+/dev/shm\s' /etc/fstab 2>/dev/null; then
            _info "/dev/shm already has an fstab entry — left as-is: $(grep -E '^\s*[^#[:space:]]+\s+/dev/shm\s' /etc/fstab)"
        else
            if [[ "$DRY_RUN" == true ]]; then
                _log "${DIM}    [dry-run] append /dev/shm line to /etc/fstab${NC}"
            else
                backup_file /etc/fstab
                printf '%s\n' "tmpfs  /dev/shm  tmpfs  defaults,nodev,nosuid,noexec  0  0   # auto-hardon" >>/etc/fstab
            fi
            if run mount -o remount,nodev,nosuid,noexec /dev/shm; then
                _ok "/dev/shm mounted nodev,nosuid,noexec"
            else
                _ok "/dev/shm options added to fstab (apply after reboot)"
            fi
        fi
    else
        _skip "/dev/shm mount options"
    fi

    if ask "Stop Ctrl+Alt+Del from rebooting the machine at the console?" Y; then
        run systemctl mask ctrl-alt-del.target \
            && { _ok "Ctrl+Alt+Del reboot disabled"; undo_note "systemctl unmask ctrl-alt-del.target"; }
    else
        _skip "Ctrl+Alt+Del"
    fi

    if ask "Tighten permissions on cron, sshd_config and GRUB config?" Y; then
        local f mode want changed=0
        local -A perms=(
            [/etc/crontab]=600 [/etc/cron.d]=700 [/etc/cron.hourly]=700 [/etc/cron.daily]=700
            [/etc/cron.weekly]=700 [/etc/cron.monthly]=700 [/etc/ssh/sshd_config]=600
            [/boot/grub/grub.cfg]=600
        )
        for f in "${!perms[@]}"; do
            [[ -e "$f" ]] || continue
            want="${perms[$f]}"; mode="$(stat -c %a "$f")"
            [[ "$mode" == "$want" ]] && continue
            run chmod "$want" "$f" && { undo_note "chmod $mode $f"; ((changed++)); }
        done
        _ok "Permissions tightened ($changed changed)"
    else
        _skip "File permissions"
    fi
}

# ── fail2ban ──────────────────────────────────────────────────────────────────
step_fail2ban() {
    if ! ssh_server_present; then
        _info "No SSH server — fail2ban has nothing to protect"; _skip "fail2ban (no SSH)"; return 0
    fi
    ask "Install/enable fail2ban to ban SSH brute-force attempts?" Y || { _skip "fail2ban"; return 0; }
    apt_install fail2ban python3-systemd || { _skip "fail2ban (install failed)"; return 0; }
    local port="${SSH_PORT:-$(current_ssh_port)}"
    put_file /etc/fail2ban/jail.d/auto-hardon.local 644 <<EOF
# Managed by auto-hardon.sh
[DEFAULT]
bantime  = 1h
bantime.increment = true
findtime = 10m
maxretry = 5
backend  = systemd

[sshd]
enabled = true
port    = $port
EOF
    [[ -f /etc/fail2ban/jail.local ]] && _info "Your existing jail.local was left alone (jail.d/*.local takes priority where they overlap)"
    run systemctl enable fail2ban && run systemctl restart fail2ban \
        && _ok "fail2ban active for SSH on port $port (5 tries / 10 min → 1 h ban, escalating)"
}

# ── auditd ────────────────────────────────────────────────────────────────────
step_auditd() {
    ask "Install/enable auditd with baseline rules (accounts, sudo, SSH, cron, kernel modules)?" Y \
        || { _skip "auditd"; return 0; }
    apt_install auditd || { _skip "auditd (install failed)"; return 0; }

    local rules="## Managed by auto-hardon.sh — search with: ausearch -k <key>" p perm key
    local watches=(
        "/etc/passwd|wa|identity" "/etc/group|wa|identity" "/etc/shadow|wa|identity" "/etc/gshadow|wa|identity"
        "/etc/sudoers|wa|sudoers" "/etc/sudoers.d|wa|sudoers"
        "/etc/ssh/sshd_config|wa|sshd" "/etc/ssh/sshd_config.d|wa|sshd"
        "/etc/crontab|wa|cron" "/etc/cron.d|wa|cron" "/var/spool/cron|wa|cron"
        "/etc/systemd/system|wa|systemd"
        "/etc/sysctl.conf|wa|sysctl" "/etc/sysctl.d|wa|sysctl" "/etc/modprobe.d|wa|modules"
        "/usr/bin/sudo|x|priv_esc" "/usr/bin/su|x|priv_esc"
    )
    local w
    for w in "${watches[@]}"; do
        IFS='|' read -r p perm key <<<"$w"
        [[ -e "$p" ]] && rules+=$'\n'"-w $p -p $perm -k $key"
    done
    case "$(uname -m)" in
        x86_64)  rules+=$'\n'"-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules"
                 rules+=$'\n'"-a always,exit -F arch=b32 -S init_module,finit_module,delete_module -k modules" ;;
        aarch64) rules+=$'\n'"-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules" ;;
    esac
    put_file /etc/audit/rules.d/50-auto-hardon.rules 640 <<<"$rules"
    run systemctl enable --now auditd
    run augenrules --load && _ok "auditd running with baseline rules — logs at /var/log/audit/audit.log"
}

# ── AppArmor ──────────────────────────────────────────────────────────────────
step_apparmor() {
    ask "Enable AppArmor (confines apps that ship a profile)?" Y || { _skip "AppArmor"; return 0; }
    apt_install apparmor apparmor-utils apparmor-profiles || { _skip "AppArmor (install failed)"; return 0; }
    if apparmor_kernel_enabled; then
        run systemctl enable --now apparmor && _ok "AppArmor active"
        command -v aa-status >/dev/null && [[ "$DRY_RUN" == false ]] && \
            _info "$(aa-status 2>/dev/null | grep -m1 'profiles are loaded' || true)"
        return 0
    fi
    local grub=/etc/default/grub
    if [[ ! -f "$grub" ]]; then
        _warn "AppArmor is off in the kernel and there's no $grub — add 'apparmor=1 security=apparmor' to your boot parameters"
        return 0
    fi
    if grep -q 'apparmor=1' "$grub"; then
        _info "Boot parameters already enable AppArmor — reboot to activate"
    else
        if [[ "$DRY_RUN" == true ]]; then
            _log "${DIM}    [dry-run] add 'apparmor=1 security=apparmor' to GRUB_CMDLINE_LINUX_DEFAULT${NC}"
        else
            backup_file "$grub"
            sed -i -E 's/^(GRUB_CMDLINE_LINUX_DEFAULT=")(.*)"/\1\2 apparmor=1 security=apparmor"/' "$grub"
        fi
        run update-grub
    fi
    run systemctl enable apparmor && _ok "AppArmor enabled from next boot (kernel parameters added)"
}

# ── Automatic updates ─────────────────────────────────────────────────────────
step_autoupdates() {
    local kali=false def=Y what="security"
    if [[ "$OS_ID" == kali ]]; then
        kali=true; def=N; what="package"
        _note "Kali is rolling — there's no separate security channel, so auto-updates means upgrading everything unattended"
    fi
    ask "Enable automatic ${what} updates?" "$def" || { _skip "Automatic updates"; return 0; }
    apt_install unattended-upgrades || { _skip "Automatic updates (install failed)"; return 0; }
    put_file /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    if [[ "$kali" == true ]]; then
        put_file /etc/apt/apt.conf.d/51auto-hardon-kali 644 <<'EOF'
// Managed by auto-hardon.sh
// Debian's default origins never match Kali, so without this nothing gets upgraded.
Unattended-Upgrade::Origins-Pattern { "origin=Kali,archive=kali-rolling"; };
EOF
    fi
    run systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
    if [[ "$DRY_RUN" == false ]] && command -v unattended-upgrade >/dev/null; then
        unattended-upgrade --dry-run --debug 2>&1 | grep -m3 -iE 'allowed origins|Checking' >>"$LOG_FILE" || true
    fi
    _ok "Automatic ${what} updates enabled"
}

# ── umask ─────────────────────────────────────────────────────────────────────
step_umask() {
    ask "Set the default umask to 027 (new files not readable by other users)?" Y || { _skip "umask"; return 0; }
    put_file /etc/profile.d/99-auto-hardon-umask.sh 644 <<'EOF'
# Managed by auto-hardon.sh — owner rwx, group r-x, others none
umask 027
EOF
    if [[ -f /etc/login.defs ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            _log "${DIM}    [dry-run] set UMASK 027 in /etc/login.defs${NC}"
        else
            backup_file /etc/login.defs
            if grep -qE '^\s*UMASK\s' /etc/login.defs; then
                sed -i -E 's/^\s*UMASK\s+.*/UMASK\t\t027/' /etc/login.defs
            else
                printf 'UMASK\t\t027\n' >>/etc/login.defs
            fi
        fi
    fi
    _ok "Default umask 027 (shells + login.defs)"
}

# ── Banner ────────────────────────────────────────────────────────────────────
step_banner() {
    ask "Show a legal 'authorised access only' banner at login (console + SSH)?" Y || { _skip "Login banner"; return 0; }
    local text
    text="$(cat <<'BANNER'

  ╔══════════════════════════════════════════════════════════════╗
  ║  WARNING: Authorised access only. All activity is logged.    ║
  ║  Unauthorised access is prohibited and will be prosecuted.   ║
  ║  Disconnect now if you are not an authorised user.           ║
  ╚══════════════════════════════════════════════════════════════╝

BANNER
)"
    put_file /etc/issue 644 <<<"$text"
    put_file /etc/issue.net 644 <<<"$text"
    put_file /etc/motd 644 <<<"$text"
    _ok "Login banner set (/etc/issue, /etc/issue.net, /etc/motd)"
    if ssh_server_present; then
        ensure_sshd_include
        put_file "$SSH_BANNER_DROPIN" 600 <<<"Banner /etc/issue.net"
        ssh_apply "$SSH_BANNER_DROPIN" && _ok "SSH now shows the banner before login"
    fi
}

# ── IPv6 ──────────────────────────────────────────────────────────────────────
step_ipv6() {
    ask "Disable IPv6 on all interfaces? (only if nothing here uses it)" N || { _skip "IPv6 disable"; return 0; }
    # loopback is left alone — disabling ::1 breaks software that binds to it
    put_file /etc/sysctl.d/99-auto-hardon-ipv6.conf 644 <<'EOF'
# Managed by auto-hardon.sh
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
EOF
    if [[ "$DRY_RUN" == false ]]; then
        sysctl -p /etc/sysctl.d/99-auto-hardon-ipv6.conf >>"$LOG_FILE" 2>&1 \
            || _warn "Couldn't disable IPv6 at runtime — takes effect after reboot"
    fi
    _ok "IPv6 disabled (loopback kept)"
}

# ── ClamAV ────────────────────────────────────────────────────────────────────
step_clamav() {
    ask "Install ClamAV with automatic signature updates?" Y || { _skip "ClamAV"; return 0; }
    apt_install clamav clamav-freshclam || { _skip "ClamAV (install failed)"; return 0; }
    run systemctl enable --now clamav-freshclam \
        && _ok "ClamAV installed — signatures update automatically. Scan with: clamscan -ri /home"
}

# ── rkhunter ──────────────────────────────────────────────────────────────────
step_rkhunter() {
    ask "Run an rkhunter rootkit scan (and save a baseline)?" Y || { _skip "rkhunter"; return 0; }
    apt_install rkhunter || { _skip "rkhunter (install failed)"; return 0; }
    if [[ "$DRY_RUN" == true ]]; then
        _log "${DIM}    [dry-run] rkhunter --propupd && rkhunter --check --sk --rwo${NC}"; return 0
    fi
    # Known false positives on Kali / Debian desktops
    local fps=(lwp-request sem.haveged /etc/.java /etc/.updated thunar xfdesktop firefox-esr)
    run rkhunter --propupd
    _info "Scanning (a minute or two)..."
    local out line pat is_fp real=false
    out="$(rkhunter --check --sk --rwo 2>&1 || true)"
    printf '%s\n' "$out" >>"$LOG_FILE"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        is_fp=false
        for pat in "${fps[@]}"; do [[ "$line" == *"$pat"* ]] && { is_fp=true; break; }; done
        if [[ "$is_fp" == true ]]; then
            _lograw "    $line   ← known Kali/Debian false positive"
        elif [[ "$line" == Warning:* ]]; then
            _lograw "    $line"; real=true
        else
            _lograw "    $line"
        fi
    done <<<"$out"
    [[ "$real" == true ]] && _warn "rkhunter warnings outside the known false positives — review /var/log/rkhunter.log"
    _ok "rkhunter baseline saved — full log at /var/log/rkhunter.log"
}

# ── Lynis ─────────────────────────────────────────────────────────────────────
step_lynis() {
    ask "Run a Lynis audit and record the hardening score? (read-only)" Y || { _skip "Lynis"; return 0; }
    apt_install lynis || { _skip "Lynis (install failed)"; return 0; }
    local report=/var/log/lynis-report.dat
    [[ -r "$report" ]] && LYNIS_PREV="$(awk -F= '/^hardening_index=/{print $2}' "$report")"
    _info "Auditing (a few minutes)..."
    if run lynis audit system --quiet --no-colors && [[ "$DRY_RUN" == false && -r "$report" ]]; then
        LYNIS_INDEX="$(awk -F= '/^hardening_index=/{print $2}' "$report")"
        local w s
        w="$(grep -c '^warning\[\]=' "$report" || true)"
        s="$(grep -c '^suggestion\[\]=' "$report" || true)"
        _ok "Lynis hardening index: ${LYNIS_INDEX:-?}/100 (${w} warnings, ${s} suggestions — see /var/log/lynis.log)"
    fi
}

# ═════════════════════════════════════════════════════════════════════════════
#  MAIN
# ═════════════════════════════════════════════════════════════════════════════
if [[ "$UNDO" == true ]]; then
    do_undo
fi

show_banner
preflight
choose_profile
choose_steps

RUN_LIST=()
for s in "${STEP_IDS[@]}"; do [[ -n "${SELECTED[$s]+x}" ]] && RUN_LIST+=("$s"); done
if (( ${#RUN_LIST[@]} == 0 )); then
    _log "  Nothing selected — exiting."; exit 0
fi

_log "${W}  Profile: ${PROFILE}  ·  ${#RUN_LIST[@]} steps${NC}"
if interactive && [[ "$PARANOID" == false ]]; then
    ask "Start?" Y || { _log "Cancelled."; exit 0; }
fi

total=${#RUN_LIST[@]}; n=0
for s in "${RUN_LIST[@]}"; do
    n=$((n + 1))
    SECTION_SKIP=false
    _log "\n${B}${W}  [${n}/${total}] ${STEP_TITLE[$s]}${NC}"
    _log "${B}  $(printf '─%.0s' {1..60})${NC}"
    "step_$s"
    [[ "$SECTION_SKIP" == true ]] && _log "${Y}  ⚡  Step interrupted — moving on${NC}"
done
SECTION_SKIP=false

# ── Summary ───────────────────────────────────────────────────────────────────
_log "\n${B}${W}  SUMMARY${NC}"
_log "${B}  $(printf '─%.0s' {1..60})${NC}\n"

_log "${G}${W}  Applied (${#APPLIED[@]}):${NC}"
if (( ${#APPLIED[@]} == 0 )); then _log "${DIM}    (nothing)${NC}"
else for item in "${APPLIED[@]}"; do _lograw "    ✔  ${item}"; done; fi

_log "\n${DIM}${W}  Skipped (${#SKIPPED[@]}):${NC}"
if (( ${#SKIPPED[@]} == 0 )); then _log "${DIM}    (nothing)${NC}"
else for item in "${SKIPPED[@]}"; do _lograw "    ─  ${item}"; done; fi

if (( ${#WARNINGS_LIST[@]} )); then
    _log "\n${Y}${W}  Needs your attention (${#WARNINGS_LIST[@]}):${NC}"
    for item in "${WARNINGS_LIST[@]}"; do _lograw "    ⚠  ${item}"; done
fi

if [[ -n "$LYNIS_INDEX" ]]; then
    _log "\n${W}  Lynis hardening index: ${G}${LYNIS_INDEX}/100${NC}${LYNIS_PREV:+${DIM}  (previous run: ${LYNIS_PREV})${NC}}"
fi

_log "\n${C}  Log ............ ${W}${LOG_FILE}${NC}"
if [[ "$DRY_RUN" == false && -d "$BACKUP_DIR" ]]; then
    _log "${C}  Backups ........ ${W}${BACKUP_DIR}${NC}"
    _log "${C}  Roll back with . ${W}sudo $0 --undo ${TS}${NC}"
fi
_log ""
if [[ "$DRY_RUN" == true ]]; then
    _log "${Y}  ⚠  Dry-run — nothing on this system was changed.${NC}"
else
    _log "${G}  ✔  Done. Reboot so kernel, module and boot changes fully take effect.${NC}"
fi
_log ""
