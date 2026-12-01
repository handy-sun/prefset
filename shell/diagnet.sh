#!/usr/bin/env bash
## diagnet.sh — Compare default-route and interface-bound network paths
## Usage: ./diagnet.sh [--interface NAME]... [--gateway ADDRESS] [--timeout SECONDS] [--verbose]
set -euo pipefail

TIMEOUT=4
DNS_TIMEOUT=5
GATEWAY_OVERRIDE=""
VERBOSE=false
COLOR_ENABLED=false
PLATFORM=""
INTERFACES=()
DEFAULT_ROUTES=()
TEST_SITES=(www.baidu.com www.youtube.com grok.com www.google.com)
# AliDNS and Google public DNS, pinged with large packets before name resolution.
DIRECT_DNS_SERVERS=(223.5.5.5 8.8.8.8)
# AliDNS gates the overall diagnosis: proxied traffic still working does not
# excuse a direct path that cannot reach a domestic resolver.
REQUIRED_ICMP_TARGET="223.5.5.5"
# honk-core.service was renamed to honk.service; accept whichever unit exists.
HONK_UNITS=(honk.service honk-core.service)
# A failed HTTPS probe is retried over DoH: a poisoned resolver answer looks
# exactly like a dead path otherwise.
DOH_URL="https://1.1.1.1/dns-query"
DNS_POISON_TARGETS=()
DIRECT_PING_COUNT=4
DIRECT_PING_SIZE=1400
HTTPS_RESULT_NAMES=()
HTTPS_RESULT_VALUES=()
ICMP_RESULT_NAMES=()
ICMP_RESULT_VALUES=()
INTERFACE_GATEWAY_NAMES=()
INTERFACE_GATEWAY_VALUES=()
INTERFACE_NETWORK_NAMES=()
INTERFACE_NETWORK_VALUES=()

print_help() {
    cat <<'EOF'
Read-only network path diagnostics

Usage:
  diagnet.sh [OPTIONS]

Options:
  --interface NAME     Test only this interface. May be repeated.
  --gateway ADDRESS    Override the gateway for one selected interface.
  --timeout SECONDS    Per-probe timeout in seconds. Default: 4.
  --verbose            Show raw routes, adapter details, and probe timings.
  -h, --help           Show this help.

The script does not disconnect interfaces, change routes, or restart services.
Network failures are reported as findings and do not change the exit status.

Required programs:
  Linux: uname, ip, getent, curl, pgrep, awk, grep, sed, sort, paste, tr, cat
  macOS: uname, ifconfig, netstat, dscacheutil, curl, pgrep, awk, grep, sed, sort, paste, tr, cat
Optional programs:
  sudo (read root-owned proxy configs),
  systemctl, nmcli, ethtool (platform-specific extra details)

A failed HTTPS probe is retried once through DoH (https://1.1.1.1/dns-query),
so a poisoned resolver answer is reported as such instead of as a dead path;
--verbose prints both answers behind that verdict.

Proxy config paths checked:
  sing-box: the -c argument of sing-box.service ExecStart,
            /run/sing-box/config.json and /etc/sing-box/config.json as fallbacks
  dae: the -c argument of dae.service ExecStart, /etc/dae/config.dae as fallback
  honk: the --config argument of honk.service or honk-core.service ExecStart,
        /etc/honk/honk-config.dae as fallback
        (mode comes from its clash_api controller, 127.0.0.1:9090 when the config is unreadable)
  mihomo: /run/mihomo/config.yaml, /etc/mihomo/config.yaml, /var/lib/mihomo/config.yaml
EOF
}

init_output() {
    if [[ -t 1 && -z "${NO_COLOR+x}" ]]; then
        COLOR_ENABLED=true
    else
        COLOR_ENABLED=false
    fi
}

color_text() {
    local color_code="$1"
    shift

    if [[ "${COLOR_ENABLED}" == true ]]; then
        printf '\033[%sm%s\033[0m' "${color_code}" "$*"
    else
        printf '%s' "$*"
    fi
}

status_label() {
    case "$1" in
        PASS) color_text 32 PASS ;;
        FAIL) color_text 31 FAIL ;;
        WARN) color_text 33 WARN ;;
        *) printf '%s' "$1" ;;
    esac
}

important_value() {
    color_text 34 "$*"
}

verbose_printf() {
    [[ "${VERBOSE}" == true ]] || return 0
    # The callers provide constant format strings; this is a printf-compatible wrapper.
    # shellcheck disable=SC2059
    printf "$@"
}

route_field() {
    local route="$1"
    local field="$2"

    awk -v field="${field}" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i == field && i < NF) {
                    print $(i + 1)
                    exit
                }
            }
        }
    ' <<<"${route}"
}

route_device() {
    route_field "$1" dev
}

route_gateway() {
    route_field "$1" via
}

route_metric() {
    local metric

    metric="$(route_field "$1" metric)"
    printf '%s\n' "${metric:-0}"
}

carrier_label() {
    case "${1:-}" in
        1) printf 'yes\n' ;;
        0) printf 'no\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

speed_label() {
    local speed="${1:-}"

    if [[ "${speed}" =~ ^[0-9]+$ ]]; then
        printf '%s Mbps\n' "${speed}"
    else
        printf 'unknown\n'
    fi
}

