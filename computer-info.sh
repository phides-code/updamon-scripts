#!/bin/bash
# Shared host inventory collection, payload, secrets, and HTTP helpers.
# Source this file from a command script. Do not run it.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "Error: source computer-info.sh from a command script; do not run it" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECRETS_FILE="${SECRETS_FILE:-$SCRIPT_DIR/secrets.env}"

HEADER_CONTENT_TYPE="Content-Type: application/json"
HEADER_ADMIN_KEY_NAME="x-admin-key"
API_PATH="/computers"

# Used only to discover the primary outbound IPv4 address.
PROBE_IP="1.1.1.1"

DMI_ID_DIR="${DMI_ID_DIR:-/sys/devices/virtual/dmi/id}"

# Common retail disk capacities. Above 512 GB we report in TB.
MARKETING_STORAGE_GB="0 8 16 20 32 64 120 128 240 250 256 480 500 512"
MARKETING_STORAGE_TB="1 2 4 8"
# Midpoint between 512 GB and 1 TB when choosing unit.
STORAGE_TB_THRESHOLD_GB=750

# ---------------------------------------------------------------------------
# Plumbing
# ---------------------------------------------------------------------------

die() {
    echo "Error: $*" >&2
    exit 1
}

require() {
    local value="$1"
    local message="$2"
    [[ -n "$value" ]] || die "$message"
}

trim() {
    local value="${1:-}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s\n' "$value"
}

join_by() {
    local sep="$1"
    shift
    local first=1 part
    for part in "$@"; do
        if (( first )); then
            first=0
        else
            printf '%s' "$sep"
        fi
        printf '%s' "$part"
    done
    printf '\n'
}

usage() {
    echo "Usage: $0 [-test]" >&2
    exit 1
}

parse_args() {
    test_mode=0
    if [[ "${1:-}" == "-test" ]]; then
        test_mode=1
    elif [[ $# -gt 0 ]]; then
        usage
    fi
}

load_secrets() {
    [[ -r "$SECRETS_FILE" ]] || die "secrets file not readable: $SECRETS_FILE"
    set -a
    # shellcheck source=/dev/null
    source "$SECRETS_FILE"
    set +a

    require "${URL:-}" "URL must be set in $SECRETS_FILE"
    require "${X_ADMIN_KEY:-}" "X_ADMIN_KEY must be set in $SECRETS_FILE"
    # Base URL from secrets may include a trailing slash; API_PATH is absolute.
    ENDPOINT="${URL%/}${API_PATH}"
}

# ---------------------------------------------------------------------------
# DMI / model
# ---------------------------------------------------------------------------

# Reject OEM placeholders and bare revisions like "1.0" / "01".
is_usable_dmi() {
    local v
    v="$(trim "${1:-}")"
    case "${v,,}" in
        "" | "none" | "default string" | "to be filled by o.e.m." | \
        "system product name" | "system version" | "not specified" | "not applicable")
            return 1
            ;;
    esac
    if [[ "$v" =~ ^[0-9]+([.][0-9]+)*$ ]]; then
        return 1
    fi
    return 0
}

# BIOS-style revisions (e.g. Acer product_version "V1.07"), not product names.
is_version_like_dmi() {
    local v
    v="$(trim "${1:-}")"
    [[ "$v" =~ ^[Vv][0-9]+([.][0-9]+)*$ ]]
}

read_dmi_field() {
    local field="$1"
    local value=""
    if [[ -r "${DMI_ID_DIR}/${field}" ]]; then
        value="$(cat "${DMI_ID_DIR}/${field}" 2>/dev/null || true)"
    fi
    trim "$value"
}

# Prefer marketing names (Lenovo product_version) over MTM codes (product_name).
# Append BIOS-style revisions: "Aspire E1-571 (V1.07)".
get_model() {
    local product_version product_name board_name
    local name="" version="" model=""

    product_version="$(read_dmi_field product_version)"
    product_name="$(read_dmi_field product_name)"
    board_name="$(read_dmi_field board_name)"

    if is_usable_dmi "$product_version" && is_version_like_dmi "$product_version"; then
        version="$product_version"
    elif is_usable_dmi "$product_version"; then
        name="$product_version"
    fi

    if is_usable_dmi "$product_name" && is_version_like_dmi "$product_name"; then
        version="${version:-$product_name}"
    elif is_usable_dmi "$product_name" && [[ -z "$name" ]]; then
        name="$product_name"
    fi

    if [[ -z "$name" ]] && is_usable_dmi "$board_name" && ! is_version_like_dmi "$board_name"; then
        name="$board_name"
    fi

    if [[ -n "$name" && -n "$version" ]]; then
        model="${name} (${version})"
    elif [[ -n "$name" ]]; then
        model="$name"
    else
        model="$version"
    fi

    require "$model" "could not determine hardware model"
    printf '%s\n' "$model"
}

# ---------------------------------------------------------------------------
# Collectors — each returns one inventory field on stdout
# ---------------------------------------------------------------------------

get_hostname() {
    uname -n
}

get_ip() {
    local ip
    ip="$(ip -4 route get "$PROBE_IP" 2>/dev/null \
        | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')"
    require "$ip" "could not determine local IP"
    printf '%s\n' "$ip"
}

get_os() {
    local os
    [[ -r /etc/os-release ]] || die "/etc/os-release not found"
    os="$(
        # Read PRETTY_NAME without leaking the rest of os-release into this shell.
        # shellcheck source=/dev/null
        . /etc/os-release
        printf '%s' "${PRETTY_NAME:-}"
    )"
    require "$os" "could not determine OS from /etc/os-release"
    printf '%s\n' "$os"
}

