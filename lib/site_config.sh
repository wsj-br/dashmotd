# dashmotd site-config installer — sourced by install.sh and update.sh.
#
# Apt/dpkg-style conflict handling when the packaged config differs from the
# site file at $PREFIX/config.
#
# Environment:
#   DASHMOTD_CONFIG_ACTION=keep|replace  force choice without prompting
#   DASHMOTD_RETIRED_SECTIONS_ACTION=keep|remove
#       force handling of config references to removed section scripts
#
# Copyright (c) 2026 Waldemar Scudeller Junior.  Licensed under MIT License

# Prompt on /dev/tty; prints "keep" or "replace" on stdout.
dashmotd_prompt_config_action() {
    local dest="$1" src="$2"
    local reply normalized

    while true; do
        {
            printf "Configuration file '%s' has been modified.\n" "$dest"
            printf 'What do you want to do about it?\n'
            printf '  Y = keep your currently-installed version (default)\n'
            printf '  N = install the package maintainer'\''s version\n'
            printf '  D = show the differences between the versions\n'
            printf '*** dashmotd config (Y/N/D) [default=Y] ? '
        } >/dev/tty

        if ! read -r reply </dev/tty; then
            printf 'keep\n'
            return 0
        fi

        normalized="$(printf '%s' "$reply" | tr '[:upper:]' '[:lower:]')"
        normalized="${normalized#"${normalized%%[![:space:]]*}"}"
        normalized="${normalized%"${normalized##*[![:space:]]}"}"

        case "$normalized" in
            ''|y|yes)
                printf 'keep\n'
                return 0
                ;;
            n|no)
                printf 'replace\n'
                return 0
                ;;
            d|diff)
                if command -v diff >/dev/null 2>&1; then
                    diff -u "$dest" "$src" >/dev/tty || true
                else
                    printf 'diff unavailable; install diffutils or choose Y/N\n' >/dev/tty
                fi
                ;;
            *)
                printf 'Please answer Y, N, or D.\n' >/dev/tty
                ;;
        esac
    done
}

# dashmotd_install_site_config SRC_CONFIG PREFIX
# Install packaged config with conflict prompt when the site file differs.
dashmotd_install_site_config() {
    local src="$1" prefix="$2"
    local dest="$prefix/config"
    local dest_new="$prefix/config.new"
    local dest_old="$prefix/config.old"
    local action=""

    if [[ ! -f "$src" ]]; then
        warn "packaged config missing: $src"
        return 1
    fi

    if [[ ! -f "$dest" ]]; then
        install -m 0644 "$src" "$dest"
        log "installed $dest"
        return 0
    fi

    if cmp -s "$dest" "$src"; then
        log "$dest unchanged"
        rm -f "$dest_new"
        return 0
    fi

    action="${DASHMOTD_CONFIG_ACTION:-}"
    case "$action" in
        keep|replace) ;;
        '')
            if [[ -r /dev/tty ]]; then
                action="$(dashmotd_prompt_config_action "$dest" "$src")"
            else
                action="keep"
                warn "no TTY; keeping existing $dest"
            fi
            ;;
        *)
            warn "invalid DASHMOTD_CONFIG_ACTION='$action' (use keep|replace); keeping existing"
            action="keep"
            ;;
    esac

    case "$action" in
        replace)
            install -m 0644 "$dest" "$dest_old"
            install -m 0644 "$src" "$dest"
            rm -f "$dest_new"
            log "replaced $dest (previous saved as $dest_old)"
            ;;
        keep|*)
            install -m 0644 "$src" "$dest_new"
            warn "existing $dest kept; packaged defaults written to $dest_new"
            ;;
    esac
}