is_ipv4_address() {
    local address="$1"
    local octet
    local -a octets=()

    IFS=. read -r -a octets <<<"${address}"
    ((${#octets[@]} == 4)) || return 1
    for octet in "${octets[@]}"; do
        [[ "${octet}" =~ ^[0-9]{1,3}$ ]] || return 1
        ((10#${octet} <= 255)) || return 1
    done
}

add_interface() {
    local candidate="$1"
    local existing

    [[ -n "${candidate}" ]] || return 0
    for existing in "${INTERFACES[@]}"; do
        [[ "${existing}" != "${candidate}" ]] || return 0
    done
    INTERFACES+=("${candidate}")
}

parse_args() {
    while (($# > 0)); do
        case "$1" in
            --interface)
                (($# >= 2)) || {
                    echo "Error: --interface requires a device name." >&2
                    return 2
                }
                add_interface "$2"
                shift 2
                ;;
            --gateway)
                (($# >= 2)) || {
                    echo "Error: --gateway requires an IPv4 address." >&2
                    return 2
                }
                is_ipv4_address "$2" || {
                    echo "Error: --gateway must be a valid IPv4 address." >&2
                    return 2
                }
                GATEWAY_OVERRIDE="$2"
                shift 2
                ;;
            --timeout)
                (($# >= 2)) || {
                    echo "Error: --timeout requires a positive number." >&2
                    return 2
                }
                [[ "$2" =~ ^[1-9][0-9]*$ ]] || {
                    echo "Error: --timeout must be a positive whole number." >&2
                    return 2
                }
                TIMEOUT="$2"
                shift 2
                ;;
            --verbose)
                VERBOSE=true
                shift
                ;;
            -h | --help)
                print_help
                exit 0
                ;;
            *)
                echo "Error: unknown option: $1" >&2
                echo "Run with --help to see valid options." >&2
                return 2
                ;;
        esac
    done
}

require_commands() {
    local command_name
    local missing=()

    PLATFORM="$(uname -s 2>/dev/null || printf unknown)"
    case "${PLATFORM}" in
        Linux) REQUIRED_COMMANDS=(uname ip getent curl pgrep awk grep sed sort paste tr cat) ;;
        Darwin) REQUIRED_COMMANDS=(uname ifconfig netstat dscacheutil curl pgrep awk grep sed sort paste tr cat) ;;
        *)
            echo "Error: unsupported platform: ${PLATFORM}" >&2
            return 2
            ;;
    esac

    for command_name in "${REQUIRED_COMMANDS[@]}"; do
        command -v "${command_name}" >/dev/null 2>&1 || missing+=("${command_name}")
    done

    if ((${#missing[@]} > 0)); then
        echo "Error: missing required commands: ${missing[*]}" >&2
        return 2
    fi
}

have_command() {
    command -v "$1" >/dev/null 2>&1
}

# Run a command under a wall-clock budget in seconds. Uses timeout(1) when
# installed and a background watcher otherwise, so a lookup cannot hang on
# an unreachable resolver.
run_with_timeout() {
    local seconds="$1"
    shift
    local command_pid watcher_pid
    local status=0

    if have_command timeout; then
        timeout "${seconds}" "$@"
        return
    fi

    # No timeout(1) (e.g. macOS): race the command against a killer process.
    "$@" &
    command_pid=$!
    {
        sleep "${seconds}"
        kill "${command_pid}" 2>/dev/null
    } &
    watcher_pid=$!
    wait "${command_pid}" || status=$?
    kill "${watcher_pid}" 2>/dev/null || true
    wait "${watcher_pid}" 2>/dev/null || true
    return "${status}"
}

map_set() {
    local names_name="$1"
    local values_name="$2"
    local key="$3"
    local value="$4"
    local index
    local found=false

    case "${names_name}:${values_name}" in
        HTTPS_RESULT_NAMES:HTTPS_RESULT_VALUES)
            for index in "${!HTTPS_RESULT_NAMES[@]}"; do
                if [[ "${HTTPS_RESULT_NAMES[index]}" == "${key}" ]]; then HTTPS_RESULT_VALUES[index]="${value}"; found=true; break; fi
            done
            [[ "${found}" == true ]] || { HTTPS_RESULT_NAMES+=("${key}"); HTTPS_RESULT_VALUES+=("${value}"); }
            ;;
        INTERFACE_GATEWAY_NAMES:INTERFACE_GATEWAY_VALUES)
            for index in "${!INTERFACE_GATEWAY_NAMES[@]}"; do
                if [[ "${INTERFACE_GATEWAY_NAMES[index]}" == "${key}" ]]; then INTERFACE_GATEWAY_VALUES[index]="${value}"; found=true; break; fi
            done
            [[ "${found}" == true ]] || { INTERFACE_GATEWAY_NAMES+=("${key}"); INTERFACE_GATEWAY_VALUES+=("${value}"); }
            ;;
        INTERFACE_NETWORK_NAMES:INTERFACE_NETWORK_VALUES)
            for index in "${!INTERFACE_NETWORK_NAMES[@]}"; do
                if [[ "${INTERFACE_NETWORK_NAMES[index]}" == "${key}" ]]; then INTERFACE_NETWORK_VALUES[index]="${value}"; found=true; break; fi
            done
            [[ "${found}" == true ]] || { INTERFACE_NETWORK_NAMES+=("${key}"); INTERFACE_NETWORK_VALUES+=("${value}"); }
            ;;
        ICMP_RESULT_NAMES:ICMP_RESULT_VALUES)
            for index in "${!ICMP_RESULT_NAMES[@]}"; do
                if [[ "${ICMP_RESULT_NAMES[index]}" == "${key}" ]]; then ICMP_RESULT_VALUES[index]="${value}"; found=true; break; fi
            done
            [[ "${found}" == true ]] || { ICMP_RESULT_NAMES+=("${key}"); ICMP_RESULT_VALUES+=("${value}"); }
            ;;
        *) return 2 ;;
    esac
}

map_get() {
    local names_name="$1"
    local values_name="$2"
    local key="$3"
    local index

    case "${names_name}:${values_name}" in
        HTTPS_RESULT_NAMES:HTTPS_RESULT_VALUES)
            for index in "${!HTTPS_RESULT_NAMES[@]}"; do [[ "${HTTPS_RESULT_NAMES[index]}" == "${key}" ]] && { printf '%s\n' "${HTTPS_RESULT_VALUES[index]}"; return 0; }; done ;;
        INTERFACE_GATEWAY_NAMES:INTERFACE_GATEWAY_VALUES)
            for index in "${!INTERFACE_GATEWAY_NAMES[@]}"; do [[ "${INTERFACE_GATEWAY_NAMES[index]}" == "${key}" ]] && { printf '%s\n' "${INTERFACE_GATEWAY_VALUES[index]}"; return 0; }; done ;;
        INTERFACE_NETWORK_NAMES:INTERFACE_NETWORK_VALUES)
            for index in "${!INTERFACE_NETWORK_NAMES[@]}"; do [[ "${INTERFACE_NETWORK_NAMES[index]}" == "${key}" ]] && { printf '%s\n' "${INTERFACE_NETWORK_VALUES[index]}"; return 0; }; done ;;
        ICMP_RESULT_NAMES:ICMP_RESULT_VALUES)
            for index in "${!ICMP_RESULT_NAMES[@]}"; do [[ "${ICMP_RESULT_NAMES[index]}" == "${key}" ]] && { printf '%s\n' "${ICMP_RESULT_VALUES[index]}"; return 0; }; done ;;
        *) return 2 ;;
    esac
    return 1
}

print_section() {
    printf '\n%s\n' "$(color_text 36 "── $1 ──")"
}

record_result() {
    local level="$1"
    shift
    local message="$*"

    printf '%s: %s\n' "$(status_label "${level}")" "${message}"
}

