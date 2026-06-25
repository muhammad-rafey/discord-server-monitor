#!/usr/bin/env bash
#
# server-monitor — lightweight server health watchdog with Discord alerts.
#
# Samples temperature, memory and CPU every CHECK_INTERVAL seconds and posts a
# rich Discord embed when any of these are breached:
#   • temperature  >= TEMP_THRESHOLD (°C)
#   • memory usage  > RAM_THRESHOLD (%)
#   • CPU usage    >= CPU_THRESHOLD (%) sustained for >= CPU_SUSTAIN_SECONDS
#
# Each alert summarises the live metrics and the top processes by CPU and RAM.
#
# Usage:
#   monitor.sh          run the watchdog loop (default; used by systemd/cron)
#   monitor.sh once     run a single check and exit (for testing thresholds)
#   monitor.sh test     post a test embed to Discord to verify the webhook
#   monitor.sh ip       post the current public/local IP to the network channel
#
set -uo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${MONITOR_CONFIG:-$SCRIPT_DIR/config.env}"
if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

# Defaults — every value below can be overridden in config.env or the environment.
DISCORD_WEBHOOK_URL="${DISCORD_WEBHOOK_URL:-}"     # paste your webhook here later
CHECK_INTERVAL="${CHECK_INTERVAL:-5}"              # seconds between samples
TEMP_THRESHOLD="${TEMP_THRESHOLD:-65}"             # °C
RAM_THRESHOLD="${RAM_THRESHOLD:-80}"               # percent
CPU_THRESHOLD="${CPU_THRESHOLD:-99}"               # percent treated as "100%"
CPU_SUSTAIN_SECONDS="${CPU_SUSTAIN_SECONDS:-20}"   # CPU must stay high this long
ALERT_COOLDOWN="${ALERT_COOLDOWN:-300}"            # seconds between repeat alerts
TOP_N="${TOP_N:-5}"                                # processes to list per table
NOTIFY_ON_START="${NOTIFY_ON_START:-true}"         # announce when the watchdog boots
NOTIFY_ON_RECOVERY="${NOTIFY_ON_RECOVERY:-true}"   # announce when metrics recover
HOSTNAME_LABEL="${HOSTNAME_LABEL:-$(hostname)}"
LOG_FILE="${LOG_FILE:-}"                           # empty => log to stdout (journald)

# Network / IP notifications.
IP_WEBHOOK_URL="${IP_WEBHOOK_URL:-$DISCORD_WEBHOOK_URL}"  # separate channel; falls back to main
NOTIFY_IP="${NOTIFY_IP:-true}"                     # announce restarts and IP changes
IP_CHECK_INTERVAL="${IP_CHECK_INTERVAL:-300}"      # seconds between public-IP checks
LOCK_FILE="${LOCK_FILE:-/run/server-monitor.lock}" # single-instance lock file

# Force deterministic number formatting and codepoint-aware text handling,
# independent of whatever locale systemd/cron hands us. C.UTF-8 keeps '.' as the
# decimal separator (correct printf/awk number parsing) AND makes awk substr cut
# on runes rather than bytes (no garbled multibyte process names).
if locale -a 2>/dev/null | grep -qix 'C.utf8'; then
    export LC_ALL=C.UTF-8
elif locale -a 2>/dev/null | grep -qix 'en_US.utf8'; then
    export LC_ALL=en_US.UTF-8
else
    export LC_NUMERIC=C
fi

# Discord embed accent colours (decimal RGB).
readonly COLOR_ALERT=15158332   # red    #E74C3C
readonly COLOR_OK=3066993       # green  #2ECC71
readonly COLOR_INFO=3447003     # blue   #3498DB
readonly COLOR_WARN=15105570    # orange #E67E22

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
log() {
    local ts; ts=$(date '+%Y-%m-%d %H:%M:%S')
    if [[ -n "${LOG_FILE:-}" ]]; then
        echo "[$ts] $*" >> "$LOG_FILE"
    else
        echo "[$ts] $*"
    fi
}

# ---------------------------------------------------------------------------
# Metric collection
# ---------------------------------------------------------------------------

