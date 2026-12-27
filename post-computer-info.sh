#!/bin/bash
# Gather static host inventory and POST it as JSON.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=computer-info.sh
source "$SCRIPT_DIR/computer-info.sh"

build_post_curl_args() {
    curl_args=(
        -X POST
        -H "$HEADER_CONTENT_TYPE"
        -H "$(admin_key_header)"
        -d "$payload"
        "$ENDPOINT"
    )
}

main() {
    parse_args "$@"

    load_secrets
    collect_host_info
    build_payload
    build_post_curl_args

    if [[ "$test_mode" -eq 1 ]]; then
        preview_write_request POST "$ENDPOINT"
    else
        send_request
        show_success
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