# dashmotd_config_retired_section_refs CONFIG SRC_DIR
# Print "key<TAB>script" for section-map entries in CONFIG whose mapped .sh
# script does not exist under SRC_DIR/sections (i.e. removed upstream).
dashmotd_config_retired_section_refs() {
    local config="$1" src="$2"
    local src_sections="$src/sections"
    local line key val
    [[ -r "$config" ]] || return 0

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Ignore comments and trim whitespace.
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" != *=* ]] && continue

        key="${line%%=*}"
        val="${line#*=}"
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ "$val" == \"* ]]; then
            val="${val#\"}"
            val="${val%%\"*}"
        elif [[ "$val" == \'* ]]; then
            val="${val#\'}"
            val="${val%%\'*}"
        fi
        [[ "$val" == *.sh ]] || continue

        # Only section-map values (bare script filenames) are candidates.
        [[ "$val" == */* ]] && continue
        if [[ ! -e "$src_sections/$val" ]]; then
            printf '%s\t%s\n' "$key" "$val"
        fi
    done < "$config"
}

# dashmotd_prompt_retired_sections CONFIG KEY:SCRIPT...
# Prompt on /dev/tty; prints "keep" or "remove" on stdout.
dashmotd_prompt_retired_sections() {
    local config="$1"
    shift
    local reply normalized item

    while true; do
        {
            printf "Configuration file '%s' still references removed section(s):\n" "$config"
            for item in "$@"; do
                printf '  %s (%s)\n' "${item%%:*}" "${item#*:}"
            done
            printf 'Remove them from the configuration file? [Y/n] ? '
        } >/dev/tty

        if ! read -r reply </dev/tty; then
            printf 'keep\n'
            return 0
        fi
        normalized="$(printf '%s' "$reply" | tr '[:upper:]' '[:lower:]')"
        normalized="${normalized#"${normalized%%[![:space:]]*}"}"
        normalized="${normalized%"${normalized##*[![:space:]]}"}"

        case "$normalized" in
            ''|y|yes)
                printf 'remove\n'
                return 0
                ;;
            n|no)
                printf 'keep\n'
                return 0
                ;;
            *)
                printf 'Please answer Y or N.\n' >/dev/tty
                ;;
        esac
    done
}

# dashmotd_config_remove_section_keys CONFIG KEY...
# Edit CONFIG in place: drop the section map line for each KEY, clear its
# cell(s) in LAYOUT, and remove it from LIVE_SECTIONS. Unrelated lines are
# preserved.
dashmotd_config_remove_section_keys() {
    local config="$1"
    shift
    (( $# > 0 )) || return 0
    local keys_tmp tmp
    keys_tmp="$(printf '%s ' "$@")"
    tmp="$(mktemp "${config}.XXXXXX")" || return 1

    if ! awk -v keys="$keys_tmp" '
        function trim(s) {
            sub(/^[ \t]+/, "", s)
            sub(/[ \t]+$/, "", s)
            return s
        }
        function is_removed(k,   n, a, i) {
            n = split(keys, a, " ")
            for (i = 1; i <= n; i++)
                if (a[i] == k)
                    return 1
            return 0
        }
        function clean_row(row,   n, a, i, out, t) {
            n = split(row, a, "|")
            out = ""
            for (i = 1; i <= n; i++) {
                t = trim(a[i])
                if (is_removed(t))
                    a[i] = ""
                if (i > 1)
                    out = out "|"
                out = out a[i]
            }
            return out
        }
        function clean_live(line,   pos, pre, rest, val, q, idx, inner, suffix, n, parts, i, out, t) {
            pos = index(line, "=")
            if (pos == 0)
                return line
            pre = substr(line, 1, pos)
            rest = substr(line, pos + 1)
            val = rest
            sub(/^[ \t]+/, "", val)
            q = substr(val, 1, 1)
            if (q != "\"" && q != "\047")
                return line
            idx = index(substr(val, 2), q)
            if (idx == 0)
                return line
            inner = substr(val, 2, idx - 1)
            suffix = substr(val, idx + 2)
            n = split(inner, parts, " ")
            out = ""
            for (i = 1; i <= n; i++) {
                t = parts[i]
                if (t == "" || is_removed(t))
                    continue
                out = (out == "" ? t : out " " t)
            }
            return pre q out q suffix
        }
        BEGIN { in_layout = 0 }
        {
            line = $0
            if (in_layout) {
                t = trim(line)
                if (t ~ /^"[ \t]*(#.*)?$/) {
                    print line
                    in_layout = 0
                    next
                }
                if (t == "" || t ~ /^#/) {
                    print line
                    next
                }
                print clean_row(line)
                next
            }

            t = trim(line)
            if (t == "" || t ~ /^#/) {
                print line
                next
            }

            if (t ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
                nm = t
                sub(/=.*/, "", nm)

                if (nm != "LAYOUT" && nm != "LIVE_SECTIONS" && is_removed(nm)) {
                    next
                }
                if (nm == "LIVE_SECTIONS") {
                    print clean_live(line)
                    next
                }
                if (nm == "LAYOUT") {
                    pos = index(line, "=")
                    val = trim(substr(line, pos + 1))
                    q = substr(val, 1, 1)
                    if (q == "\"" || q == "\047") {
                        if (length(val) >= 2 && substr(val, length(val), 1) == q) {
                            inner = substr(val, 2, length(val) - 2)
                            print substr(line, 1, pos) q clean_row(inner) q
                            next
                        }
                        print line
                        in_layout = 1
                        next
                    }
                }
            }
            print line
        }
    ' "$config" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi

    chmod --reference="$config" "$tmp" 2>/dev/null || true
    chown --reference="$config" "$tmp" 2>/dev/null || true
    mv "$tmp" "$config"
}

# dashmotd_process_retired_sections CONFIG SRC_DIR
# Detect config references to removed section scripts, ask (or honor
# DASHMOTD_RETIRED_SECTIONS_ACTION), and optionally clean CONFIG.
# Sets globals:
#   DASHMOTD_RETIRED_SECTION_KEYS_REMOVED  space-separated keys removed
#   DASHMOTD_RETIRED_SECTION_KEYS_KEPT     space-separated keys kept
dashmotd_process_retired_sections() {
    local config="$1" src="$2"
    local refs key script action item
    local -a keys=() scripts=() prompt_items=()

    DASHMOTD_RETIRED_SECTION_KEYS_REMOVED=""
    DASHMOTD_RETIRED_SECTION_KEYS_KEPT=""
    DASHMOTD_RETIRED_SECTION_KEYS_ALL=""
    DASHMOTD_RETIRED_SECTION_SCRIPTS=""

    refs="$(dashmotd_config_retired_section_refs "$config" "$src")"
    [[ -z "$refs" ]] && return 0

    while IFS=$'\t' read -r key script; do
        [[ -n "$key" ]] || continue
        keys+=("$key")
        scripts+=("$script")
        prompt_items+=("${key}:${script}")
    done <<< "$refs"

    DASHMOTD_RETIRED_SECTION_KEYS_ALL="${keys[*]}"
    DASHMOTD_RETIRED_SECTION_SCRIPTS="${scripts[*]}"

    action="${DASHMOTD_RETIRED_SECTIONS_ACTION:-}"
    case "$action" in
        keep|remove) ;;
        '')
            if [[ -r /dev/tty ]]; then
                action="$(dashmotd_prompt_retired_sections "$config" "${prompt_items[@]}")"
            else
                action="keep"
                warn "no TTY; keeping removed section reference(s) in $config"
            fi
            ;;
        *)
            warn "invalid DASHMOTD_RETIRED_SECTIONS_ACTION='$action' (use keep|remove); keeping"
            action="keep"
            ;;
    esac

    if [[ "$action" == "remove" ]]; then
        if dashmotd_config_remove_section_keys "$config" "${keys[@]}"; then
            DASHMOTD_RETIRED_SECTION_KEYS_REMOVED="${keys[*]}"
            for item in "${prompt_items[@]}"; do
                log "removed retired section ${item%%:*} (${item#*:}) from $config"
            done
        else
            warn "failed to update $config; kept removed section reference(s)"
            DASHMOTD_RETIRED_SECTION_KEYS_KEPT="${keys[*]}"
        fi
    else
        DASHMOTD_RETIRED_SECTION_KEYS_KEPT="${keys[*]}"
        warn "existing $config still references removed section(s): ${keys[*]}"
    fi
}