# Echo "<total> <idle>" jiffies from /proc/stat (idle includes iowait).
read_cpu_snapshot() {
    local cpu user nice system idle iowait irq softirq steal rest
    read -r cpu user nice system idle iowait irq softirq steal rest < /proc/stat
    echo "$(( user + nice + system + idle + iowait + irq + softirq + steal )) $(( idle + iowait ))"
}

# Integer CPU%% busy over the interval defined by two snapshots.
calc_cpu_usage() {
    local prev_total="$1" prev_idle="$2" cur_total="$3" cur_idle="$4"
    local dt=$(( cur_total - prev_total ))
    local di=$(( cur_idle - prev_idle ))
    if (( dt <= 0 )); then echo 0; return; fi
    local usage=$(( (100 * (dt - di)) / dt ))
    (( usage < 0 )) && usage=0
    (( usage > 100 )) && usage=100
    echo "$usage"
}

# Echo the CPU/board temperature in whole °C, or empty string if unreadable.
# Deliberately restricted to CPU-package and board sensors: a global max would
# let an NVMe/WiFi/GPU sensor (routinely 60-80°C) raise false heat alerts.
read_temperature() {
    local val=""
    if command -v sensors >/dev/null 2>&1; then
        # Track the current chip header; prefer CPU chips, fall back to acpitz.
        val=$(sensors -u 2>/dev/null | awk '
            /^[^[:space:]].*-/ { chip=$0 }
            /temp[0-9]+_input:/ {
                v=$2+0
                if (chip ~ /^(coretemp|k10temp|k8temp|zenpower|cpu_thermal)/) { if (v>cpu) cpu=v }
                else if (chip ~ /^acpitz/)                                    { if (v>acpi) acpi=v }
            }
            END { if (cpu>0) printf "%.0f", cpu; else if (acpi>0) printf "%.0f", acpi }')
        [[ -n "$val" ]] && { echo "$val"; return 0; }
    fi
    # Fallback: kernel thermal zones (millidegrees), filtered to CPU/board zones.
    local max="" f raw c ztype
    for f in /sys/class/thermal/thermal_zone*/temp; do
        [[ -r "$f" ]] || continue
        ztype=$(<"${f%/temp}/type" 2>/dev/null)
        case "$ztype" in
            x86_pkg_temp|coretemp|cpu*|*-thermal|soc*|acpitz) ;;   # accept CPU/board
            *) continue ;;                                          # skip nvme/battery/wifi/...
        esac
        raw=$(<"$f"); [[ "$raw" =~ ^-?[0-9]+$ ]] || continue
        c=$(( raw / 1000 ))
        if (( c > 0 && c < 150 )); then
            if [[ -z "$max" ]] || (( c > max )); then max=$c; fi
        fi
    done
    [[ -n "$max" ]] && { echo "$max"; return 0; }
    echo ""
    return 1
}

# Echo "<percent> <used_kb> <total_kb>".
read_ram_usage() {
    local total avail
    total=$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo)
    avail=$(awk '/^MemAvailable:/{print $2; exit}' /proc/meminfo)
    if [[ -z "${avail:-}" ]]; then
        # Pre-3.14 kernels lack MemAvailable; approximate it.
        avail=$(awk '/^MemFree:|^Buffers:|^Cached:/{s+=$2} END{print s}' /proc/meminfo)
    fi
    (( total > 0 )) || { echo "0 0 0"; return; }
    local used=$(( total - avail ))
    # Round to nearest (not floor) so the strict ">" threshold trips faithfully.
    echo "$(( (100 * used + total / 2) / total )) $used $total"
}

# Render the top TOP_N processes for a ps sort key (-%cpu or -%mem) as a table.
# Note: ps %cpu is a LIFETIME average — fine for the RAM table, but misleading
# for "what is burning CPU right now"; format_cpu_proc_table handles that.
format_proc_table() {
    local sort_key="$1"
    {
        printf '%-7s %-16s %6s %6s\n' "PID" "COMMAND" "CPU%" "MEM%"
        ps -eo pid=,comm=,pcpu=,pmem= --sort="$sort_key" 2>/dev/null \
            | head -n "$TOP_N" \
            | awk '{ printf "%-7s %-16s %6s %6s\n", $1, substr($2,1,16), $3, $4 }'
    }
}