get_kernel() {
    uname -r
}

# Snap MemTotal up to the next power-of-2 marketing size (e.g. ~15.4 GiB -> 16 GB).
get_ram() {
    local ram
    ram="$(awk '/MemTotal:/ {
        mib = $2 / 1024
        p = 1
        while (p < mib) {
            p *= 2
        }
        if (p >= 1024) {
            printf "%d GB\n", p / 1024
        } else {
            printf "%d MB\n", p
        }
        exit
    }' /proc/meminfo)"
    require "$ram" "could not determine total RAM"
    printf '%s\n' "$ram"
}

get_cpu() {
    local cpu
    cpu="$(awk -F: '/^model name/ { gsub(/^ +/, "", $2); print $2; exit }' /proc/cpuinfo)"
    require "$cpu" "could not determine CPU"
    printf '%s\n' "$cpu"
}

# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------

get_root_disk() {
    local root_source root_disk
    root_source="$(findmnt -n -o SOURCE /)"
    root_disk="$(lsblk -no PKNAME "$root_source" 2>/dev/null | head -1)"
    if [[ -z "$root_disk" ]]; then
        # SOURCE may already be the whole disk.
        root_disk="$(lsblk -no NAME,TYPE "$root_source" 2>/dev/null \
            | awk '$2 == "disk" { print $1; exit }')"
    fi
    require "$root_disk" "could not determine disk for /"
    printf '%s\n' "$root_disk"
}

list_disks() {
    lsblk -dn -o NAME,TYPE | awk '$2 == "disk" { print $1 }'
}

get_disk_bytes() {
    local disk="$1"
    local bytes
    bytes="$(lsblk -dn -bno SIZE "/dev/${disk}" | awk '{ print $1; exit }')"
    require "$bytes" "could not determine storage size for /dev/${disk}"
    printf '%s\n' "$bytes"
}

