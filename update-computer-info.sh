#!/bin/bash
# Look up this host in the computer inventory and PUT the current facts.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=computer-info.sh
source "$SCRIPT_DIR/computer-info.sh"

build_list_curl_args() {
    curl_args=(
        -X GET
        -H "$(admin_key_header)"
        "$ENDPOINT"
    )
}

build_put_curl_args() {
    local item_endpoint="$1"
    curl_args=(
        -X PUT
        -H "$HEADER_CONTENT_TYPE"
        -H "$(admin_key_header)"
        -d "$payload"
        "$item_endpoint"
    )
}

# Prints the id of the single computer whose hostname matches.
# Dies if the list is unreadable, missing, or not unique.
lookup_computer_id() {
    local list_file="$1"
    local hostname="$2"
    local matches count ids computer_id

    jq -e '.data | type == "array"' "$list_file" >/dev/null \
        || die "could not read computer list from response"

    matches="$(jq -c --arg hostname "$hostname" \
        '[.data[] | select(.hostname == $hostname)]' "$list_file")"
    count="$(jq 'length' <<<"$matches")"

    if [[ "$count" -eq 0 ]]; then
        die "no computer registered for hostname ${hostname}; run post-computer-info.sh first"
    fi

    if [[ "$count" -gt 1 ]]; then
        ids="$(jq -r '[.[].id] | join(", ")' <<<"$matches")"
        die "multiple computers registered for hostname ${hostname}: ${ids}"
    fi

    computer_id="$(jq -r '.[0].id // empty' <<<"$matches")"
    require "$computer_id" "matched computer is missing an id"
    printf '%s\n' "$computer_id"
}

main() {
    local computer_id item_endpoint

    parse_args "$@"

    load_secrets
    collect_host_info
    build_payload

    build_list_curl_args
    send_request
    computer_id="$(lookup_computer_id "$response_file" "$hostname")"
    item_endpoint="${ENDPOINT}/${computer_id}"
    build_put_curl_args "$item_endpoint"

    if [[ "$test_mode" -eq 1 ]]; then
        echo "id: ${computer_id}"
        echo
        preview_write_request PUT "$item_endpoint"
    else
        send_request
        show_success
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