# Top TOP_N processes by CURRENT (interval) CPU%, so the table matches the
# headline CPU figure instead of ps's since-boot average. Uses top's second
# sample; falls back to ps if top is unavailable or yields nothing.
format_cpu_proc_table() {
    local rows=""
    if command -v top >/dev/null 2>&1; then
        rows=$(top -bn2 -d 0.3 2>/dev/null | awk -v n="$TOP_N" '
            /^[[:space:]]*PID[[:space:]]/ { blk++; next }            # header of each sample
            blk==2 && NF>=12 && $1 ~ /^[0-9]+$/ {                    # data rows of 2nd sample
                printf "%-7s %-16s %6s %6s\n", $1, substr($12,1,16), $9, $10
                if (++c >= n) exit
            }')
    fi
    printf '%-7s %-16s %6s %6s\n' "PID" "COMMAND" "CPU%" "MEM%"
    if [[ -n "$rows" ]]; then
        printf '%s\n' "$rows"
    else
        ps -eo pid=,comm=,pcpu=,pmem= --sort=-%cpu 2>/dev/null \
            | head -n "$TOP_N" \
            | awk '{ printf "%-7s %-16s %6s %6s\n", $1, substr($2,1,16), $3, $4 }'
    fi
}

# ---------------------------------------------------------------------------
# Discord delivery
# ---------------------------------------------------------------------------

# POST a JSON payload to the webhook (retries on transient failures).
post_discord() {
    local payload="$1"
    local webhook="${2:-${DISCORD_WEBHOOK_URL:-}}"
    if [[ -z "$webhook" ]]; then
        log "webhook not configured — message not delivered. Payload:"
        log "$payload"
        return 0
    fi
    local attempt http err
    # Send curl's diagnostics to LOG_FILE if set, else discard them. (Never use
    # /dev/stderr here: under systemd fd 2 is a socket and opening it for append
    # fails, which would abort the command before curl ever runs.)
    err="/dev/null"; [[ -n "${LOG_FILE:-}" ]] && err="$LOG_FILE"
    # No -f: with --fail curl prints nothing and exits 22 on HTTP>=400, so every
    # 429/4xx/5xx would collapse to "000" and the rate-limit backoff below would
    # never run. Without it we capture the real status; transport errors still 000.
    for attempt in 1 2 3; do
        http=$(curl -sS -o /dev/null -w '%{http_code}' \
            --connect-timeout 5 --max-time 12 \
            -H 'Content-Type: application/json' \
            -X POST --data-binary "$payload" \
            "$webhook" 2>>"$err") || http="000"
        case "$http" in
            200|204) return 0 ;;
            429)     sleep 2 ;;   # rate limited — back off
            *)       sleep 1 ;;
        esac
    done
    log "Discord delivery failed after 3 attempts (last HTTP ${http:-?})"
    return 1
}

