#!/usr/bin/env bash
# dashmotd installer — clean install only.
# Usage:
#   sudo ./install.sh [--no-static-motd]
#   curl -fsSL https://raw.githubusercontent.com/<owner>/dashmotd/main/install.sh | sudo bash
#
# Environment:
#   DASHMOTD_REPO     GitHub repo URL (default: https://github.com/wsj-br/dashmotd)
#   DASHMOTD_REF      git ref / branch / tag for tarball (default: main)
#   DASHMOTD_TARBALL  local .tar.gz path or URL (overrides DASHMOTD_REPO)
#   DASHMOTD_CONFIG_ACTION  keep|replace — force site-config conflict choice (default: prompt / keep)
#   DASHMOTD_RETIRED_SECTIONS_ACTION  keep|remove — force handling of config
#                                     references to removed section scripts
#
# Copyright (c) 2026 Waldemar Scudeller Junior.  Licensed under MIT License

set -euo pipefail

PREFIX="/opt/dashmotd"
UNIT_DIR="/etc/systemd/system"
MOTD_DIR="/etc/update-motd.d"
# Default: backup /etc/motd, blank it (pam would otherwise print it after
# the dashboard), and show the backup before the dashboard on login shells.
SHOW_STATIC=1

# Default repo for curl|bash bootstrap (must match the published GitHub repo).
DASHMOTD_REPO="${DASHMOTD_REPO:-https://github.com/wsj-br/dashmotd}"
DASHMOTD_REF="${DASHMOTD_REF:-main}"

log()  { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: install.sh [options]

Options:
  --no-static-motd    Do not show the old /etc/motd text before the dashboard
                      (still blanks /etc/motd so pam does not print it after)
  -h, --help          Show this help

Environment:
  DASHMOTD_REPO           GitHub repo to fetch when bootstrapping (curl | bash)
  DASHMOTD_REF            Branch/tag/ref for the tarball (default: main)
  DASHMOTD_TARBALL        Local path or URL of a release tarball (overrides repo)
  DASHMOTD_CONFIG_ACTION  keep|replace — force config conflict choice (skip prompt)
  DASHMOTD_RETIRED_SECTIONS_ACTION
                          keep|remove — force handling of config references
                          to section scripts removed from the repository
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-static-motd) SHOW_STATIC=0 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
    shift
done