collect_default_routes() {
    DEFAULT_ROUTES=()
    if [[ "${PLATFORM}" == Darwin ]]; then
        while IFS= read -r route; do
            [[ -n "${route}" ]] && DEFAULT_ROUTES+=("${route}")
        done < <(netstat -rn -f inet 2>/dev/null | awk '$1 == "default" {print "default via " $2 " dev " $4 " metric 0"}')
    else
        while IFS= read -r route; do
            [[ -n "${route}" ]] && DEFAULT_ROUTES+=("${route}")
        done < <(ip -4 route show default 2>/dev/null || true)
    fi
}

discover_interfaces() {
    local route
    local interface_name

    if ((${#INTERFACES[@]} == 0)); then
        for route in "${DEFAULT_ROUTES[@]}"; do
            add_interface "$(route_device "${route}")"
        done
    fi

    if ((${#INTERFACES[@]} == 0)); then
        if [[ "${PLATFORM}" == Darwin ]]; then
            while IFS= read -r interface_name; do
                [[ "${interface_name}" != "lo0" ]] || continue
                if ifconfig "${interface_name}" 2>/dev/null | grep -q '^[[:space:]]*inet '; then
                    add_interface "${interface_name}"
                fi
            done < <(ifconfig -l 2>/dev/null | tr ' ' '\n')
        else
            while IFS= read -r interface_name; do
                [[ "${interface_name}" != "lo" ]] || continue
                add_interface "${interface_name}"
            done < <(ip -o -4 address show up scope global | awk '{print $2}' | sort -u)
        fi
    fi

    if ((${#INTERFACES[@]} == 0)); then
        echo "Error: no active IPv4 interfaces were found." >&2
        return 2
    fi

    for interface_name in "${INTERFACES[@]}"; do
        if [[ "${PLATFORM}" == Linux && ! -d "/sys/class/net/${interface_name}" ]]; then
            echo "Error: interface does not exist: ${interface_name}" >&2
            return 2
        fi
        if [[ "${PLATFORM}" == Darwin ]] && ! ifconfig "${interface_name}" >/dev/null 2>&1; then
            echo "Error: interface does not exist: ${interface_name}" >&2
            return 2
        fi
    done

    if [[ -n "${GATEWAY_OVERRIDE}" && ${#INTERFACES[@]} -ne 1 ]]; then
        echo "Error: --gateway can only be used with exactly one --interface." >&2
        return 2
    fi
}

find_interface_route() {
    local wanted_interface="$1"
    local route

    for route in "${DEFAULT_ROUTES[@]}"; do
        if [[ "$(route_device "${route}")" == "${wanted_interface}" ]]; then
            printf '%s\n' "${route}"
            return 0
        fi
    done
    return 1
}

find_winning_route() {
    local route
    local winner=""
    local winner_metric=2147483647
    local metric

    for route in "${DEFAULT_ROUTES[@]}"; do
        metric="$(route_metric "${route}")"
        if ((metric < winner_metric)); then
            winner="${route}"
            winner_metric="${metric}"
        fi
    done

    [[ -n "${winner}" ]] && printf '%s\n' "${winner}"
}

print_default_routes() {
    local route
    local winner
    local winner_interface
    local winner_gateway
    local winner_metric

    print_section "Routing"
    if ((${#DEFAULT_ROUTES[@]} == 0)); then
        record_result FAIL "No IPv4 default route."
        return 0
    fi

    for route in "${DEFAULT_ROUTES[@]}"; do
        verbose_printf 'Raw route: %s\n' "${route}"
    done

    winner="$(find_winning_route)"
    winner_interface="$(route_device "${winner}")"
    winner_gateway="$(route_gateway "${winner}")"
    winner_metric="$(route_metric "${winner}")"
    printf 'Default: %s via %s (metric %s)\n' \
        "$(important_value "${winner_interface}")" \
        "$(important_value "${winner_gateway:-direct}")" \
        "$(important_value "${winner_metric}")"
    verbose_printf 'Selection: lowest default-route metric wins.\n'
}

interface_ipv4_cidr() {
    if [[ "${PLATFORM}" == Darwin ]]; then
        local address netmask prefix ipv4_line
        ipv4_line="$(ifconfig "$1" 2>/dev/null | awk '$1 == "inet" && $2 != "127.0.0.1" {print; exit}')"
        address="$(awk '{print $2}' <<<"${ipv4_line}")"
        netmask="$(awk '{print $4}' <<<"${ipv4_line}")"
        [[ -n "${address}" ]] || return 0
        prefix="$(netmask_prefix "${netmask}" || true)"
        [[ -n "${prefix}" ]] || return 0
        printf '%s/%s\n' "${address}" "${prefix}"
    else
        ip -o -4 address show dev "$1" scope global 2>/dev/null | awk 'NR == 1 {print $4}'
    fi
}

netmask_prefix() {
    local netmask="$1"
    local prefix=0
    local value bit octet
    local -a octets=()

    if [[ "${netmask}" =~ ^0x[0-9a-fA-F]+$ ]]; then
        value=$((16#${netmask#0x}))
        for ((bit = 31; bit >= 0; bit--)); do
            ((value & (1 << bit))) || break
            ((prefix += 1))
        done
    else
        IFS=. read -r -a octets <<<"${netmask}"
        ((${#octets[@]} == 4)) || return 1
        for octet in "${octets[@]}"; do
            [[ "${octet}" =~ ^[0-9]+$ ]] && ((10#${octet} <= 255)) || return 1
            value="${octet}"
            for ((bit = 7; bit >= 0; bit--)); do
                ((value & (1 << bit))) || break
                ((prefix += 1))
            done
        done
    fi
    printf '%s\n' "${prefix}"
}

ipv4_network() {
    local cidr="$1"
    local address="${cidr%/*}"
    local prefix="${cidr#*/}"
    local a b c d
    local value mask network

    [[ "${address}" != "${prefix}" && "${prefix}" =~ ^[0-9]+$ ]] || return 1
    ((prefix >= 0 && prefix <= 32)) || return 1
    IFS=. read -r a b c d <<<"${address}"
    [[ -n "${a:-}" && -n "${b:-}" && -n "${c:-}" && -n "${d:-}" ]] || return 1

    value=$(((a << 24) | (b << 16) | (c << 8) | d))
    if ((prefix == 0)); then
        mask=0
    else
        mask=$(((0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF))
    fi
    network=$((value & mask))

    printf '%d.%d.%d.%d/%d\n' \
        $(((network >> 24) & 255)) \
        $(((network >> 16) & 255)) \
        $(((network >> 8) & 255)) \
        $((network & 255)) \
        "${prefix}"
}

interface_gateway() {
    local interface_name="$1"
    local route=""

    if [[ -n "${GATEWAY_OVERRIDE}" ]]; then
        printf '%s\n' "${GATEWAY_OVERRIDE}"
        return 0
    fi

    route="$(find_interface_route "${interface_name}" || true)"
    route_gateway "${route}"
}

print_interface_details() {
    local interface_name="$1"
    local cidr
    local gateway
    local route
    local carrier_raw=""
    local speed_raw=""

    cidr="$(interface_ipv4_cidr "${interface_name}")"
    gateway="$(interface_gateway "${interface_name}")"
    route="$(find_interface_route "${interface_name}" || true)"
    map_set INTERFACE_GATEWAY_NAMES INTERFACE_GATEWAY_VALUES "${interface_name}" "${gateway}"

    if [[ -n "${cidr}" ]]; then
        map_set INTERFACE_NETWORK_NAMES INTERFACE_NETWORK_VALUES "${interface_name}" "$(ipv4_network "${cidr}" || true)"
    fi
    if [[ "${PLATFORM}" == Darwin ]]; then
        local interface_dump
        interface_dump="$(ifconfig "${interface_name}" 2>/dev/null || true)"
        grep -q 'status: active' <<<"${interface_dump}" && carrier_raw=1
        speed_raw="$(awk -F'[()]' '/media:.*baseT|media:.*baseTX|media:.*baseFX/ {match($2, /[0-9]+/); print substr($2, RSTART, RLENGTH); exit}' <<<"${interface_dump}")"
    else
        [[ -r "/sys/class/net/${interface_name}/carrier" ]] && carrier_raw="$(<"/sys/class/net/${interface_name}/carrier")"
        [[ -r "/sys/class/net/${interface_name}/speed" ]] && speed_raw="$(<"/sys/class/net/${interface_name}/speed")"
    fi

    printf '%s  IPv4 %s | gateway %s | carrier %s | speed %s | metric %s\n' \
        "$(important_value "${interface_name}")" \
        "$(important_value "${cidr:-none}")" \
        "$(important_value "${gateway:-none}")" \
        "$(carrier_label "${carrier_raw}")" \
        "$(speed_label "${speed_raw}")" \
        "$([[ -n "${route}" ]] && route_metric "${route}" || printf 'none')"

    if [[ "${VERBOSE}" == true ]] && have_command nmcli; then
        local nm_state
        local nm_connection
        nm_state="$(nmcli -g GENERAL.STATE device show "${interface_name}" 2>/dev/null || true)"
        nm_connection="$(nmcli -g GENERAL.CONNECTION device show "${interface_name}" 2>/dev/null || true)"
        printf '  NetworkManager state: %s\n' "${nm_state:-unknown}"
        printf '  NetworkManager connection: %s\n' "${nm_connection:---}"
    fi

    if [[ "${VERBOSE}" == true ]] && have_command ethtool; then
        local detected
        detected="$(ethtool "${interface_name}" 2>/dev/null | awk -F': ' '/Link detected:/ {print $2; exit}')"
        [[ -z "${detected}" ]] || printf '  Link detected by driver: %s\n' "${detected}"
    fi
}

# Ask the DoH endpoint for A records; used only to judge the system answer.
resolve_via_doh() {
    local target="$1"
    local payload

    payload="$(curl \
        --noproxy '*' \
        --ipv4 \
        --silent \
        --show-error \
        --max-time "${DNS_TIMEOUT}" \
        --header 'accept: application/dns-json' \
        "${DOH_URL}?name=${target}&type=A" 2>/dev/null)" || return 0

    printf '%s\n' "${payload}" | tr ',' '\n' |
        sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' |
        sort -u | paste -sd, -
}

# What the system resolver returns, comma separated (used for the evidence
# line when a probe only works over DoH).
system_addresses() {
    local target="$1"
    local output

    if [[ "${PLATFORM}" == Darwin ]]; then
        output="$(run_with_timeout "${DNS_TIMEOUT}" dscacheutil -q host -a name "${target}" 2>/dev/null)" || return 0
        awk '$1 == "ip_address:" && $2 ~ /^[0-9.]+$/ {print $2}' <<<"${output}" | sort -u | paste -sd, -
    else
        output="$(run_with_timeout "${DNS_TIMEOUT}" getent ahostsv4 "${target}" 2>/dev/null)" || return 0
        awk '{print $1}' <<<"${output}" | sort -u | paste -sd, -
    fi
}

note_dns_poison() {
    local target="$1"
    local existing

    for existing in "${DNS_POISON_TARGETS[@]}"; do
        [[ "${existing}" == "${target}" ]] && return 0
    done
    DNS_POISON_TARGETS+=("${target}")
}

probe_dns() {
    local target="$1"
    local output
    local addresses

    if [[ "${PLATFORM}" == Darwin ]]; then
        if output="$(run_with_timeout "${DNS_TIMEOUT}" dscacheutil -q host -a name "${target}" 2>&1)"; then
            addresses="$(awk '$1 == "ip_address:" && $2 ~ /^[0-9.]+$/ {print $2}' <<<"${output}" | sort -u | paste -sd, -)"
        else
            addresses=""
        fi
    elif output="$(run_with_timeout "${DNS_TIMEOUT}" getent ahostsv4 "${target}" 2>&1)"; then
        addresses="$(awk '{print $1}' <<<"${output}" | sort -u | paste -sd, -)"
    else
        addresses=""
    fi
    if [[ -n "${addresses}" ]]; then
        record_result PASS "DNS ${target}: ${addresses}."
        verbose_printf '  DNS detail:\n%s\n' "${output}"
        return 0
    fi

    output="${output//$'\n'/ }"
    record_result FAIL "DNS ${target}: ${output:-no IPv4 address returned}."
    return 1
}

# Report the route a failed probe left through. ICMP is not captured by the
# transparent proxy, so the lookup shows the real interface behind the ping.
print_probe_route() {
    local target="$1"
    local route=""

    if [[ "${PLATFORM}" == Darwin ]]; then
        have_command route || return 0
        route="$(route -n get "${target}" 2>/dev/null | awk -v target="${target}" '
            $1 == "gateway:" {gateway = $2}
            $1 == "interface:" {interface = $2}
            END {
                if (gateway == "") exit
                printf "%s via %s", target, gateway
                if (interface != "") printf " dev %s", interface
                printf "\n"
            }
        ')"
    else
        have_command ip || return 0
        route="$(ip -4 route get "${target}" 2>/dev/null | awk 'NR == 1 {sub(/ uid [0-9]+/, ""); sub(/[[:space:]]+$/, ""); print}')"
    fi

    [[ -n "${route}" ]] || return 0
    printf '  Route: %s\n' "${route}"
}

probe_direct_ping() {
    local target="$1"
    local output
    local loss avg
    local -a ping_args=(ping -c "${DIRECT_PING_COUNT}" -s "${DIRECT_PING_SIZE}")

    if ! have_command ping; then
        map_set ICMP_RESULT_NAMES ICMP_RESULT_VALUES "${target}" warn
        record_result WARN "ICMP ${target}: unavailable (ping is not installed)."
        return 0
    fi

    # A 100%-loss ping lingers for late replies beyond the sent packets, and
    # buffered output is lost if an outer killer fires first. Give ping its
    # own deadline (-w on Linux, -t on macOS) so it exits and flushes inside
    # the outer wall-clock budget.
    if [[ "${PLATFORM}" == Darwin ]]; then
        ping_args+=(-t "$((TIMEOUT + 4))")
    else
        ping_args+=(-w "$((TIMEOUT + 4))")
    fi
    ping_args+=("${target}")

    # LC_ALL=C keeps the statistics lines parseable regardless of locale.
    if ! output="$(LC_ALL=C run_with_timeout "$((TIMEOUT + 6))" "${ping_args[@]}" 2>&1)"; then
        output="${output//$'\n'/ }"
        map_set ICMP_RESULT_NAMES ICMP_RESULT_VALUES "${target}" fail
        record_result FAIL "ICMP ${target}: ${output:-no reply}."
        print_probe_route "${target}"
        return 1
    fi

    loss="$(awk '/packets? transmitted/ {for (i = 1; i <= NF; i++) if ($i ~ /^[0-9.]+%$/) {print $i; exit}}' <<<"${output}")"
    avg="$(awk '/^(rtt|round-trip) / {sub(/.*= */, ""); split($0, parts, "/"); print parts[2]; exit}' <<<"${output}")"

    if [[ -n "${loss}" && -n "${avg}" ]]; then
        if [[ "${loss}" =~ ^0+([.]0+)?%$ ]]; then
            map_set ICMP_RESULT_NAMES ICMP_RESULT_VALUES "${target}" pass
            record_result PASS "ICMP ${target}: ${loss} loss, avg ${avg} ms."
        else
            map_set ICMP_RESULT_NAMES ICMP_RESULT_VALUES "${target}" warn
            record_result WARN "ICMP ${target}: ${loss} loss, avg ${avg} ms."
        fi
        verbose_printf '  ICMP detail:\n%s\n' "${output}"
        return 0
    fi

    map_set ICMP_RESULT_NAMES ICMP_RESULT_VALUES "${target}" warn
    record_result WARN "ICMP ${target}: completed; statistics could not be parsed."
    verbose_printf '  ICMP detail:\n%s\n' "${output}"
    return 0
}

# curl reports fractional seconds; the report prints whole milliseconds.
seconds_to_ms() {
    LC_ALL=C awk -v seconds="$1" 'BEGIN {printf "%d", seconds * 1000}'
}

# One HTTPS attempt. curl prints any error text, then a tab-separated line
# with status, local address and timings.
https_probe() {
    local interface_name="$1"
    local target="$2"
    local max_time="$3"
    shift 3

    curl \
        --noproxy '*' \
        --ipv4 \
        --interface "${interface_name}" \
        --silent \
        --show-error \
        --output /dev/null \
        --connect-timeout "${TIMEOUT}" \
        --max-time "${max_time}" \
        --write-out '\n%{http_code}\t%{local_ip}\t%{time_connect}\t%{time_appconnect}' \
        "$@" \
        "https://${target}/" 2>&1
}

probe_https() {
    local interface_name="$1"
    local target="$2"
    local output
    local stats
    local error_text
    local code local_ip connect_seconds tls_seconds
    local max_time=$((TIMEOUT + 3))

    if output="$(https_probe "${interface_name}" "${target}" "${max_time}")"; then
        stats="${output##*$'\n'}"
        IFS=$'\t' read -r code local_ip connect_seconds tls_seconds <<<"${stats}"
        if [[ "$(map_get HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${interface_name}" || true)" != fail ]]; then
            map_set HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${interface_name}" pass
        fi
        record_result PASS "$(important_value "${interface_name}") HTTPS ${target}: HTTP ${code}, local ${local_ip}, connect $(seconds_to_ms "${connect_seconds}")ms, TLS $(seconds_to_ms "${tls_seconds}")ms."
        verbose_printf '  HTTPS detail: %s\n' "${stats}"
        return 0
    fi

    # The plain probe failed. Retry through DoH: a poisoned resolver answer is
    # indistinguishable from a dead path otherwise.
    if output="$(https_probe "${interface_name}" "${target}" "${max_time}" --doh-url "${DOH_URL}")"; then
        stats="${output##*$'\n'}"
        IFS=$'\t' read -r code local_ip connect_seconds tls_seconds <<<"${stats}"
        if [[ "$(map_get HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${interface_name}" || true)" != fail ]]; then
            map_set HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${interface_name}" dns
        fi
        note_dns_poison "${target}"
        record_result WARN "$(important_value "${interface_name}") HTTPS ${target}: resolver answer unusable; the path works over DoH (HTTP ${code}, local ${local_ip}, connect $(seconds_to_ms "${connect_seconds}")ms, TLS $(seconds_to_ms "${tls_seconds}")ms)."
        if [[ "${VERBOSE}" == true ]]; then
            verbose_printf '  Resolver: %s\n  DoH: %s\n' "$(system_addresses "${target}")" "$(resolve_via_doh "${target}")"
        fi
        verbose_printf '  HTTPS detail (DoH): %s\n' "${stats}"
        return 0
    fi

    map_set HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${interface_name}" fail
    error_text="${output%$'\n'*}"
    error_text="${error_text//$'\n'/ }"
    error_text="$(printf '%s\n' "${error_text}" | sed 's/[[:space:]]*$//')"
    record_result FAIL "$(important_value "${interface_name}") HTTPS ${target}: ${error_text}"
    return 1
}

check_shared_networks() {
    local left right

    if ((${#INTERFACES[@]} < 2)); then
        if [[ "${VERBOSE}" == true ]]; then
            print_section "Interface overlap"
            printf 'Only one interface; overlap check skipped.\n'
        fi
        return 0
    fi

    print_section "Interface overlap"

    local found_overlap=false
    for ((left = 0; left < ${#INTERFACES[@]}; left++)); do
        for ((right = left + 1; right < ${#INTERFACES[@]}; right++)); do
            local left_name="${INTERFACES[left]}"
            local right_name="${INTERFACES[right]}"
            local left_gateway=""
            local right_gateway=""
            local left_network=""
            local right_network=""

            left_gateway="$(map_get INTERFACE_GATEWAY_NAMES INTERFACE_GATEWAY_VALUES "${left_name}" || true)"
            right_gateway="$(map_get INTERFACE_GATEWAY_NAMES INTERFACE_GATEWAY_VALUES "${right_name}" || true)"
            left_network="$(map_get INTERFACE_NETWORK_NAMES INTERFACE_NETWORK_VALUES "${left_name}" || true)"
            right_network="$(map_get INTERFACE_NETWORK_NAMES INTERFACE_NETWORK_VALUES "${right_name}" || true)"

            if [[ -n "${left_gateway}" && "${left_gateway}" == "${right_gateway}" ]]; then
                record_result WARN "$(important_value "${left_name}") and $(important_value "${right_name}") share gateway ${left_gateway}; the lower route metric wins."
                found_overlap=true
            fi
            if [[ -n "${left_network}" && "${left_network}" == "${right_network}" ]]; then
                record_result WARN "$(important_value "${left_name}") and $(important_value "${right_name}") share ${left_network}; bound traffic may use the wrong path."
                found_overlap=true
            fi
        done
    done

    if [[ "${found_overlap}" == false ]]; then
        record_result PASS "No shared gateway or IPv4 network."
    fi
}

# Print one TSV line (inbound, tag, type, listen, listen_port) per sing-box
# inbound, reading JSON from stdin. A tiny depth-tracking tokenizer replaces
# the external JSON parser: it accepts pretty-printed and minified layouts,
# skips nested objects that reuse the tracked key names, and stays
# mawk-compatible.
json_inbound_summary() {
    awk '
        BEGIN { inbounds_depth = -1 }

        function capture(key, value) {
            if (!in_capture || depth != inbounds_depth + 1) {
                return
            }
            if (key == "tag") {
                cap_tag = value
            } else if (key == "type") {
                cap_type = value
            } else if (key == "listen") {
                cap_listen = value
            } else if (key == "listen_port") {
                cap_port = value
            }
        }

        function token(kind, value) {
            if (kind != "[" && expect_inbounds) {
                expect_inbounds = 0
            }
            if (kind == "s") {
                if (current_key != "") {
                    capture(current_key, value)
                    current_key = ""
                }
                pending_string = value
                return
            }
            if (kind == ":") {
                current_key = pending_string
                if (current_key == "inbounds" && depth == 1) {
                    expect_inbounds = 1
                }
                return
            }
            if (kind == "{" || kind == "[") {
                depth++
                if (kind == "[") {
                    if (expect_inbounds) {
                        inbounds_depth = depth
                        expect_inbounds = 0
                    }
                } else if (inbounds_depth > 0 && depth == inbounds_depth + 1 && !in_capture) {
                    cap_tag = "-"
                    cap_type = "-"
                    cap_listen = "-"
                    cap_port = "-"
                    in_capture = 1
                }
                current_key = ""
                return
            }
            if (kind == "}" || kind == "]") {
                depth--
                if (kind == "}" && in_capture && depth == inbounds_depth) {
                    printf "inbound\t%s\t%s\t%s\t%s\n", cap_tag, cap_type, cap_listen, cap_port
                    in_capture = 0
                } else if (kind == "]" && inbounds_depth > 0 && depth == inbounds_depth - 1) {
                    inbounds_depth = -1
                }
                current_key = ""
                return
            }
            # kind == "v": a bare number, true, false, or null value.
            if (current_key != "") {
                capture(current_key, value)
                current_key = ""
            }
        }

        {
            line = $0
            line_length = length(line)
            pos = 1
            while (pos <= line_length) {
                char = substr(line, pos, 1)
                if (char == "\"") {
                    pos++
                    value = ""
                    while (pos <= line_length) {
                        char = substr(line, pos, 1)
                        if (char == "\\" && pos < line_length) {
                            value = value substr(line, pos + 1, 1)
                            pos += 2
                            continue
                        }
                        if (char == "\"") {
                            pos++
                            break
                        }
                        value = value char
                        pos++
                    }
                    token("s", value)
                    continue
                }
                if (char == "{" || char == "}" || char == "[" || char == "]" || char == ":" || char == ",") {
                    pos++
                    token(char, "")
                    continue
                }
                if (char == " " || char == "\t" || char == "\r") {
                    pos++
                    continue
                }
                start = pos
                while (pos <= line_length) {
                    char = substr(line, pos, 1)
                    if (char == "," || char == "}" || char == "]" || char == ":" || char == " " || char == "\t" || char == "\r") {
                        break
                    }
                    pos++
                }
                token("v", substr(line, start, pos - start))
            }
        }
    '
}

inspect_sing_box() {
    local unit_name="sing-box.service"
    local unit_config_path
    local -a config_paths=(/run/sing-box/config.json /etc/sing-box/config.json)
    local config_json
    local config_summary
    local kind field1 field2 field3 field4
    local inbound_count=0

    if ! pgrep -x sing-box >/dev/null 2>&1; then
        return 0
    fi

    print_section "sing-box"
    if have_command systemctl; then
        print_service_status "${unit_name}"
    else
        printf 'Service status: unavailable (systemctl is not installed).\n'
    fi

    if unit_config_path="$(service_config_path "${unit_name}")"; then
        config_paths=("${unit_config_path}" "${config_paths[@]}")
    fi

    if ! config_json="$(read_config_file "${config_paths[@]}")"; then
        printf 'Inbound: unavailable (%s is not readable).\n' "${config_paths[0]}"
        return 0
    fi

    config_summary="$(json_inbound_summary <<<"${config_json}")"

    if [[ -z "${config_summary}" ]]; then
        printf 'Inbound: none configured or configuration could not be read.\n'
        return 0
    fi

    while IFS=$'\t' read -r kind field1 field2 field3 field4; do
        case "${kind}" in
            inbound)
                printf 'Inbound: tag %s | type %s | listen %s | port %s\n' \
                    "$(important_value "${field1}")" \
                    "$(important_value "${field2}")" \
                    "$(important_value "${field3}")" \
                    "$(important_value "${field4}")"
                ((inbound_count += 1))
                ;;
        esac
    done <<<"${config_summary}"

    if ((inbound_count == 0)); then
        printf 'Inbound: none configured.\n'
    fi
}

print_service_status() {
    local unit_name="$1"

    printf 'Service status:\n'
    systemctl status --no-pager --full --lines=0 "${unit_name}" 2>&1 |
        grep -E 'Loaded:|Active:' |
        sed "s/active (running)/$(color_text 32 'active (running)')/" || true
}

# Extract the config file path a service passes to its daemon (-c/--config)
# from the effective (drop-in-merged) ExecStart command line.
service_config_path() {
    local unit_name="$1"
    local exec_start candidate index
    local -a argv

    have_command systemctl || return 1
    exec_start="$(
        systemctl show "${unit_name}" --property=ExecStart --value 2>/dev/null |
            sed -n 's/.*argv\[\]=//p'
    )" || exec_start=""
    exec_start="${exec_start%% \; *}"

    read -r -a argv <<<"${exec_start}"
    for ((index = 0; index < ${#argv[@]}; index += 1)); do
        case "${argv[index]}" in
            -c|--config)
                candidate="${argv[index + 1]:-}"
                ;;
            -c=*|--config=*)
                candidate="${argv[index]#*=}"
                ;;
            *)
                continue
                ;;
        esac
        if [[ "${candidate}" == /* ]]; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

read_config_file() {
    local config_path

    for config_path in "$@"; do
        if [[ -r "${config_path}" ]]; then
            cat "${config_path}"
            return 0
        fi
        if have_command sudo && sudo -n true 2>/dev/null && sudo -n cat "${config_path}" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

inspect_dae() {
    local config_path="/etc/dae/config.dae"
    local unit_config_path
    local config_summary
    local tproxy_port

    if ! pgrep -x dae >/dev/null 2>&1; then
        return 0
    fi

    print_section "dae"
    if have_command systemctl; then
        print_service_status dae.service
    else
        printf 'Service status: unavailable (systemctl is not installed).\n'
    fi

    if unit_config_path="$(service_config_path dae.service)"; then
        config_path="${unit_config_path}"
    fi

    if ! config_summary="$(read_config_file "${config_path}")"; then
        printf 'Inbound: unavailable (%s is not readable).\n' "${config_path}"
        return 0
    fi

    tproxy_port="$(awk -F: '$1 ~ /^[[:space:]]*tproxy_port[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' <<<"${config_summary}")"
    if [[ "${tproxy_port}" =~ ^[0-9]+$ ]]; then
        printf 'Inbound: tag %s | type %s | listen %s | port %s\n' \
            "$(important_value 'tproxy-port')" \
            "$(important_value 'tproxy')" \
            "$(important_value '0.0.0.0')" \
            "$(important_value "${tproxy_port}")"
    else
        printf 'Inbound: none configured.\n'
    fi
}

# Read a scalar setting (KEY: 'value') from a dae-style config.
config_scalar() {
    local content="$1"
    local key="$2"

    awk -F: -v key="${key}" '
        $1 ~ ("^[[:space:]]*" key "[[:space:]]*$") {
            value = $2
            for (i = 3; i <= NF; i++) value = value ":" $i
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
            gsub(/^[\047"]|[\047"]$/, "", value)
            print value
            exit
        }
    ' <<<"${content}"
}

# A Clash-compatible controller usually binds 0.0.0.0 to serve the LAN; the
# probe itself has to stay on loopback.
clash_api_url() {
    local controller="$1"
    local host="${controller%:*}"
    local port="${controller##*:}"

    [[ "${port}" =~ ^[0-9]+$ ]] || return 1
    case "${host}" in
        '' | 0.0.0.0 | '*') host=127.0.0.1 ;;
        ::) host='[::1]' ;;
        '['*']') ;;
        *:*) host="[${host}]" ;;
    esac
    printf 'http://%s:%s/configs\n' "${host}" "${port}"
}

# The mode is a runtime setting that changes through the API or the UI, so read
# it from the controller rather than the config's default_mode.
clash_api_mode() {
    local url="$1"
    local secret="$2"
    local output
    local -a request=(--noproxy '*' --silent --connect-timeout 1 --max-time 2)

    [[ -z "${secret}" ]] || request+=(-H "Authorization: Bearer ${secret}")
    request+=("${url}")

    output="$(curl "${request[@]}" 2>/dev/null)" || return 1
    printf '%s\n' "${output}" | tr ',' '\n' |
        sed -n 's/^[^"]*"mode"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
        sed -n '1p'
}

print_honk_mode() {
    local config_summary="$1"
    local controller=""
    local secret=""
    local url
    local mode=""

    if [[ -n "${config_summary}" ]]; then
        controller="$(config_scalar "${config_summary}" external_controller)"
        secret="$(config_scalar "${config_summary}" secret)"
    fi
    # The config is root-only on most hosts; fall back to honk-core's default
    # controller instead of dropping the line.
    controller="${controller:-127.0.0.1:9090}"

    url="$(clash_api_url "${controller}")" || true
    if [[ -n "${url}" ]]; then
        mode="$(clash_api_mode "${url}" "${secret}")" || true
    fi

    if [[ -n "${mode}" ]]; then
        printf 'Mode: %s\n' "$(important_value "${mode}")"
        return 0
    fi
    printf 'Mode: unavailable (%s did not answer).\n' "$(important_value "${controller}")"
}

# honk-core.service was renamed to honk.service: prefer the unit systemd knows,
# and guess from the process name when systemd cannot tell.
find_honk_unit() {
    local unit

    if have_command systemctl; then
        for unit in "${HONK_UNITS[@]}"; do
            if [[ "$(systemctl show "${unit}" --property=LoadState --value 2>/dev/null)" == loaded ]]; then
                printf '%s\n' "${unit}"
                return 0
            fi
        done
    fi

    if pgrep -x honk-core >/dev/null 2>&1; then
        printf '%s\n' 'honk-core.service'
    else
        printf '%s\n' 'honk.service'
    fi
}

inspect_honk_core() {
    local config_path="/etc/honk/honk-config.dae"
    local unit_name
    local unit_config_path
    local config_summary
    local tproxy_port

    if ! pgrep -x honk-core >/dev/null 2>&1 && ! pgrep -x honk >/dev/null 2>&1; then
        return 0
    fi

    unit_name="$(find_honk_unit)"

    print_section "${unit_name%.service}"
    if have_command systemctl; then
        print_service_status "${unit_name}"
    else
        printf 'Service status: unavailable (systemctl is not installed).\n'
    fi

    if unit_config_path="$(service_config_path "${unit_name}")"; then
        config_path="${unit_config_path}"
    fi

    if ! config_summary="$(read_config_file "${config_path}")"; then
        printf 'Inbound: unavailable (%s is not readable).\n' "${config_path}"
        config_summary=""
    fi

    tproxy_port=""
    if [[ -n "${config_summary}" ]]; then
        tproxy_port="$(awk -F: '$1 ~ /^[[:space:]]*tproxy_port[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' <<<"${config_summary}")"
    fi
    if [[ "${tproxy_port}" =~ ^[0-9]+$ ]]; then
        printf 'Inbound: tag %s | type %s | listen %s | port %s\n' \
            "$(important_value 'tproxy-port')" \
            "$(important_value 'tproxy')" \
            "$(important_value '0.0.0.0')" \
            "$(important_value "${tproxy_port}")"
    elif [[ -n "${config_summary}" ]]; then
        printf 'Inbound: none configured.\n'
    fi

    print_honk_mode "${config_summary}"
}

inspect_mihomo() {
    local config_path="/run/mihomo/config.yaml"
    local config_summary
    local bind_address
    local controller

    if ! pgrep -x mihomo >/dev/null 2>&1; then
        return 0
    fi

    print_section "mihomo"
    if have_command systemctl; then
        print_service_status mihomo.service
    else
        printf 'Service status: unavailable (systemctl is not installed).\n'
    fi

    if ! config_summary="$(read_config_file "${config_path}" /etc/mihomo/config.yaml /var/lib/mihomo/config.yaml)"; then
        printf 'Inbound: unavailable (%s is not readable).\n' "${config_path}"
        return 0
    fi

    bind_address="$(awk -F: '$1 ~ /^bind-address[[:space:]]*$/ {gsub(/[[:space:]"]/, "", $2); print $2; exit}' <<<"${config_summary}")"
    bind_address="${bind_address:-0.0.0.0}"
    while IFS=$'\t' read -r kind port; do
        [[ -n "${kind}" && -n "${port}" ]] || continue
        case "${kind}" in
            port) type=http ;;
            socks-port) type=socks ;;
            redir-port) type=redir ;;
            mixed-port) type=mixed ;;
            tproxy-port) type=tproxy ;;
            *) continue ;;
        esac
        printf 'Inbound: tag %s | type %s | listen %s | port %s\n' \
            "$(important_value "${kind}")" \
            "$(important_value "${type}")" \
            "$(important_value "${bind_address}")" \
            "$(important_value "${port}")"
    done < <(awk -F: '/^(port|socks-port|redir-port|mixed-port|tproxy-port)[[:space:]]*:/ {key=$1; gsub(/[[:space:]]/, "", key); value=$2; gsub(/[[:space:]]/, "", value); print key "\t" value}' <<<"${config_summary}")

    controller="$(awk -F: '$1 ~ /^external-controller[[:space:]]*$/ {
        value=$2
        for (i = 3; i <= NF; i++) value=value ":" $i
        sub(/^[[:space:]]*/, "", value)
        gsub(/"/, "", value)
        gsub(/\047/, "", value)
        port=value
        sub(/^.*:/, "", port)
        if (port ~ /^[0-9]+$/) {
            host=substr(value, 1, length(value)-length(port)-1)
            printf "%s\t%s\n", host, port
        }
        exit
    }' <<<"${config_summary}")"
    if [[ -n "${controller}" ]]; then
        printf 'Controller: listen %s | port %s\n' \
            "$(important_value "${controller%$'\t'*}")" \
            "$(important_value "${controller#*$'\t'}")"
    fi
}

print_summary() {
    local winner
    local winner_interface=""
    local alternative
    local interface_name
    local icmp_result
    local tested_count=0
    local passed_count=0
    local failed_count=0

    print_section "Diagnosis"

    icmp_result="$(map_get ICMP_RESULT_NAMES ICMP_RESULT_VALUES "${REQUIRED_ICMP_TARGET}" || true)"
    winner="$(find_winning_route || true)"
    [[ -z "${winner}" ]] || winner_interface="$(route_device "${winner}")"
    if [[ -n "${winner_interface}" && "$(map_get HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${winner_interface}" || true)" == fail ]]; then
        for alternative in "${INTERFACES[@]}"; do
            if [[ "$(map_get HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${alternative}" || true)" == pass ]]; then
                printf '%s: Default route %s fails; %s works.\n' \
                    "$(status_label FAIL)" \
                    "$(important_value "${winner_interface}")" \
                    "$(important_value "${alternative}")"
                printf 'Next: check cable, switch port, VLAN, DHCP, or gateway policy for %s.\n' \
                    "$(important_value "${winner_interface}")"
                verbose_printf 'Impact: software bound to the auto-detected default interface can lose connectivity.\n'
                return 0
            fi
        done
    fi

    for interface_name in "${INTERFACES[@]}"; do
        local result
        result="$(map_get HTTPS_RESULT_NAMES HTTPS_RESULT_VALUES "${interface_name}" || true)"
        if [[ -n "${result}" ]]; then
            ((tested_count += 1))
        fi
        if [[ "${result}" == pass ]]; then
            ((passed_count += 1))
        elif [[ "${result}" == fail ]]; then
            ((failed_count += 1))
        fi
    done
    if [[ "${icmp_result}" == fail ]]; then
        printf '%s: ICMP %s failed; the direct path to AliDNS is down.\n' \
            "$(status_label FAIL)" \
            "$(important_value "${REQUIRED_ICMP_TARGET}")"
        return 0
    fi

    if ((${#DNS_POISON_TARGETS[@]} > 0)); then
        printf '%s: DNS answers look poisoned for %s; the resolver cannot be trusted.\n' \
            "$(status_label FAIL)" \
            "$(important_value "${DNS_POISON_TARGETS[*]}")"
        return 0
    fi

    # One interface whose four sites all answered is enough to call the host
    # online; the failures stay visible on their own lines above.
    if ((passed_count > 0)); then
        printf '%s: %s of %s tested interface path(s) work.\n' \
            "$(status_label PASS)" "${passed_count}" "${tested_count}"
        verbose_printf 'Automatic interface selection still follows the lowest route metric.\n'
        return 0
    fi

    if ((failed_count > 0)); then
        printf '%s: One or more interface paths failed; review the lines above.\n' "$(status_label FAIL)"
    else
        printf '%s: Review the WARN lines above.\n' "$(status_label WARN)"
    fi
}

main() {
    local interface_name
    local target

    init_output
    parse_args "$@"
    require_commands
    collect_default_routes
    discover_interfaces

    verbose_printf 'Network diagnostics started (read-only).\n'
    print_default_routes

    for interface_name in "${INTERFACES[@]}"; do
        print_section "Interface ${interface_name}"
        print_interface_details "${interface_name}"
    done

    print_section "Direct DNS ping"
    for target in "${DIRECT_DNS_SERVERS[@]}"; do
        probe_direct_ping "${target}" || true
    done

    print_section "DNS resolution"
    for target in "${TEST_SITES[@]}"; do
        probe_dns "${target}" || true
    done

    for interface_name in "${INTERFACES[@]}"; do
        print_section "HTTPS via ${interface_name}"
        for target in "${TEST_SITES[@]}"; do
            probe_https "${interface_name}" "${target}" || true
        done
    done

    check_shared_networks
    inspect_sing_box
    inspect_dae
    inspect_honk_core
    inspect_mihomo
    print_summary

    verbose_printf '\nNetwork diagnostics completed.\n'
}

if [[ "${NETWORK_DIAG_SOURCE_ONLY:-0}" != 1 ]]; then
    main "$@"
fi