# Build a full metric embed and post it.
# Args: color title description temp cpu cpu_dur mem_pct mem_used_kb mem_total_kb
build_and_post() {
    local color="$1" title="$2" description="$3"
    local temp="$4" cpu="$5" cpu_dur="$6" mem_pct="$7" mem_used="$8" mem_total="$9"
    local bt='`'
    local fence; fence=$'```'

    local temp_val
    if [[ -n "$temp" ]]; then
        temp_val="${bt}${temp} °C${bt} · limit ${TEMP_THRESHOLD} °C"
    else
        temp_val="${bt}N/A${bt}"
    fi

    local used_gb total_gb
    used_gb=$(awk -v k="$mem_used" 'BEGIN{printf "%.1f", k/1048576}')
    total_gb=$(awk -v k="$mem_total" 'BEGIN{printf "%.1f", k/1048576}')
    local ram_val="${bt}${mem_pct}%${bt} · ${used_gb}/${total_gb} GB · limit ${RAM_THRESHOLD}%"

    local cpu_val="${bt}${cpu}%${bt}"
    (( cpu_dur >= 0 )) && cpu_val+=" · sustained ${cpu_dur}s"

    local load_val uptime_val host_val
    load_val="${bt}$(awk '{print $1", "$2", "$3}' /proc/loadavg)${bt}"
    uptime_val=$(uptime -p 2>/dev/null | sed 's/^up //')
    [[ -z "$uptime_val" ]] && uptime_val=$(awk '{d=int($1/86400);h=int(($1%86400)/3600);m=int(($1%3600)/60);printf "%dd %dh %dm",d,h,m}' /proc/uptime)
    host_val="${bt}${HOSTNAME_LABEL}${bt}"

    local cpu_block mem_block
    cpu_block="${fence}"$'\n'"$(format_cpu_proc_table)"$'\n'"${fence}"
    mem_block="${fence}"$'\n'"$(format_proc_table -%mem)"$'\n'"${fence}"

    local ts; ts=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
    local footer="Server Monitor · ${HOSTNAME_LABEL}"

    local payload
    payload=$(jq -n \
        --arg user "Server Monitor" \
        --arg title "$title" \
        --arg desc "$description" \
        --argjson color "$color" \
        --arg tval "$temp_val" --arg rval "$ram_val" --arg cval "$cpu_val" \
        --arg lval "$load_val" --arg uval "$uptime_val" --arg hval "$host_val" \
        --arg cpublock "$cpu_block" --arg memblock "$mem_block" \
        --arg footer "$footer" --arg ts "$ts" \
        '{
          username: $user,
          embeds: [{
            title: $title,
            description: $desc,
            color: $color,
            fields: [
              { name: "🌡️ Temperature", value: $tval, inline: true },
              { name: "🧠 Memory",       value: $rval, inline: true },
              { name: "⚙️ CPU",          value: $cval, inline: true },
              { name: "📈 Load average", value: $lval, inline: true },
              { name: "⏱️ Uptime",       value: $uval, inline: true },
              { name: "🖥️ Host",         value: $hval, inline: true },
              { name: "🔥 Top processes by CPU", value: $cpublock, inline: false },
              { name: "💾 Top processes by RAM", value: $memblock, inline: false }
            ],
            footer: { text: $footer },
            timestamp: $ts
          }]
        }')

    post_discord "$payload"
}

send_alert() {  # temp cpu cpu_dur mem_pct mem_used mem_total description
    build_and_post "$COLOR_ALERT" "🚨  Server Health Alert" "$7" "$1" "$2" "$3" "$4" "$5" "$6"
    log "ALERT: $(echo "$7" | tr '\n' '|' | sed 's/|*$//')"
}

send_recovery() {  # temp cpu mem_pct mem_used mem_total
    build_and_post "$COLOR_OK" "✅  Server Recovered" \
        "All monitored metrics are back within their thresholds." \
        "$1" "$2" -1 "$3" "$4" "$5"
    log "RECOVERY: metrics back to normal"
}

send_startup() {
    local desc
    desc=$(printf '%s\n' \
        "Watchdog is online and sampling every **${CHECK_INTERVAL}s**." \
        "" \
        "**Thresholds**" \
        "🌡️ Temperature ≥ **${TEMP_THRESHOLD} °C**" \
        "🧠 Memory > **${RAM_THRESHOLD}%**" \
        "⚙️ CPU ≥ **${CPU_THRESHOLD}%** for ≥ **${CPU_SUSTAIN_SECONDS}s**")
    local ts; ts=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
    local payload
    payload=$(jq -n \
        --arg title "🔌  Server Monitor Started" \
        --arg desc "$desc" \
        --argjson color "$COLOR_INFO" \
        --arg footer "Server Monitor · ${HOSTNAME_LABEL}" \
        --arg ts "$ts" \
        '{ username: "Server Monitor",
           embeds: [{ title: $title, description: $desc, color: $color,
                      footer: { text: $footer }, timestamp: $ts }] }')
    post_discord "$payload"
    log "startup notice sent"
}