# Map raw disk bytes to a common marketing size (128/256/512 GB, 1 TB, ...).
marketing_storage() {
    local bytes="$1"
    awk -v bytes="$bytes" \
        -v gb_sizes_str="$MARKETING_STORAGE_GB" \
        -v tb_sizes_str="$MARKETING_STORAGE_TB" \
        -v tb_threshold_gb="$STORAGE_TB_THRESHOLD_GB" '
        function nearest(val, sizes_str,    n, sizes, i, s, d, best, best_d) {
            n = split(sizes_str, sizes, " ")
            best = sizes[1] + 0
            best_d = 1e99
            for (i = 1; i <= n; i++) {
                s = sizes[i] + 0
                d = val - s
                if (d < 0) {
                    d = -d
                }
                if (d < best_d) {
                    best_d = d
                    best = s
                }
            }
            return best
        }
        BEGIN {
            gb = bytes / 1000 / 1000 / 1000
            if (gb < tb_threshold_gb) {
                printf "%d GB\n", nearest(gb, gb_sizes_str)
            } else {
                tb = bytes / 1000 / 1000 / 1000 / 1000
                printf "%d TB\n", nearest(tb, tb_sizes_str)
            }
        }
    '
}

disk_marketing_size() {
    local disk="$1"
    local bytes size
    bytes="$(get_disk_bytes "$disk")"
    size="$(marketing_storage "$bytes")"
    require "$size" "could not determine storage size for /dev/${disk}"
    printf '%s\n' "$size"
}

# Root disk first, then any other disks, comma-separated marketing sizes.
get_storage() {
    local root_disk disk size
    local parts=()

    root_disk="$(get_root_disk)"
    parts+=("$(disk_marketing_size "$root_disk")")

    while read -r disk; do
        [[ -n "$disk" && "$disk" != "$root_disk" ]] || continue
        parts+=("$(disk_marketing_size "$disk")")
    done < <(list_disks)

    (( ${#parts[@]} > 0 )) || die "could not determine storage sizes"
    join_by ", " "${parts[@]}"
}

# ---------------------------------------------------------------------------
# Assemble + transport
# ---------------------------------------------------------------------------

collect_host_info() {
    hostname="$(get_hostname)"
    ip="$(get_ip)"
    os="$(get_os)"
    kernel="$(get_kernel)"
    model="$(get_model)"
    ram="$(get_ram)"
    cpu="$(get_cpu)"
    storage="$(get_storage)"
}

build_payload() {
    payload=$(jq -nc \
        --arg hostname "$hostname" \
        --arg ip "$ip" \
        --arg os "$os" \
        --arg kernel "$kernel" \
        --arg model "$model" \
        --arg ram "$ram" \
        --arg cpu "$cpu" \
        --arg storage "$storage" \
        '{
            hostname: $hostname,
            ip: $ip,
            os: $os,
            kernel: $kernel,
            model: $model,
            ram: $ram,
            cpu: $cpu,
            storage: $storage
        }')
}

admin_key_header() {
    printf '%s: %s' "$HEADER_ADMIN_KEY_NAME" "$X_ADMIN_KEY"
}

is_http_success() {
    local http_code="$1"
    [[ "$http_code" -ge 200 && "$http_code" -lt 300 ]]
}

preview_write_request() {
    local method="$1"
    local url="$2"

    echo "JSON:"
    jq . <<<"$payload"
    echo
    cat <<EOF
curl \\
  -X ${method} \\
  -H $(printf '%q' "$HEADER_CONTENT_TYPE") \\
  -H $(printf '%q' "$(admin_key_header)") \\
  -d $(printf '%q' "$payload") \\
  $(printf '%q' "$url")
EOF
}

show_success() {
    echo "success"
    if [[ -s "$response_file" ]]; then
        jq . "$response_file" 2>/dev/null || cat "$response_file"
        echo
    fi
}

# Prints the response and exits.
die_http_error() {
    local http_code="$1"
    echo "Error: request failed with HTTP ${http_code}" >&2
    cat "$response_file" >&2 || true
    echo >&2
    exit 1
}

# Sends curl_args. On success, leaves the body in response_file.
# Dies on curl failure or a non-2xx status.
send_request() {
    local http_code

    if [[ -n "${response_file:-}" ]]; then
        rm -f "$response_file"
    fi
    response_file=$(mktemp)
    trap 'rm -f "$response_file"' EXIT

    http_code=$(curl -sS -o "$response_file" -w "%{http_code}" "${curl_args[@]}") \
        || die "curl request failed"

    if ! is_http_success "$http_code"; then
        die_http_error "$http_code"
    fi
}