# Re-exec as root if needed.
# Piped installs (curl | bash) cannot be re-read after parsing, so require sudo:
#   curl -fsSL .../install.sh | sudo bash
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    self="${BASH_SOURCE[0]:-}"
    if [[ -z "$self" || "$self" == "/dev/stdin" || "$self" == /dev/fd/* ]]; then
        die "root privileges required — re-run as: curl -fsSL <url> | sudo bash"
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        die "root privileges required"
    fi
    extra_args=()
    (( ! SHOW_STATIC )) && extra_args+=(--no-static-motd)
    exec sudo --preserve-env=DASHMOTD_REPO,DASHMOTD_REF,DASHMOTD_TARBALL,DASHMOTD_CONFIG_ACTION,DASHMOTD_RETIRED_SECTIONS_ACTION,SUDO_USER \
        bash "$self" "${extra_args[@]}"
fi

# Resolve source tree: local checkout, or bootstrap from tarball.
# $1 = parent-owned temp dir used when downloading (never created in a subshell).
# Prints ONLY the absolute path on stdout; all messages go to stderr.
resolve_source() {
    local tmp="$1" here self tarball_url extract_dir
    # When piped through curl, BASH_SOURCE may be empty or /dev/fd/*
    self="${BASH_SOURCE[0]:-}"
    if [[ -n "$self" && -f "$self" && "$self" != "/dev/stdin" && "$self" != /dev/fd/* ]]; then
        here="$(cd "$(dirname "$(readlink -f "$self")")" && pwd)"
        if [[ -f "$here/config" && -d "$here/sections" && -x "$here/bin/dashmotd-render" ]]; then
            printf '%s\n' "$here"
            return 0
        fi
    fi

    # Bootstrap: download tarball into the caller-provided temp directory
    [[ -n "$tmp" && -d "$tmp" ]] || die "bootstrap temp directory missing"

    if [[ -n "${DASHMOTD_TARBALL:-}" ]]; then
        if [[ -f "$DASHMOTD_TARBALL" ]]; then
            log "using local tarball $DASHMOTD_TARBALL" >&2
            tar -xzf "$DASHMOTD_TARBALL" -C "$tmp"
        else
            log "downloading tarball $DASHMOTD_TARBALL" >&2
            if command -v curl >/dev/null 2>&1; then
                curl -fsSL "$DASHMOTD_TARBALL" | tar -xz -C "$tmp"
            else
                wget -qO - "$DASHMOTD_TARBALL" | tar -xz -C "$tmp"
            fi
        fi
    else
        # GitHub archive URL: https://github.com/owner/repo/archive/refs/heads/main.tar.gz
        local repo="${DASHMOTD_REPO%/}"
        tarball_url="${repo}/archive/refs/heads/${DASHMOTD_REF}.tar.gz"
        log "downloading ${tarball_url}" >&2
        if command -v curl >/dev/null 2>&1; then
            if ! curl -fsSL "$tarball_url" | tar -xz -C "$tmp"; then
                tarball_url="${repo}/archive/refs/tags/${DASHMOTD_REF}.tar.gz"
                log "retrying ${tarball_url}" >&2
                curl -fsSL "$tarball_url" | tar -xz -C "$tmp"
            fi
        else
            wget -qO - "$tarball_url" | tar -xz -C "$tmp"
        fi
    fi

    extract_dir="$(find "$tmp" -mindepth 1 -maxdepth 1 -type d | head -n1)"
    [[ -n "$extract_dir" && -f "$extract_dir/config" ]] || die "downloaded archive does not look like dashmotd"
    printf '%s\n' "$extract_dir"
}

# Create bootstrap temp in the parent so cleanup survives command substitution.
BOOTSTRAP_TMP="$(mktemp -d)"
# shellcheck disable=SC2064
trap 'rm -rf "$BOOTSTRAP_TMP"' EXIT
SRC="$(resolve_source "$BOOTSTRAP_TMP")"
log "source tree: $SRC"

# shellcheck source=/dev/null
source "$SRC/lib/distro.sh"
# shellcheck source=/dev/null
source "$SRC/lib/users.sh"
dashmotd_detect_os
log "detected OS family=${DASHMOTD_OS_FAMILY} pkg=${DASHMOTD_PKG_MANAGER}"

# --- dependency checks -------------------------------------------------------
need_cmd() {
    local c="$1"
    command -v "$c" >/dev/null 2>&1 || return 1
}

missing=()
for c in bash paste free awk sed grep mktemp; do
    need_cmd "$c" || missing+=("$c")
done
# Recommended (sections degrade gracefully without them)
optional_missing=()
for c in smartctl figlet; do
    need_cmd "$c" || optional_missing+=("$c")
done
# Need at least one HTTP client
if ! need_cmd curl && ! need_cmd wget; then
    optional_missing+=("curl|wget")
fi
need_cmd docker || optional_missing+=("docker")
# Arch: checkupdates improves pacman upgrade counts
if [[ "$DASHMOTD_PKG_MANAGER" == "pacman" ]] && ! need_cmd checkupdates; then
    optional_missing+=("checkupdates(pacman-contrib)")
fi

if (( ${#missing[@]} > 0 )); then
    case "$DASHMOTD_PKG_MANAGER" in
        apt)    hint="apt-get install -y util-linux procps" ;;
        dnf)    hint="dnf install -y util-linux procps-ng" ;;
        yum)    hint="yum install -y util-linux procps-ng" ;;
        pacman) hint="pacman -S --needed util-linux procps-ng" ;;
        zypper) hint="zypper install -y util-linux procps" ;;
        *)      hint="install: util-linux procps paste awk" ;;
    esac
    die "missing required commands: ${missing[*]}  (try: ${hint})"
fi
if (( ${#optional_missing[@]} > 0 )); then
    warn "optional tools missing (sections will degrade): ${optional_missing[*]}"
    case "$DASHMOTD_PKG_MANAGER" in
        apt)
            warn "hint: apt-get install -y smartmontools wget curl figlet"
            ;;
        dnf|yum)
            warn "hint: ${DASHMOTD_PKG_MANAGER} install -y smartmontools wget curl figlet"
            ;;
        pacman)
            warn "hint: pacman -S --needed smartmontools wget curl figlet pacman-contrib"
            ;;
        zypper)
            warn "hint: zypper install -y smartmontools wget curl figlet"
            ;;
    esac
fi

# --- install files -----------------------------------------------------------
log "installing to $PREFIX"
mkdir -p "$PREFIX"/{bin,lib,sections,cache,update-motd.d,systemd,share/figlet}
# shellcheck source=/dev/null
source "$SRC/lib/site_config.sh"
dashmotd_install_site_config "$SRC/config" "$PREFIX"
# Kept site config may reference section scripts removed upstream; ask whether
# to drop those references (or honor DASHMOTD_RETIRED_SECTIONS_ACTION).
dashmotd_process_retired_sections "$PREFIX/config" "$SRC"
install -m 0644 "$SRC/LICENSE" "$PREFIX/LICENSE" 2>/dev/null || true
install -m 0644 "$SRC/README.md" "$PREFIX/README.md" 2>/dev/null || true
if [[ -d "$SRC/docs" ]]; then
    mkdir -p "$PREFIX/docs"
    install -m 0644 "$SRC"/docs/*.md "$PREFIX/docs/" 2>/dev/null || true
fi
install -m 0755 "$SRC"/bin/* "$PREFIX/bin/"
install -m 0644 "$SRC"/lib/*.sh "$PREFIX/lib/"
# cpu.sh must be executable
chmod 0755 "$PREFIX/lib/cpu.sh"
if [[ -d "$SRC/share/figlet" ]]; then
    install -m 0644 "$SRC"/share/figlet/* "$PREFIX/share/figlet/"
fi
install -m 0755 "$SRC"/sections/* "$PREFIX/sections/"
# If the kept config referenced section scripts removed upstream, drop those
# retired scripts and their collected caches from the prefix.
for retired in ${DASHMOTD_RETIRED_SECTION_SCRIPTS:-}; do
    rm -f "$PREFIX/sections/$retired"
done
if [[ -n "${DASHMOTD_RETIRED_SECTION_KEYS_ALL:-}" ]]; then
    for key in $DASHMOTD_RETIRED_SECTION_KEYS_ALL; do
        rm -f "$PREFIX/cache/sections/$key"
    done
fi
install -m 0644 "$SRC/systemd/dashmotd.service" "$PREFIX/systemd/dashmotd.service"
install -m 0644 "$SRC/systemd/dashmotd.timer" "$PREFIX/systemd/dashmotd.timer"
install -m 0755 "$SRC/install.sh" "$PREFIX/install.sh"
install -m 0755 "$SRC/uninstall.sh" "$PREFIX/uninstall.sh" 2>/dev/null || true
install -m 0755 "$SRC/update.sh" "$PREFIX/update.sh" 2>/dev/null || true

# --- display path (distro-aware) ---------------------------------------------
# Interactive shells: system-wide /etc/bash.bashrc or /etc/bashrc.
# Debian-family: still disable 10-uname (kernel is in the dashboard) and skip
# profile.d — /etc/profile already sources the bashrc hook. Distros without
# update-motd.d get /etc/profile.d/zzz-dashmotd.sh for login shells.
USED_UPDATE_MOTD=0

if [[ -d "$MOTD_DIR" ]]; then
    USED_UPDATE_MOTD=1
    if [[ -x "$MOTD_DIR/10-uname" ]]; then
        log "disabling $MOTD_DIR/10-uname (kernel shown in dashboard)"
        chmod -x "$MOTD_DIR/10-uname"
    fi
fi

# Remove a dashmotd-owned fallback left by an older install. Keeping both
# paths active would display the dashboard twice on login.
if (( USED_UPDATE_MOTD )) && [[ -e /etc/profile.d/zzz-dashmotd.sh ]]; then
    log "removing stale /etc/profile.d/zzz-dashmotd.sh"
    rm -f /etc/profile.d/zzz-dashmotd.sh
fi

# profile.d for login shells on distros without update-motd.d
if (( ! USED_UPDATE_MOTD )) && [[ -d /etc/profile.d ]]; then
    log "installing /etc/profile.d/zzz-dashmotd.sh (login shells)"
    cat > /etc/profile.d/zzz-dashmotd.sh <<'PROFILE'
# dashmotd — render dashboard (live + collected cache) on interactive login shells
# DASHMOTD_LOGIN=1: print static /etc/motd backup before the dashboard
# DASHMOTD_AUTO=1: show at most once per tty/session (skip sudo -i / nested shells)
case $- in
    *i*) ;;
    *) return 0 ;;
esac
if [ -n "${DASHMOTD_SHOWN:-}" ]; then
    return 0
fi
if [ -x /opt/dashmotd/bin/dashmotd-render ]; then
    DASHMOTD_LOGIN=1 DASHMOTD_AUTO=1 /opt/dashmotd/bin/dashmotd-render
    DASHMOTD_SHOWN=1
    export DASHMOTD_SHOWN
fi
PROFILE
    chmod 0644 /etc/profile.d/zzz-dashmotd.sh
fi

# PAM sanity check (informative)
for pam in /etc/pam.d/sshd /etc/pam.d/login; do
    if [[ -f "$pam" ]] && ! grep -q 'pam_motd' "$pam"; then
        warn "$pam has no pam_motd entry — relying on profile.d / system bashrc hook"
    fi
done

# Systemd units
if [[ -d /run/systemd/system ]]; then
    log "installing systemd units"
    install -m 0644 "$PREFIX/systemd/dashmotd.service" "$UNIT_DIR/dashmotd.service"
    install -m 0644 "$PREFIX/systemd/dashmotd.timer" "$UNIT_DIR/dashmotd.timer"
    systemctl daemon-reload
    systemctl enable --now dashmotd.timer
else
    warn "systemd not detected; install a cron job that runs $PREFIX/bin/dashmotd-collect"
fi

# Banner + initial collect + render
log "generating hostname banner"
"$PREFIX/bin/dashmotd-banner" >/dev/null
log "collecting cached section data"
"$PREFIX/bin/dashmotd-collect"
log "rendering initial dashboard"
"$PREFIX/bin/dashmotd-render" >/dev/null

# Remove per-user hooks left by older releases, then install system-wide hook
# for all interactive shells (/etc/bash.bashrc or /etc/bashrc).
log "removing legacy per-user bashrc hooks (if any)"
dashmotd_remove_legacy_user_hooks
dashmotd_install_system_hook >/dev/null || true

# Clean stale once-guard stamps from /tmp that may block rendering after
# updating from buggy versions (e.g., the literal "not_a_tty" stamp).
if [[ -d /tmp/dashmotd-once ]]; then
    log "clearing stale once-guard stamps"
    rm -rf /tmp/dashmotd-once
fi

# Move static /etc/motd before the dashboard (pam prints it after dynamic MOTD).
# Backup + blank so the text is not duplicated after dashmotd.
if [[ -s /etc/motd ]]; then
    if [[ ! -e /etc/motd.dashmotd.bak ]]; then
        log "backing up /etc/motd -> /etc/motd.dashmotd.bak"
        cp -a /etc/motd /etc/motd.dashmotd.bak
    fi
    log "blanking /etc/motd (shown before dashboard on login shells when enabled)"
    : > /etc/motd
elif [[ ! -e /etc/motd.dashmotd.bak ]]; then
    # Ensure the file exists so pam_motd has a harmless empty static MOTD
    : > /etc/motd 2>/dev/null || true
fi

if (( SHOW_STATIC )) && [[ -s /etc/motd.dashmotd.bak ]]; then
    log "enabling static MOTD preamble before dashboard"
    touch "$PREFIX/show-static-motd"
else
    rm -f "$PREFIX/show-static-motd"
fi

log "done. Preview with: /opt/dashmotd/bin/dashmotd-render"
log "Timer status: systemctl list-timers dashmotd.timer"