send_test() {
    log "sending Discord test message..."
    local p_total p_idle c_total c_idle cpu temp mem_pct mem_used mem_total
    read -r p_total p_idle <<<"$(read_cpu_snapshot)"
    sleep 1
    read -r c_total c_idle <<<"$(read_cpu_snapshot)"
    cpu=$(calc_cpu_usage "$p_total" "$p_idle" "$c_total" "$c_idle")
    temp=$(read_temperature)
    read -r mem_pct mem_used mem_total <<<"$(read_ram_usage)"
    build_and_post "$COLOR_INFO" "🧪  Monitor Test" \
        "Test message from **server-monitor** — if you can read this, the webhook works. Live readings below." \
        "$temp" "$cpu" -1 "$mem_pct" "$mem_used" "$mem_total"
    if [[ "$NOTIFY_IP" == true ]]; then
        send_ip_online "$(read_public_ip)" "$(read_local_ip)"
    fi
}

# ---------------------------------------------------------------------------
# Network / IP detection
# ---------------------------------------------------------------------------

# Echo this host's public IPv4 (best-effort across providers), or empty string.
read_public_ip() {
    local ip src
    for src in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
        ip=$(curl -fsS --max-time 4 "$src" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            echo "$ip"; return 0
        fi
    done
    echo ""
    return 1
}

# Echo this host's primary local IPv4 (source address of the default route).
read_local_ip() {
    local ip
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    [[ -z "$ip" ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    echo "$ip"
}

# Build and post a network/IP embed.
# Args: webhook color title description public_ip local_ip
build_ip_embed() {
    local webhook="$1" color="$2" title="$3" description="$4" public_ip="$5" local_ip="$6"
    local bt='`'
    local all_ips uptime_val ts
    all_ips=$(hostname -I 2>/dev/null | sed 's/[[:space:]]\+/, /g; s/, *$//')
    [[ -z "$all_ips" ]] && all_ips="n/a"
    uptime_val=$(uptime -p 2>/dev/null | sed 's/^up //')
    [[ -z "$uptime_val" ]] && uptime_val=$(awk '{d=int($1/86400);h=int(($1%86400)/3600);m=int(($1%3600)/60);printf "%dd %dh %dm",d,h,m}' /proc/uptime)
    ts=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)

    local payload
    payload=$(jq -n \
        --arg user "Server Monitor" \
        --arg title "$title" --arg desc "$description" --argjson color "$color" \
        --arg pub "${bt}${public_ip:-unknown}${bt}" \
        --arg loc "${bt}${local_ip:-unknown}${bt}" \
        --arg all "${bt}${all_ips}${bt}" \
        --arg host "${bt}${HOSTNAME_LABEL}${bt}" \
        --arg up "$uptime_val" \
        --arg footer "Server Monitor · ${HOSTNAME_LABEL}" --arg ts "$ts" \
        '{
          username: $user,
          embeds: [{
            title: $title, description: $desc, color: $color,
            fields: [
              { name: "🌍 Public IP",     value: $pub,  inline: true },
              { name: "🏠 Local IP",      value: $loc,  inline: true },
              { name: "⏱️ Uptime",        value: $up,   inline: true },
              { name: "🖥️ Host",          value: $host, inline: true },
              { name: "🧮 All addresses", value: $all,  inline: false }
            ],
            footer: { text: $footer }, timestamp: $ts
          }]
        }')
    post_discord "$payload" "$webhook"
}

send_ip_online() {  # public_ip local_ip
    build_ip_embed "$IP_WEBHOOK_URL" "$COLOR_INFO" "🔄  Server Online" \
        "The server just booted and reconnected. Current network addresses are below." \
        "$1" "$2"
    log "IP online notice: public=${1:-?} local=${2:-?}"
}

send_ip_change() {  # old_pub new_pub old_loc new_loc
    local desc=""
    [[ "$1" != "$2" ]] && desc+="🌍 Public IP: ${1:-none} → **${2:-unknown}**"$'\n'
    [[ "$3" != "$4" ]] && desc+="🏠 Local IP: ${3:-none} → **${4:-unknown}**"$'\n'
    [[ -z "$desc" ]] && desc="Network addresses updated."
    build_ip_embed "$IP_WEBHOOK_URL" "$COLOR_WARN" "🌐  IP Address Changed" "$desc" "$2" "$4"
    log "IP change: public ${1:-?}->${2:-?} local ${3:-?}->${4:-?}"
}

# ---------------------------------------------------------------------------
# Evaluation
# ---------------------------------------------------------------------------

# State carried across iterations.
prev_total=0
prev_idle=0
cpu_high_since=0
last_alert_epoch=0
last_active_key=""
was_active=false
last_ip_check_epoch=0
last_public_ip=""
last_local_ip=""

do_check() {
    local now; now=$(date +%s)

    # CPU usage over the interval since the previous snapshot.
    local cur_total cur_idle cpu
    read -r cur_total cur_idle <<<"$(read_cpu_snapshot)"
    cpu=$(calc_cpu_usage "$prev_total" "$prev_idle" "$cur_total" "$cur_idle")
    prev_total=$cur_total; prev_idle=$cur_idle

    local temp; temp=$(read_temperature)
    local mem_pct mem_used mem_total
    read -r mem_pct mem_used mem_total <<<"$(read_ram_usage)"

    local description="" active_key="" cpu_dur=-1 any_breach=0

    if [[ -n "$temp" ]] && (( temp >= TEMP_THRESHOLD )); then
        description+="🌡️ Temperature **${temp} °C** reached the limit (≥ ${TEMP_THRESHOLD} °C)"$'\n'
        active_key+="T"; any_breach=1
    fi

    if (( mem_pct > RAM_THRESHOLD )); then
        description+="🧠 Memory usage **${mem_pct}%** exceeded the limit (> ${RAM_THRESHOLD}%)"$'\n'
        active_key+="R"; any_breach=1
    fi

    if (( cpu >= CPU_THRESHOLD )); then
        any_breach=1                       # over threshold counts as a breach even mid-ramp
        (( cpu_high_since == 0 )) && cpu_high_since=$now
        local held=$(( now - cpu_high_since ))
        if (( held >= CPU_SUSTAIN_SECONDS )); then
            description+="⚙️ CPU pinned at **${cpu}%** for **${held}s** (≥ ${CPU_SUSTAIN_SECONDS}s)"$'\n'
            active_key+="C"
            cpu_dur=$held
        fi
    else
        cpu_high_since=0
    fi

    if [[ -n "$active_key" ]]; then
        # Re-arm the cooldown only for genuinely NEW breaches. A condition merely
        # clearing while another persists must NOT bypass the cooldown (else a
        # metric flapping around its threshold would alert every interval).
        local new_keys="" k
        for k in T R C; do
            [[ "$active_key" == *"$k"* && "$last_active_key" != *"$k"* ]] && new_keys+="$k"
        done
        if [[ -n "$new_keys" ]] || (( now - last_alert_epoch >= ALERT_COOLDOWN )); then
            send_alert "$temp" "$cpu" "$cpu_dur" "$mem_pct" "$mem_used" "$mem_total" "$description"
            last_alert_epoch=$now
        fi
        last_active_key="$active_key"
        was_active=true
    elif (( any_breach == 0 )); then
        # Truly nothing is breaching — safe to announce a genuine recovery.
        if [[ "$was_active" == true && "$NOTIFY_ON_RECOVERY" == true ]]; then
            send_recovery "$temp" "$cpu" "$mem_pct" "$mem_used" "$mem_total"
        fi
        was_active=false
        last_active_key=""
        last_alert_epoch=0
    fi
    # else: a breach is pending (e.g. CPU over threshold but not yet sustained) —
    # hold state and do NOT emit a premature "Server Recovered" all-clear.
}

# Periodically re-check IPs and announce any change (rate-limited by IP_CHECK_INTERVAL).
maybe_check_ip() {
    [[ "$NOTIFY_IP" == true ]] || return 0
    local now; now=$(date +%s)
    (( now - last_ip_check_epoch < IP_CHECK_INTERVAL )) && return 0
    last_ip_check_epoch=$now

    local pub loc
    pub=$(read_public_ip)
    loc=$(read_local_ip)
    # A failed public lookup returns empty — keep the last known value rather than
    # reporting a spurious "changed to unknown".
    [[ -z "$pub" ]] && pub=$last_public_ip

    if [[ "$pub" != "$last_public_ip" || "$loc" != "$last_local_ip" ]]; then
        send_ip_change "$last_public_ip" "$pub" "$last_local_ip" "$loc"
        last_public_ip=$pub
        last_local_ip=$loc
    fi
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
require_tools() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    command -v jq   >/dev/null 2>&1 || missing+=("jq")
    if (( ${#missing[@]} > 0 )); then
        log "FATAL: missing required tools: ${missing[*]} (install them and retry)"
        exit 1
    fi
}

# Normalise operator-supplied numbers; fall back safely; clamp TOP_N so a
# process-table field can never exceed Discord's 1024-char limit.
validate_config() {
    local pair name fallback
    for pair in CHECK_INTERVAL:5 TEMP_THRESHOLD:65 RAM_THRESHOLD:80 CPU_THRESHOLD:99 \
                CPU_SUSTAIN_SECONDS:20 ALERT_COOLDOWN:300 TOP_N:5 IP_CHECK_INTERVAL:300; do
        name="${pair%%:*}"; fallback="${pair##*:}"
        if ! [[ "${!name}" =~ ^[0-9]+$ ]]; then
            log "WARN: $name='${!name}' is not a non-negative integer; using $fallback"
            printf -v "$name" '%s' "$fallback"
        fi
    done
    (( CHECK_INTERVAL >= 1 )) || CHECK_INTERVAL=5
    (( TOP_N >= 1 )) || TOP_N=1
    if (( TOP_N > 20 )); then log "WARN: TOP_N capped at 20 (Discord field limit)"; TOP_N=20; fi
}

# Make the loop's sleep interruptible: a foreground `sleep` defers the TERM/INT
# trap until it returns, delaying clean shutdown. Running it backgrounded and
# wait-ing lets the trap fire immediately and kill the in-flight sleep.
_sleep_pid=""
trap 'log "server-monitor stopping"; [[ -n "$_sleep_pid" ]] && kill "$_sleep_pid" 2>/dev/null; exit 0' TERM INT

require_tools
validate_config

case "${1:-run}" in
    test)
        send_test
        ;;
    once)
        read -r prev_total prev_idle <<<"$(read_cpu_snapshot)"
        log "running a single check (interval ${CHECK_INTERVAL}s)..."
        sleep "$CHECK_INTERVAL"
        do_check
        ;;
    ip)
        send_ip_online "$(read_public_ip)" "$(read_local_ip)"
        ;;
    run|*)
        # Single-instance guard: never let two daemons run at once (e.g. the
        # systemd unit plus a stray cron @reboot). flock is held for our lifetime.
        if command -v flock >/dev/null 2>&1 && exec {LOCK_FD}>"$LOCK_FILE" 2>/dev/null; then
            if ! flock -n "$LOCK_FD"; then
                log "another server-monitor instance is already running ($LOCK_FILE) — exiting"
                exit 0
            fi
        fi
        log "server-monitor starting — interval=${CHECK_INTERVAL}s temp≥${TEMP_THRESHOLD}°C ram>${RAM_THRESHOLD}% cpu≥${CPU_THRESHOLD}%/${CPU_SUSTAIN_SECONDS}s"
        [[ "$NOTIFY_ON_START" == true ]] && send_startup
        if [[ "$NOTIFY_IP" == true ]]; then
            last_public_ip=$(read_public_ip)
            last_local_ip=$(read_local_ip)
            send_ip_online "$last_public_ip" "$last_local_ip"
            last_ip_check_epoch=$(date +%s)
        fi
        read -r prev_total prev_idle <<<"$(read_cpu_snapshot)"
        while true; do
            sleep "$CHECK_INTERVAL" & _sleep_pid=$!
            wait "$_sleep_pid"
            do_check
            maybe_check_ip
        done
        ;;
esac
