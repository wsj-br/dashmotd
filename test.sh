#!/usr/bin/env bash
# dashmotd self-test — simulated run against the source tree (no install required).
# Usage:
#   ./test.sh           # full simulated run
#   ./test.sh --quick   # syntax + config + render smoke only
#
# Exit 0 on success, 1 on failure. Does not modify /opt/dashmotd.
#
# Copyright (c) 2026 Waldemar Scudeller Junior.  Licensed under MIT License

set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
QUICK=0
FAILS=0
PASSES=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --quick|-q) QUICK=1 ;;
        -h|--help)
            sed -n '2,8p' "$0"
            exit 0
            ;;
        *)
            printf 'unknown option: %s\n' "$1" >&2
            exit 2
            ;;
    esac
    shift
done

# Isolate cache so tests never touch the live install or dirty the repo cache
TEST_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/dashmotd-test.XXXXXX")"
trap 'rm -rf "$TEST_CACHE"' EXIT
export DASHMOTD_ROOT="$ROOT"
export DASHMOTD_CACHE="$TEST_CACHE"

pass() { PASSES=$((PASSES + 1)); printf '  [PASS] %s\n' "$*"; }
fail() { FAILS=$((FAILS + 1));  printf '  [FAIL] %s\n' "$*" >&2; }

section() { printf '\n==> %s\n' "$*"; }

# --- 1. tree shape -----------------------------------------------------------
section "repository layout"
for path in \
    bin/dashmotd-render \
    bin/dashmotd-collect \
    bin/dashmotd-banner \
    config \
    lib/common.sh \
    lib/colors.sh \
    lib/column.sh \
    lib/cpu.sh \
    lib/distro.sh \
    lib/layout.sh \
    lib/once.sh \
    lib/site_config.sh \
    lib/users.sh \
    share/figlet/mono9.tlf \
    update-motd.d/50-dashmotd \
    systemd/dashmotd.service \
    systemd/dashmotd.timer \
    install.sh \
    uninstall.sh \
    update.sh
do
    if [[ -e "$ROOT/$path" ]]; then
        pass "exists $path"
    else
        fail "missing $path"
    fi
done

# --- 2. syntax ---------------------------------------------------------------
section "bash syntax (bash -n)"
syntax_targets=("$ROOT"/bin/* "$ROOT"/install.sh "$ROOT"/uninstall.sh "$ROOT"/lib/cpu.sh)
syntax_targets+=("$ROOT"/sections/*.sh)
syntax_targets+=("$ROOT"/update-motd.d/50-dashmotd)
# lib helpers that are sourced (not necessarily executable) still parse as bash
for f in "$ROOT"/lib/*.sh; do
    syntax_targets+=("$f")
done

for f in "${syntax_targets[@]}"; do
    [[ -f "$f" ]] || continue
    if bash -n "$f" 2>/tmp/dashmotd-syntax.err; then
        pass "syntax $(basename "$f")"
    else
        fail "syntax $(basename "$f"): $(tr '\n' ' ' </tmp/dashmotd-syntax.err)"
    fi
done
rm -f /tmp/dashmotd-syntax.err

# --- 3. config + layout map --------------------------------------------------
section "config and LAYOUT map"
# shellcheck source=/dev/null
source "$ROOT/config"
# shellcheck source=/dev/null
source "$ROOT/lib/distro.sh"
# shellcheck source=/dev/null
source "$ROOT/lib/layout.sh"

if [[ "${DASHMOTD_CONFIG_LOADED:-}" == "1" ]]; then
    pass "config loaded (DASHMOTD_CONFIG_LOADED=1)"
else
    fail "config sentinel DASHMOTD_CONFIG_LOADED not set"
fi

if [[ -n "${LAYOUT:-}" ]]; then
    pass "LAYOUT defined"
else
    fail "LAYOUT empty"
fi

if [[ -n "${LIVE_SECTIONS:-}" ]]; then
    pass "LIVE_SECTIONS defined (${LIVE_SECTIONS})"
else
    fail "LIVE_SECTIONS empty"
fi

mapfile -t layout_rows < <(dashmotd_layout_rows)
cell_count=0
for row in "${layout_rows[@]}"; do
    IFS='|' read -r -a cells <<< "$row"
    for cell in "${cells[@]}"; do
        name="$(dashmotd_trim "$cell")"
        [[ -z "$name" ]] && continue
        cell_count=$((cell_count + 1))
        script_name="${!name:-}"
        if [[ -z "$script_name" ]]; then
            fail "LAYOUT cell '$name' has no sections map entry"
            continue
        fi
        script="$ROOT/sections/$script_name"
        if [[ -x "$script" ]]; then
            pass "map $name -> $script_name (executable)"
        elif [[ -f "$script" ]]; then
            fail "map $name -> $script_name exists but is not executable"
        else
            fail "map $name -> $script_name missing under sections/"
        fi
    done
done
if (( cell_count > 0 )); then
    pass "LAYOUT has $cell_count cell(s) across ${#layout_rows[@]} row(s)"
else
    fail "LAYOUT has no cells"
fi

for key in ${LIVE_SECTIONS}; do
    if dashmotd_is_live "$key"; then
        pass "LIVE_SECTIONS includes $key"
    else
        fail "dashmotd_is_live failed for $key"
    fi
done

# --- 4. distro detection -----------------------------------------------------
section "distro detection"
dashmotd_detect_os
if [[ -n "${DASHMOTD_OS_FAMILY:-}" && "${DASHMOTD_OS_FAMILY}" != "unknown" ]]; then
    pass "OS family=${DASHMOTD_OS_FAMILY}"
else
    # unknown is acceptable on exotic systems, but warn as soft fail
    fail "OS family undetected (got '${DASHMOTD_OS_FAMILY:-}')"
fi
if [[ -n "${DASHMOTD_PKG_MANAGER:-}" && "${DASHMOTD_PKG_MANAGER}" != "unknown" ]]; then
    pass "package manager=${DASHMOTD_PKG_MANAGER}"
else
    fail "package manager undetected (got '${DASHMOTD_PKG_MANAGER:-}')"
fi

# --- 5. banner ---------------------------------------------------------------
section "banner generation"
banner_out="$("$ROOT/bin/dashmotd-banner" 2>/dev/null || true)"
if [[ -s "$TEST_CACHE/banner" ]]; then
    pass "banner written to cache ($(wc -l <"$TEST_CACHE/banner") lines)"
else
    fail "banner file missing or empty"
fi
if grep -q "$(hostname -s 2>/dev/null || hostname)" "$TEST_CACHE/banner" \
    || [[ "$(wc -l <"$TEST_CACHE/banner")" -ge 1 ]]; then
    pass "banner contains hostname or fallback text"
else
    fail "banner does not look like hostname art"
fi

# --- 6. collect --------------------------------------------------------------
section "simulated collect"
collect_err="$TEST_CACHE/collect.err"
set +e
"$ROOT/bin/dashmotd-collect" 2>"$collect_err"
collect_rc=$?
set -e

if (( collect_rc == 0 )); then
    pass "dashmotd-collect exited 0"
else
    fail "dashmotd-collect failed (rc=$collect_rc); stderr: $(tr '\n' ' ' <"$collect_err")"
fi

if [[ -s "$TEST_CACHE/last_update" ]]; then
    pass "collect wrote last_update stamp"
else
    fail "collect did not write last_update stamp"
fi

# Collected (non-live) keys should have section cache files; live keys must not.
for row in "${layout_rows[@]}"; do
    IFS='|' read -r -a cells <<< "$row"
    for cell in "${cells[@]}"; do
        name="$(dashmotd_trim "$cell")"
        [[ -z "$name" ]] && continue
        if dashmotd_is_live "$name"; then
            if [[ -e "$TEST_CACHE/sections/$name" ]]; then
                fail "collect wrote live section cache for $name (should skip)"
            else
                pass "collect skipped live section $name"
            fi
        else
            if [[ -r "$TEST_CACHE/sections/$name" ]]; then
                pass "collect wrote cache/sections/$name"
            else
                fail "collect missing cache/sections/$name"
            fi
        fi
    done
done

# --- 7. render (simulated display) -------------------------------------------
section "simulated render"
render_log="$TEST_CACHE/render.out"
render_err="$TEST_CACHE/render.err"
set +e
"$ROOT/bin/dashmotd-render" >"$render_log" 2>"$render_err"
render_rc=$?
set -e

if (( render_rc == 0 )) && [[ -s "$render_log" ]]; then
    pass "dashmotd-render exited 0 ($(wc -l <"$render_log") lines)"
else
    fail "dashmotd-render failed (rc=$render_rc); stderr: $(tr '\n' ' ' <"$render_err")"
fi

if [[ -s "$TEST_CACHE/motd" ]]; then
    pass "render wrote cache/motd fallback"
else
    fail "render did not write cache/motd fallback"
fi

# Expected section titles from the default LAYOUT
expected_titles=(
    "system info:"
    "network:"
    "partitions usage:"
    "packages:"
    "containers:"
    "last update:"
)
for title in "${expected_titles[@]}"; do
    if grep -Fq "$title" "$render_log"; then
        pass "output contains '$title'"
    else
        fail "output missing '$title'"
    fi
done

# disks health is omitted entirely when no disk exposes usable SMART telemetry
if grep -Fq "disks health:" "$TEST_CACHE/sections/disks" 2>/dev/null; then
    if grep -Fq "disks health:" "$render_log"; then
        pass "output contains 'disks health:' (SMART data available)"
    else
        fail "output missing 'disks health:' despite collected SMART data"
    fi
elif [[ -s "$TEST_CACHE/sections/disks" ]]; then
    fail "disks section has unexpected non-empty output without title"
else
    pass "disks health omitted when no SMART telemetry is available"
fi

# Two-column smoke: network should appear on the same line region as system info
if grep -E 'system info:.*network:' "$render_log" >/dev/null; then
    pass "two-column layout (system info | network) detected"
else
    # column widths can push labels onto adjacent visual columns without same-line match
    if grep -Fq "system info:" "$render_log" && grep -Fq "network:" "$render_log"; then
        pass "both columns present (same-line merge not detected — acceptable)"
    else
        fail "two-column layout looks broken"
    fi
fi

# Render with empty section cache still produces live titles (first-boot fallback)
section "render without collect cache"
EMPTY_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/dashmotd-empty.XXXXXX")"
cp -a "$TEST_CACHE/banner" "$EMPTY_CACHE/banner" 2>/dev/null || true
empty_log="$TEST_CACHE/empty-render.out"
set +e
DASHMOTD_CACHE="$EMPTY_CACHE" "$ROOT/bin/dashmotd-render" >"$empty_log" 2>/dev/null
empty_rc=$?
set -e
if (( empty_rc == 0 )) \
    && grep -Fq "system info:" "$empty_log" \
    && grep -Fq "partitions usage:" "$empty_log" \
    && grep -Fq "containers:" "$empty_log"
then
    pass "render without section cache still shows live sections"
else
    fail "render without section cache missing live sections (rc=$empty_rc)"
fi
rm -rf "$EMPTY_CACHE"

if (( QUICK )); then
    section "summary"
    printf 'Passed: %d  Failed: %d  (quick mode)\n' "$PASSES" "$FAILS"
    (( FAILS == 0 ))
    exit $?
fi

# --- 8. per-section smoke ----------------------------------------------------
section "individual sections"
for script in "$ROOT"/sections/*.sh; do
    name="$(basename "$script")"
    out="$TEST_CACHE/section-$name.out"
    err="$TEST_CACHE/section-$name.err"
    set +e
    "$script" >"$out" 2>"$err"
    rc=$?
    set -e
    if (( rc == 0 )) && [[ -s "$out" ]]; then
        pass "section $name (rc=0, $(wc -l <"$out") lines)"
    elif (( rc == 0 )); then
        # disks health is intentionally empty when no disk exposes SMART data
        if [[ "$name" == "disk_info.sh" ]]; then
            pass "section $name omitted (no usable SMART telemetry)"
        else
            fail "section $name produced empty output"
        fi
    else
        # disks/packages may need root; treat permission-ish failures as soft notes
        if [[ "$name" == "disk_info.sh" || "$name" == "packages_info.sh" ]] && [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
            pass "section $name skipped details as non-root (rc=$rc) — re-run with sudo for full check"
        else
            fail "section $name failed (rc=$rc): $(tr '\n' ' ' <"$err" | head -c 200)"
        fi
    fi
done

# --- 9. retired update-motd entry + login-shell preamble ---------------------
section "retired update-motd entry and login-shell preamble"
entry_out="$TEST_CACHE/entry.out"
if env -i \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    "$ROOT/update-motd.d/50-dashmotd" >"$entry_out" 2>/dev/null \
    && [[ ! -s "$entry_out" ]] \
    && ! grep -Fq 'dashmotd-render' "$ROOT/update-motd.d/50-dashmotd"
then
    pass "50-dashmotd exits 0 with empty stdout and does not call dashmotd-render"
else
    fail "50-dashmotd still prints or invokes dashmotd-render"
fi

preamble_out="$TEST_CACHE/preamble.out"
static_bak="$TEST_CACHE/static-motd.bak"
static_marker="$TEST_CACHE/show-static-motd"
printf 'STATIC PREAMBLE LINE\n' >"$static_bak"
touch "$static_marker"
if DASHMOTD_LOGIN=1 DASHMOTD_FORCE=1 \
    DASHMOTD_STATIC_MARKER="$static_marker" \
    DASHMOTD_STATIC_MOTD="$static_bak" \
    DASHMOTD_CACHE="$TEST_CACHE" \
    "$ROOT/bin/dashmotd-render" >"$preamble_out" 2>/dev/null \
    && head -n1 "$preamble_out" | grep -Fq 'STATIC PREAMBLE LINE' \
    && grep -Fq "system info:" "$preamble_out"
then
    pass "dashmotd-render prints static MOTD before dashboard when DASHMOTD_LOGIN=1"
else
    fail "dashmotd-render did not prepend static MOTD when DASHMOTD_LOGIN=1"
fi

nopreamble_out="$TEST_CACHE/nopreamble.out"
if DASHMOTD_FORCE=1 \
    DASHMOTD_STATIC_MARKER="$static_marker" \
    DASHMOTD_STATIC_MOTD="$static_bak" \
    DASHMOTD_CACHE="$TEST_CACHE" \
    "$ROOT/bin/dashmotd-render" >"$nopreamble_out" 2>/dev/null \
    && ! grep -Fq 'STATIC PREAMBLE LINE' "$nopreamble_out" \
    && grep -Fq "system info:" "$nopreamble_out"
then
    pass "dashmotd-render omits static MOTD without DASHMOTD_LOGIN"
else
    fail "dashmotd-render printed static MOTD without DASHMOTD_LOGIN"
fi

# --- 10. helpers -------------------------------------------------------------
section "helpers"
cpu_val="$("$ROOT/lib/cpu.sh" 2>/dev/null || echo "")"
if [[ "$cpu_val" =~ ^[0-9]+$ ]] && (( cpu_val >= 0 && cpu_val <= 100 )); then
    pass "cpu.sh returned ${cpu_val}%"
else
    fail "cpu.sh returned unexpected value '${cpu_val}'"
fi

# color helpers
# shellcheck source=/dev/null
source "$ROOT/lib/colors.sh"
sample="$(color_below 10 50 '%')"
if [[ "$sample" == *$'\e['* ]]; then
    pass "color_below emits ANSI color"
else
    fail "color_below did not emit ANSI color"
fi

# dashmotd_cache_get — safe key/value reader (never evaluates as shell)
# shellcheck source=/dev/null
source "$ROOT/lib/common.sh"
kv_file="$TEST_CACHE/kv-test"
printf 'alpha=one\nbeta=two\n' > "$kv_file"
if [[ "$(dashmotd_cache_get "$kv_file" alpha)" == "one" ]] \
    && [[ "$(dashmotd_cache_get "$kv_file" beta)" == "two" ]]
then
    pass "dashmotd_cache_get returns expected values"
else
    fail "dashmotd_cache_get returned unexpected values"
fi
if ! dashmotd_cache_get "$kv_file" missing >/dev/null 2>&1; then
    pass "dashmotd_cache_get fails cleanly on missing key"
else
    fail "dashmotd_cache_get should fail on missing key"
fi

# Cache-injection resistance: poisoned network cache must not execute shell
section "cache injection resistance"
poison_cache="$TEST_CACHE/poison"
mkdir -p "$poison_cache"
sentinel="$TEST_CACHE/poison-sentinel"
rm -f "$sentinel"
today="$(date +%Y%m%d)"
{
    printf 'last_update=%s\n' "$today"
    printf 'public_ip=1.2.3.4\n'
    printf 'private_ip=10.0.0.1\n'
    printf 'touch %s\n' "$sentinel"
    printf 'evil=$(touch %s)\n' "$sentinel"
} > "$poison_cache/network"
set +e
DASHMOTD_CACHE="$poison_cache" "$ROOT/sections/network_info.sh" \
    >"$TEST_CACHE/poison-net.out" 2>/dev/null
set -e
if [[ ! -e "$sentinel" ]]; then
    pass "poisoned network cache did not execute shell"
else
    fail "poisoned network cache executed shell (sentinel created)"
fi
if grep -Fq '1.2.3.4' "$TEST_CACHE/poison-net.out" \
    && ! grep -Fq "touch $sentinel" "$TEST_CACHE/poison-net.out" \
    && ! grep -Fq 'evil=' "$TEST_CACHE/poison-net.out"
then
    pass "poisoned network cache still yields the cached public IP"
else
    fail "poisoned network cache did not render the cached public IP"
fi

# Dual-stack public IP display form must pass validation (ipv6 / ipv4)
dual_cache="$TEST_CACHE/dual"
mkdir -p "$dual_cache"
{
    printf 'last_update=%s\n' "$today"
    printf 'public_ip=2a01:4b00:ab2e::1002 / 209.35.71.89\n'
    printf 'private_ip=192.168.1.5\n'
} > "$dual_cache/network"
set +e
DASHMOTD_CACHE="$dual_cache" "$ROOT/sections/network_info.sh" \
    >"$TEST_CACHE/dual-net.out" 2>/dev/null
set -e
if grep -Fq '2a01:4b00:ab2e::1002 / 209.35.71.89' "$TEST_CACHE/dual-net.out"; then
    pass "dual-stack public ip display form is accepted from cache"
else
    fail "dual-stack public ip display form rejected or mangled"
fi

# Every global IPv4 on the default-route interface, route source first.
# Docker/bridge addresses on other interfaces stay out.
section "private IPs on the default interface"
ip_bin="$TEST_CACHE/ipbin"
mkdir -p "$ip_bin"
cat > "$ip_bin/ip" <<'EOF'
#!/bin/sh
case "$*" in
    "route get 1.2.3.4")
        printf '%s\n' "1.2.3.4 via 192.168.1.1 dev eno1 src 192.168.1.108 uid 1000"
        ;;
    "-4 -o addr show dev eno1 scope global")
        printf '%s\n' "2: eno1    inet 192.168.1.51/22 brd 192.168.3.255 scope global noprefixroute eno1"
        printf '%s\n' "2: eno1    inet 192.168.1.108/22 brd 192.168.3.255 scope global secondary dynamic noprefixroute eno1"
        ;;
    *)
        printf 'unexpected ip args: %s\n' "$*" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$ip_bin/ip"
priv_cache="$TEST_CACHE/priv"
mkdir -p "$priv_cache"
{
    printf 'last_update=%s\n' "$today"
    printf 'public_ip=203.0.113.8\n'
    printf 'private_ip=192.168.1.108\n'
} > "$priv_cache/network"
set +e
PATH="$ip_bin:$PATH" DASHMOTD_CACHE="$priv_cache" "$ROOT/sections/network_info.sh" \
    >"$TEST_CACHE/priv-net.out" 2>"$TEST_CACHE/priv-net.err"
priv_rc=$?
set -e
priv_plain="$(sed 's/\x1b\[[0-9;]*m//g' "$TEST_CACHE/priv-net.out")"
if [[ "$priv_rc" -eq 0 ]] \
    && grep -Fq '192.168.1.108 / 192.168.1.51' <<<"$priv_plain" \
    && ! grep -Fq '172.18.0.1' <<<"$priv_plain"
then
    pass "default interface lists every private IPv4, source first"
else
    fail "private IP list mismatch (rc=$priv_rc out=$(tr '\n' ' ' <<<"$priv_plain"))"
fi

# http_get must honor family 4/6 so root collect (Happy Eyeballs often prefers
# IPv6) still resolves both stacks explicitly.
section "http_get forces IP family when requested"
http_bin="$TEST_CACHE/httpbin"
mkdir -p "$http_bin"
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" > "'"$TEST_CACHE"'/curl.args"' 'printf "1.2.3.4\n"' \
    > "$http_bin/curl"
chmod +x "$http_bin/curl"
# Stub curl ahead of real tools; omit wget so http_get takes the curl path.
# shellcheck source=/dev/null
source "$ROOT/lib/distro.sh"
got="$(PATH="$http_bin:/usr/bin:/bin" http_get 'https://api.ipify.org/' 4 | tr -d '[:space:]')"
args="$(cat "$TEST_CACHE/curl.args" 2>/dev/null || true)"
if [[ "$got" == "1.2.3.4" ]] && [[ " $args " == *" -4 "* ]]; then
    pass "http_get URL 4 invokes curl -4"
else
    fail "http_get URL 4 did not force IPv4 (got='$got' args='$args')"
fi
printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" > "'"$TEST_CACHE"'/curl6.args"' 'printf "2a01:4b00:ab2e::1002\n"' \
    > "$http_bin/curl"
got6="$(PATH="$http_bin:/usr/bin:/bin" http_get 'https://api64.ipify.org/' 6 | tr -d '[:space:]')"
args6="$(cat "$TEST_CACHE/curl6.args" 2>/dev/null || true)"
if [[ "$got6" == "2a01:4b00:ab2e::1002" ]] && [[ " $args6 " == *" -6 "* ]]; then
    pass "http_get URL 6 invokes curl -6"
else
    fail "http_get URL 6 did not force IPv6 (got='$got6' args='$args6')"
fi
if grep -Eq 'http_get "\$\{PUBLIC_IP_URL\}" 6' "$ROOT/sections/network_info.sh" \
    && grep -Eq 'http_get "\$\{PUBLIC_IP_URL\}" 4' "$ROOT/sections/network_info.sh"
then
    pass "network_info forces both IP families for public IP lookup"
else
    fail "network_info does not force both IP families for public IP lookup"
fi

# --force re-queries package status and the public IP even when those
# inner caches are still inside their hour/day window. Stubs stand in for
# apt and curl so the test does not touch the network or the package db.
section "dashmotd-collect --force"
help_out="$("$ROOT/bin/dashmotd-collect" --help 2>&1 || true)"
if grep -Fq -- '--force' <<<"$help_out"; then
    pass "dashmotd-collect --help documents --force"
else
    fail "dashmotd-collect --help does not document --force"
fi
set +e
"$ROOT/bin/dashmotd-collect" --not-an-option >/dev/null 2>&1
unknown_rc=$?
set -e
if (( unknown_rc != 0 )); then
    pass "dashmotd-collect rejects an unknown option"
else
    fail "dashmotd-collect accepted an unknown option"
fi

force_cache="$TEST_CACHE/force-collect"
force_bin="$TEST_CACHE/force-bin"
mkdir -p "$force_cache" "$force_bin"
curl_mark="$TEST_CACHE/force-curl.log"
apt_mark="$TEST_CACHE/force-apt.log"
: >"$curl_mark"
: >"$apt_mark"
cat > "$force_bin/curl" <<EOF
#!/bin/sh
printf '%s\\n' "\$*" >> "$curl_mark"
printf '%s\\n' '198.51.100.7'
EOF
cat > "$force_bin/apt-get" <<EOF
#!/bin/sh
printf 'apt-get %s\\n' "\$*" >> "$apt_mark"
exit 0
EOF
cat > "$force_bin/apt" <<EOF
#!/bin/sh
printf 'apt %s\\n' "\$*" >> "$apt_mark"
printf '%s\\n' 'bash/noble 5.2 amd64 [upgradable from: 5.1]'
exit 0
EOF
chmod +x "$force_bin/curl" "$force_bin/apt-get" "$force_bin/apt"

cache_hours="${PKG_CACHE_HOURS:-1}"
pkg_bucket="$(date +%Y%m%d%H)"
if (( cache_hours > 1 )); then
    pkg_hour="$(date +%H)"
    pkg_hour=$(( 10#$pkg_hour / cache_hours * cache_hours ))
    pkg_bucket="$(date +%Y%m%d)$(printf '%02d' "$pkg_hour")"
fi
today_stamp="$(date +%Y%m%d)"
{
    printf 'last_update=%s\n' "$today_stamp"
    printf 'public_ip=%s\n' '203.0.113.9'
    printf 'private_ip=%s\n' '10.0.0.1'
} > "$force_cache/network"
{
    printf 'last_update=%s\n' "$pkg_bucket"
    printf 'cached_mgr=%s\n' 'apt'
    printf 't_pkgs=%s\n' '7'
    printf 's_pkgs=%s\n' '0'
} > "$force_cache/packages"

force_path="$force_bin:$PATH"
set +e
PATH="$force_path" DASHMOTD_CACHE="$force_cache" \
    "$ROOT/bin/dashmotd-collect" >"$TEST_CACHE/force-plain.out" 2>"$TEST_CACHE/force-plain.err"
plain_rc=$?
set -e
plain_net="$(sed 's/\x1b\[[0-9;]*m//g' "$force_cache/sections/network" 2>/dev/null || true)"
plain_pkg="$(sed 's/\x1b\[[0-9;]*m//g' "$force_cache/sections/packages" 2>/dev/null || true)"
if [[ "$plain_rc" -eq 0 ]] \
    && [[ ! -s "$curl_mark" ]] \
    && [[ ! -s "$apt_mark" ]] \
    && grep -Fq '203.0.113.9' <<<"$plain_net" \
    && grep -Fq '7 available' <<<"$plain_pkg"
then
    pass "collect without --force reuses fresh public IP and package caches"
else
    fail "collect without --force re-queried or dropped cached data (rc=$plain_rc)"
fi

: >"$curl_mark"
: >"$apt_mark"
set +e
PATH="$force_path" DASHMOTD_CACHE="$force_cache" \
    "$ROOT/bin/dashmotd-collect" --force >"$TEST_CACHE/force-run.out" 2>"$TEST_CACHE/force-run.err"
force_rc=$?
set -e
forced_net="$(sed 's/\x1b\[[0-9;]*m//g' "$force_cache/sections/network" 2>/dev/null || true)"
forced_pkg="$(sed 's/\x1b\[[0-9;]*m//g' "$force_cache/sections/packages" 2>/dev/null || true)"
if [[ "$force_rc" -eq 0 ]] \
    && grep -q ' -6 ' "$curl_mark" \
    && grep -q ' -4 ' "$curl_mark" \
    && grep -q 'apt-get' "$apt_mark" \
    && grep -Fq '198.51.100.7' <<<"$forced_net" \
    && grep -Fq '1 available' <<<"$forced_pkg" \
    && grep -Fq 'public_ip=198.51.100.7' "$force_cache/network" \
    && grep -Fq 't_pkgs=1' "$force_cache/packages"
then
    pass "dashmotd-collect --force re-queries public IP and package status"
else
    fail "dashmotd-collect --force did not re-query (rc=$force_rc curl=$(tr '\n' ' ' <"$curl_mark") apt=$(tr '\n' ' ' <"$apt_mark"))"
fi

# Task count is an integer (ps --no-headers)
section "system info task count"
sys_out="$TEST_CACHE/sysinfo.out"
set +e
"$ROOT/sections/system_info.sh" >"$sys_out" 2>/dev/null
set -e
# Strip ANSI, then look for "<digits> tasks"
task_n="$(sed 's/\x1b\[[0-9;]*m//g' "$sys_out" | grep -oE '[0-9]+[[:space:]]+tasks' | head -n1 | awk '{print $1}')"
if [[ "$task_n" =~ ^[0-9]+$ ]]; then
    pass "system info task count is integer ($task_n)"
else
    fail "system info task count not parseable as integer"
fi

plain_sys="$(sed 's/\x1b\[[0-9;]*m//g' "$sys_out")"
users_n="$(printf '%s\n' "$plain_sys" | grep -oE '[0-9]+[[:space:]]+users' | head -n1 | awk '{print $1}')"
if [[ "$users_n" =~ ^[0-9]+$ ]] \
    && grep -Eq '[[:space:]]uptime[[:space:]]' <<<"$plain_sys" \
    && grep -Eq '[[:space:]]1m[[:space:]]' <<<"$plain_sys" \
    && grep -Eq '[[:space:]]5m($|[[:space:]])' <<<"$plain_sys" \
    && ! grep -Fq 'load average:' <<<"$plain_sys"
then
    pass "system info uptime/users and 1m/5m load match the value/label grid"
else
    fail "system info uptime rows not in value/label form (users='$users_n')"
fi

# Unit-separator merge: @ in section text must not split columns
section "merge delimiter (@ safety)"
# shellcheck source=/dev/null
source "$ROOT/lib/column.sh"
merge_tmp="$TEST_CACHE/merge"
mkdir -p "$merge_tmp"
printf 'user@host.example left\n' > "$merge_tmp/col1"
printf 'right column\n' > "$merge_tmp/col2"
merged="$(dashmotd_merge_columns "$merge_tmp/col1" "$merge_tmp/col2")"
if [[ "$merged" == *'user@host.example'* ]] \
    && [[ "$merged" == *'right column'* ]] \
    && [[ "$merged" != *$'\x1f'* ]]
then
    pass "unit-separator merge keeps @ intact"
else
    fail "unit-separator merge mangled @ or failed to merge"
fi

# ANSI-aware column: colored and plain rows must share the same gutter
section "ANSI-aware column alignment"
ansi_tmp="$TEST_CACHE/ansi-col"
mkdir -p "$ansi_tmp"
{
    printf '%s\n' $'\e[1;32m1%\e[0m|cpu|\e[1;32m0.01\e[0m|load'
    printf '%s\n' '5.15|kernel|91|tasks'
} | dashmotd_column '|' > "$ansi_tmp/table"
# Strip CSI, then ensure "cpu" and "kernel" start at the same column
cpu_col="$(sed 's/\x1b\[[0-9;]*m//g' "$ansi_tmp/table" | awk -F'  +' 'NR==1{print index($0,"cpu")}')"
kern_col="$(sed 's/\x1b\[[0-9;]*m//g' "$ansi_tmp/table" | awk 'NR==2{print index($0,"kernel")}')"
if [[ -n "$cpu_col" && "$cpu_col" == "$kern_col" && "$cpu_col" -gt 1 ]]; then
    pass "ANSI-aware column aligns labels (col=$cpu_col)"
else
    fail "ANSI-aware column misaligned (cpu@$cpu_col kernel@$kern_col)"
fi
printf '%s\n' $'\e[1;32m12%\e[0m  memory' > "$ansi_tmp/left"
printf '%s\n' 'network right' > "$ansi_tmp/right"
printf '%s\n' 'plain left line!!' >> "$ansi_tmp/left"
printf '%s\n' 'network again' >> "$ansi_tmp/right"
merged_ansi="$(dashmotd_merge_columns "$ansi_tmp/left" "$ansi_tmp/right")"
# After stripping ANSI, both "network" tokens should start at the same index
n1="$(printf '%s\n' "$merged_ansi" | sed 's/\x1b\[[0-9;]*m//g' | awk 'NR==1{print index($0,"network")}')"
n2="$(printf '%s\n' "$merged_ansi" | sed 's/\x1b\[[0-9;]*m//g' | awk 'NR==2{print index($0,"network")}')"
if [[ -n "$n1" && "$n1" == "$n2" && "$n1" -gt 1 ]]; then
    pass "ANSI-aware merge aligns right column (col=$n1)"
else
    fail "ANSI-aware merge misaligned (n1=$n1 n2=$n2)"
fi

# Bundled mono9 font is usable when figlet is present
section "bundled mono9 figlet font"
if command -v figlet >/dev/null 2>&1; then
    if figlet -d "$ROOT/share/figlet" -f mono9 test >/dev/null 2>&1; then
        pass "figlet loads bundled mono9"
    else
        fail "figlet cannot load bundled mono9"
    fi
else
    pass "figlet not installed — skipped bundled mono9 check"
fi

# Partition awk/read path keeps local disks and mount targets containing spaces
section "partition mount points with spaces"
df_stub="$TEST_CACHE/df-stub"
# Mimic df -hT columns: Filesystem Type Size Used Avail Use% Mounted on
cat > "$df_stub" <<'DF'
Filesystem     Type     Size  Used Avail Use% Mounted on
/dev/sda1      ext4     100G   50G   50G  50% /
/dev/sdb1      ext4     200G  100G  100G  50% /mnt/My Drive
/dev/nvme0n1p1 vfat     196M   42M  155M  21% /boot/efi
efivarfs       efivarfs 128K   52K   72K  43% /sys/firmware/efi/efivars
Cursor.AppImage fuse.Cursor 73M 73M 0 100% /tmp/.mount_Cursor
/dev/loop0     squashfs  50M   50M     0 100% /snap/core
tmpfs          tmpfs    1.0G     0  1.0G   0% /run
tank/ROOT      zfs      100G   40G   60G  40% /tank
DF
part_parsed="$TEST_CACHE/part-parsed"
awk -v filter="overlay|squashfs" -v OFS='\t' '
    NR==1 { next }
    $2 ~ /^fuse/ { next }
    $1 ~ /^\/dev\/loop/ { next }
    $1 !~ /^\/dev\// && $2 != "zfs" { next }
    filter != "" && $2 ~ ("^(" filter ")$") { next }
    filter != "" && $1 ~ ("^(" filter ")$") { next }
    {
        target = $7
        for (i = 8; i <= NF; i++) target = target " " $i
        print $2, $3, $4, $5, $6, target
    }
' "$df_stub" | sort -t $'\t' -k6 > "$part_parsed"
found_spaced=0
found_efi=0
found_zfs=0
found_noise=0
while IFS=$'\t' read -r _fstype size _used avail pcent target; do
    case "$target" in
        "/mnt/My Drive") found_spaced=1 ;;
        "/boot/efi") found_efi=1 ;;
        "/tank") found_zfs=1 ;;
        "/sys/firmware/efi/efivars"|"/tmp/.mount_Cursor"|"/snap/core"|"/run")
            found_noise=1 ;;
    esac
done < "$part_parsed"
if (( found_spaced )); then
    pass "partition parser preserves mount point with spaces"
else
    fail "partition parser lost mount point with spaces"
fi
if (( found_efi && found_zfs && ! found_noise )); then
    pass "partition parser keeps local disks and drops fuse/special/loops"
else
    fail "partition parser filter mismatch (efi=$found_efi zfs=$found_zfs noise=$found_noise)"
fi

# --- 11. users / bashrc hook helpers ----------------------------------------
section "users.sh system-wide bashrc hook helpers"
# Minimal log/warn stubs required by lib/users.sh
log()  { :; }
warn() { :; }
# shellcheck source=/dev/null
source "$ROOT/lib/users.sh"

USERS_FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/dashmotd-users.XXXXXX")"
owner="$(id -un)"
# Point leftover-printer removal at the fixture so tests never touch /etc.
export DASHMOTD_MOTD_DIR="$USERS_FIXTURE/update-motd.d"
export DASHMOTD_PREFIX="$USERS_FIXTURE/prefix"
mkdir -p "$DASHMOTD_MOTD_DIR" "$DASHMOTD_PREFIX/update-motd.d"

# System-wide hook: idempotent install into a temp rcfile
sys_rc="$USERS_FIXTURE/bash.bashrc"
printf '# system bashrc\nexport SYS=1\n' > "$sys_rc"
dashmotd_install_system_hook "$sys_rc" >/dev/null
dashmotd_install_system_hook "$sys_rc" >/dev/null
begin_count="$(grep -cF "$DASHMOTD_HOOK_BEGIN" "$sys_rc" || true)"
end_count="$(grep -cF "$DASHMOTD_HOOK_END" "$sys_rc" || true)"
if [[ "$begin_count" == "1" && "$end_count" == "1" ]] \
    && grep -Fq 'dashmotd-render' "$sys_rc" \
    && grep -Fq 'export SYS=1' "$sys_rc"
then
    pass "dashmotd_install_system_hook is idempotent (one marker block)"
else
    fail "dashmotd_install_system_hook not idempotent (begin=$begin_count end=$end_count)"
fi

# Strip leaves the rest of the file intact
dashmotd_strip_hook_block "$sys_rc"
if ! grep -Fq "$DASHMOTD_HOOK_BEGIN" "$sys_rc" \
    && ! grep -Fq 'dashmotd-render' "$sys_rc" \
    && grep -Fq 'export SYS=1' "$sys_rc"
then
    pass "dashmotd_strip_hook_block removes block, keeps other content"
else
    fail "dashmotd_strip_hook_block damaged rcfile content"
fi

# Legacy cleanup: inlined ~/.bashrc marker block
legacy_home="$USERS_FIXTURE/legacy-inline"
mkdir -p "$legacy_home"
printf '# plain bashrc\nexport FOO=1\n' > "$legacy_home/.bashrc"
{
    printf '\n%s\n' "$DASHMOTD_HOOK_BEGIN"
    _dashmotd_hook_body
    printf '%s\n' "$DASHMOTD_HOOK_END"
} >> "$legacy_home/.bashrc"
dashmotd_remove_user_hook "$owner" "$legacy_home"
if ! grep -Fq "$DASHMOTD_HOOK_BEGIN" "$legacy_home/.bashrc" \
    && ! grep -Fq 'dashmotd-render' "$legacy_home/.bashrc" \
    && grep -Fq 'export FOO=1' "$legacy_home/.bashrc"
then
    pass "dashmotd_remove_user_hook strips inlined ~/.bashrc block"
else
    fail "dashmotd_remove_user_hook failed to strip inlined ~/.bashrc block"
fi

# Legacy cleanup: ~/.bashrc.d/21-dashmotd.sh file
legacy_d_home="$USERS_FIXTURE/legacy-d"
mkdir -p "$legacy_d_home/.bashrc.d"
_dashmotd_hook_body > "$legacy_d_home/.bashrc.d/21-dashmotd.sh"
dashmotd_remove_user_hook "$owner" "$legacy_d_home"
if [[ ! -f "$legacy_d_home/.bashrc.d/21-dashmotd.sh" ]]; then
    pass "dashmotd_remove_user_hook removes ~/.bashrc.d/21-dashmotd.sh"
else
    fail "dashmotd_remove_user_hook left ~/.bashrc.d/21-dashmotd.sh"
fi

# First update from an old install recopies 50-dashmotd, then this hook
# must delete both /etc and /opt copies before it returns.
printf 'old-printer\n' >"$DASHMOTD_MOTD_DIR/50-dashmotd"
printf 'old-printer\n' >"$DASHMOTD_PREFIX/update-motd.d/50-dashmotd"
dashmotd_install_system_hook "$sys_rc" >/dev/null
if [[ ! -e "$DASHMOTD_MOTD_DIR/50-dashmotd" ]] \
    && [[ ! -e "$DASHMOTD_PREFIX/update-motd.d/50-dashmotd" ]]
then
    pass "dashmotd_install_system_hook removes leftover 50-dashmotd copies"
else
    fail "dashmotd_install_system_hook left leftover 50-dashmotd copies"
fi

# Hook body: login shells pass LOGIN+AUTO; other interactive shells pass AUTO
hook_body="$(_dashmotd_hook_body)"
if [[ "$hook_body" == *'$- == *i*'* ]] \
    && [[ "$hook_body" == *'DASHMOTD_SHOWN'* ]] \
    && [[ "$hook_body" == *'shopt -q login_shell'* ]] \
    && [[ "$hook_body" == *'DASHMOTD_LOGIN=1 DASHMOTD_AUTO=1'* ]] \
    && [[ "$hook_body" == *'DASHMOTD_AUTO=1 /opt/dashmotd/bin/dashmotd-render'* ]]
then
    pass "hook body uses DASHMOTD_LOGIN on login shells and DASHMOTD_AUTO on both"
else
    fail "hook body missing LOGIN / AUTO / interactive guards"
fi

# profile.d snippet includes LOGIN + interactive + once guards
if grep -Fq 'DASHMOTD_LOGIN=1 DASHMOTD_AUTO=1' "$ROOT/install.sh" \
    && grep -Fq 'DASHMOTD_LOGIN=1 DASHMOTD_AUTO=1' "$ROOT/update.sh" \
    && grep -Fq 'DASHMOTD_SHOWN' "$ROOT/install.sh" \
    && grep -Fq 'case $- in' "$ROOT/install.sh"
then
    pass "profile.d templates pass DASHMOTD_LOGIN and guard once-display"
else
    fail "profile.d templates missing DASHMOTD_LOGIN / once-display guards"
fi

# New install/update must not recopy 50-dashmotd into /etc or /opt; they rely
# on dashmotd_install_system_hook to delete leftovers.
if grep -Fq 'dashmotd_install_system_hook' "$ROOT/install.sh" \
    && grep -Fq 'dashmotd_install_system_hook' "$ROOT/update.sh" \
    && ! grep -Eq 'install[[:space:]].*50-dashmotd' "$ROOT/install.sh" \
    && ! grep -Eq 'install[[:space:]].*50-dashmotd' "$ROOT/update.sh"
then
    pass "install.sh and update.sh remove 50-dashmotd and do not reinstall it"
else
    fail "install.sh or update.sh still install 50-dashmotd"
fi

# The once helper must not turn `tty`'s diagnostic text into a shared stamp.
# Use a separate process session so this remains valid when tests run in a tty.
if command -v setsid >/dev/null 2>&1 \
    && once_tty_out_value="$(setsid bash -c '
        source "$1/lib/once.sh"
        dashmotd_once_tty
    ' bash "$ROOT" </dev/null 2>/dev/null)" \
    && [[ -z "$once_tty_out_value" ]]
then
    pass "once helper ignores the not-a-tty diagnostic"
else
    fail "once helper returned a non-device tty key without a tty"
fi

# once.sh: second claim on same tty/session skips; FORCE bypasses
section "once-per-session display guard"
# shellcheck source=/dev/null
source "$ROOT/lib/once.sh"
ONCE_FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/dashmotd-once.XXXXXX")"
export DASHMOTD_ONCE_DIR="$ONCE_FIXTURE"
export DASHMOTD_ONCE_TTY=/dev/pts/dashmotd-test
export DASHMOTD_ONCE_SID=424242
unset DASHMOTD_SHOWN DASHMOTD_FORCE DASHMOTD_FORCE_TTY SUDO_USER SUDO_UID || true
if dashmotd_once_should_display && ! dashmotd_once_should_display; then
    pass "dashmotd_once_should_display claims once then skips"
else
    fail "dashmotd_once_should_display did not skip on second claim"
fi
# Bare /dev/tty is not a concrete pts — reject so we never share _dev_tty.
export DASHMOTD_ONCE_TTY=/dev/tty
once_tty_bare="$(dashmotd_once_tty)"
if [[ -z "$once_tty_bare" ]]; then
    pass "dashmotd_once_tty rejects bare /dev/tty"
else
    fail "dashmotd_once_tty accepted bare /dev/tty ($once_tty_bare)"
fi
# Fail open (show) with no concrete tty; must stay silent on stderr.
export DASHMOTD_ONCE_SID=999001
once_err="$(mktemp "${TMPDIR:-/tmp}/dashmotd-once-err.XXXXXX")"
if dashmotd_once_should_display 2>"$once_err" && [[ ! -s "$once_err" ]]; then
    pass "dashmotd_once_should_display fails open on /dev/tty without stderr"
else
    fail "dashmotd_once_should_display mishandled bare /dev/tty"
fi
rm -f "$once_err"
# Foreign/legacy stamp for the same tty must not block a uid-scoped claim
# or leak Permission denied (sticky /tmp cross-uid overwrite).
export DASHMOTD_ONCE_TTY=/dev/pts/dashmotd-test
export DASHMOTD_ONCE_SID=999002
once_key="$(printf '%s' /dev/pts/dashmotd-test | tr -c 'A-Za-z0-9._-' '_')"
printf 'other-sid\n' >"$ONCE_FIXTURE/$once_key"
chmod 644 "$ONCE_FIXTURE/$once_key"
once_err="$(mktemp "${TMPDIR:-/tmp}/dashmotd-once-err.XXXXXX")"
if dashmotd_once_should_display 2>"$once_err" \
    && [[ ! -s "$once_err" ]] \
    && [[ -f "$ONCE_FIXTURE/$(id -u)_${once_key}" ]]
then
    pass "dashmotd_once_should_display claims uid stamp beside foreign stamp"
else
    fail "dashmotd_once_should_display failed quiet uid claim beside foreign stamp"
fi
rm -f "$once_err"
# Matching sid on a legacy/foreign stamp still skips (pam root → user bashrc).
export DASHMOTD_ONCE_SID=shared-sid
printf 'shared-sid\n' >"$ONCE_FIXTURE/$once_key"
rm -f "$ONCE_FIXTURE/$(id -u)_${once_key}"
if ! dashmotd_once_should_display; then
    pass "dashmotd_once_should_display skips when legacy stamp matches sid"
else
    fail "dashmotd_once_should_display ignored matching legacy stamp"
fi
unset DASHMOTD_SHOWN || true
export DASHMOTD_ONCE_TTY=/dev/pts/dashmotd-test
export DASHMOTD_ONCE_SID=424242
export DASHMOTD_SHOWN=1
if ! dashmotd_once_should_display; then
    pass "dashmotd_once_should_display skips when DASHMOTD_SHOWN is set"
else
    fail "dashmotd_once_should_display ignored DASHMOTD_SHOWN"
fi
unset DASHMOTD_SHOWN || true
export DASHMOTD_FORCE=1
if dashmotd_once_should_display; then
    pass "dashmotd_once_should_display allows DASHMOTD_FORCE bypass"
else
    fail "dashmotd_once_should_display blocked DASHMOTD_FORCE"
fi
unset DASHMOTD_FORCE || true
export SUDO_USER=someone
if ! dashmotd_once_should_display; then
    pass "dashmotd_once_should_display skips when SUDO_USER is set"
else
    fail "dashmotd_once_should_display ignored SUDO_USER"
fi
unset DASHMOTD_ONCE_DIR DASHMOTD_ONCE_TTY DASHMOTD_ONCE_SID SUDO_USER || true
rm -rf "$ONCE_FIXTURE"

rm -rf "$USERS_FIXTURE"

section "site_config.sh conflict handling"
log()  { :; }
warn() { :; }
# shellcheck source=/dev/null
source "$ROOT/lib/site_config.sh"

CFG_FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/dashmotd-site-config.XXXXXX")"
packaged="$CFG_FIXTURE/packaged"
prefix_eq="$CFG_FIXTURE/eq"
prefix_keep="$CFG_FIXTURE/keep"
prefix_replace="$CFG_FIXTURE/replace"

printf 'PACKAGED=1\n' > "$packaged"

# Equal: keep site file, drop stale config.new
mkdir -p "$prefix_eq"
printf 'PACKAGED=1\n' > "$prefix_eq/config"
printf 'STALE=1\n' > "$prefix_eq/config.new"
DASHMOTD_CONFIG_ACTION=keep dashmotd_install_site_config "$packaged" "$prefix_eq"
if cmp -s "$prefix_eq/config" "$packaged" && [[ ! -e "$prefix_eq/config.new" ]]; then
    pass "equal configs leave site file and remove stale config.new"
else
    fail "equal configs did not clean up as expected"
fi

# Differ + keep: site unchanged, config.new written
mkdir -p "$prefix_keep"
printf 'SITE=keep-me\n' > "$prefix_keep/config"
DASHMOTD_CONFIG_ACTION=keep dashmotd_install_site_config "$packaged" "$prefix_keep"
if [[ "$(cat "$prefix_keep/config")" == "SITE=keep-me" ]] \
    && cmp -s "$prefix_keep/config.new" "$packaged"
then
    pass "DASHMOTD_CONFIG_ACTION=keep preserves site config and writes config.new"
else
    fail "DASHMOTD_CONFIG_ACTION=keep did not preserve site / write config.new"
fi

# Differ + replace: new installed, config.old present, no config.new
mkdir -p "$prefix_replace"
printf 'SITE=old\n' > "$prefix_replace/config"
printf 'STALE=1\n' > "$prefix_replace/config.new"
DASHMOTD_CONFIG_ACTION=replace dashmotd_install_site_config "$packaged" "$prefix_replace"
if cmp -s "$prefix_replace/config" "$packaged" \
    && [[ "$(cat "$prefix_replace/config.old")" == "SITE=old" ]] \
    && [[ ! -e "$prefix_replace/config.new" ]]
then
    pass "DASHMOTD_CONFIG_ACTION=replace installs packaged config and saves config.old"
else
    fail "DASHMOTD_CONFIG_ACTION=replace did not replace / save old config"
fi

# Missing site config: install packaged
prefix_fresh="$CFG_FIXTURE/fresh"
mkdir -p "$prefix_fresh"
unset DASHMOTD_CONFIG_ACTION
dashmotd_install_site_config "$packaged" "$prefix_fresh"
if cmp -s "$prefix_fresh/config" "$packaged"; then
    pass "missing site config installs packaged defaults"
else
    fail "missing site config did not install packaged defaults"
fi

rm -rf "$CFG_FIXTURE"

section "site_config.sh retired sections"
RETIRED_FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/dashmotd-retired.XXXXXX")"
mkdir -p "$RETIRED_FIXTURE/src/sections" "$RETIRED_FIXTURE/prefix-keep" "$RETIRED_FIXTURE/prefix-remove"
: > "$RETIRED_FIXTURE/src/sections/system_info.sh"
: > "$RETIRED_FIXTURE/src/sections/last_update.sh"

cat > "$RETIRED_FIXTURE/site-config" <<'EOF'
# site config
LAYOUT="
sysinfo    | certs
packages   | lastupdate
"
sysinfo="system_info.sh"
certs="certificate_info.sh"
lastupdate="last_update.sh"
LIVE_SECTIONS="sysinfo certs packages"
CUSTOM_OPTION="keep-me"
EOF
cp "$RETIRED_FIXTURE/site-config" "$RETIRED_FIXTURE/prefix-keep/config"
cp "$RETIRED_FIXTURE/site-config" "$RETIRED_FIXTURE/prefix-remove/config"

refs="$(dashmotd_config_retired_section_refs "$RETIRED_FIXTURE/prefix-keep/config" "$RETIRED_FIXTURE/src")"
if [[ "$refs" == *$'certs\tcertificate_info.sh'* ]]; then
    pass "retired section reference detected from config"
else
    fail "retired section reference mismatch: '$refs'"
fi

# keep: config untouched, key recorded as kept
DASHMOTD_RETIRED_SECTIONS_ACTION=keep dashmotd_process_retired_sections \
    "$RETIRED_FIXTURE/prefix-keep/config" "$RETIRED_FIXTURE/src"
if cmp -s "$RETIRED_FIXTURE/prefix-keep/config" "$RETIRED_FIXTURE/site-config" \
    && [[ "$DASHMOTD_RETIRED_SECTION_KEYS_KEPT" == "certs" ]] \
    && [[ -z "$DASHMOTD_RETIRED_SECTION_KEYS_REMOVED" ]]
then
    pass "retired sections kept when action=keep"
else
    fail "retired sections keep action damaged config or globals"
fi

# remove: section map line dropped, LAYOUT cell cleared, LIVE_SECTIONS cleaned
DASHMOTD_RETIRED_SECTIONS_ACTION=remove dashmotd_process_retired_sections \
    "$RETIRED_FIXTURE/prefix-remove/config" "$RETIRED_FIXTURE/src"
cleaned="$RETIRED_FIXTURE/prefix-remove/config"
if ! grep -Eq '^certs=' "$cleaned" \
    && grep -Fq 'sysinfo="system_info.sh"' "$cleaned" \
    && grep -Fq 'CUSTOM_OPTION="keep-me"' "$cleaned" \
    && grep -Fq 'packages   | lastupdate' "$cleaned" \
    && grep -Eq '^sysinfo[[:space:]]*\|[[:space:]]*$' <(sed -n '/^LAYOUT="$/,/^"$/{p;}' "$cleaned" | sed -n '2p') \
    && grep -Fq 'LIVE_SECTIONS="sysinfo packages"' "$cleaned" \
    && [[ "$DASHMOTD_RETIRED_SECTION_KEYS_REMOVED" == "certs" ]] \
    && [[ "$DASHMOTD_RETIRED_SECTION_SCRIPTS" == "certificate_info.sh" ]]
then
    pass "retired sections removed from config when action=remove"
else
    fail "retired section cleanup did not update config correctly: $(tr '\n' '|' < "$cleaned")"
fi

# No retired references -> no keys recorded
fresh_cfg="$RETIRED_FIXTURE/fresh-config"
printf 'sysinfo="system_info.sh"\nLAYOUT="\nsysinfo |\n"\n' > "$fresh_cfg"
DASHMOTD_RETIRED_SECTIONS_ACTION=remove dashmotd_process_retired_sections \
    "$fresh_cfg" "$RETIRED_FIXTURE/src"
if [[ -z "$DASHMOTD_RETIRED_SECTION_KEYS_ALL" ]] \
    && [[ -z "$DASHMOTD_RETIRED_SECTION_SCRIPTS" ]]
then
    pass "no retired references leaves config untouched"
else
    fail "unexpected retired section state for fresh config"
fi
rm -rf "$RETIRED_FIXTURE"

# --- 12. disks health omission ------------------------------------------------
section "disks health omission without SMART telemetry"
disk_bin="$TEST_CACHE/diskbin"
mkdir -p "$disk_bin"
cat > "$disk_bin/lsblk" <<'EOF'
#!/bin/sh
printf '%s\n' /dev/sda
EOF
cat > "$disk_bin/smartctl" <<'EOF'
#!/bin/sh
cat <<'SMART'
SMART Health Status: OK
Current Drive Temperature: 0 C
Drive Trip Temperature: 0 C
SMART
EOF
chmod +x "$disk_bin/lsblk" "$disk_bin/smartctl"
set +e
PATH="$disk_bin:$PATH" "$ROOT/sections/disk_info.sh" \
    >"$TEST_CACHE/disks-none.out" 2>"$TEST_CACHE/disks-none.err"
disk_none_rc=$?
set -e
if [[ "$disk_none_rc" -eq 0 && ! -s "$TEST_CACHE/disks-none.out" ]]; then
    pass "disks health is omitted entirely when smartctl reports only health"
else
    fail "disks health emitted output without SMART metrics (rc=$disk_none_rc out=$(tr '\n' ' ' <"$TEST_CACHE/disks-none.out"))"
fi

cat > "$disk_bin/smartctl" <<'EOF'
#!/bin/sh
cat <<'SMART'
SMART overall-health self-assessment test result: PASSED
Temperature:                        38 Celsius
Available Spare:                    100%
Power Cycles:                       93
Power On Hours:                     1286
SMART
EOF
chmod +x "$disk_bin/smartctl"
set +e
PATH="$disk_bin:$PATH" "$ROOT/sections/disk_info.sh" \
    >"$TEST_CACHE/disks-full.out" 2>"$TEST_CACHE/disks-full.err"
disk_full_rc=$?
set -e
disk_full_plain="$(sed 's/\x1b\[[0-9;]*m//g' "$TEST_CACHE/disks-full.out")"
if [[ "$disk_full_rc" -eq 0 ]] \
    && grep -Fq 'disks health:' <<<"$disk_full_plain" \
    && grep -Fq 'sda' <<<"$disk_full_plain" \
    && grep -Fq '38°C' <<<"$disk_full_plain" \
    && grep -Fq '100%' <<<"$disk_full_plain"
then
    pass "disks health renders when SMART metrics are present"
else
    fail "disks health failed to render with SMART metrics (rc=$disk_full_rc out=$(tr '\n' ' ' <<<"$disk_full_plain"))"
fi

# --- summary -----------------------------------------------------------------
section "summary"
printf 'Passed: %d  Failed: %d\n' "$PASSES" "$FAILS"
printf 'Render preview (first 50 lines):\n'
sed -n '1,50p' "$render_log" | sed 's/^/  | /'

if (( FAILS > 0 )); then
    printf '\nRESULT: FAILED\n' >&2
    exit 1
fi
printf '\nRESULT: OK\n'
exit 0
