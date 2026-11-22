#!/bin/bash
set -euo pipefail

# Your qBittorrent WebUI address and API key.
QB_URL='qbittorrent_url'
QB_API_KEY='qbittorrent_api_key'

# true = preview only; false = delete selected torrents AND files.
DRY_RUN=false

for tool in curl jq; do
    command -v "$tool" >/dev/null || {
        echo "Missing required command: $tool" >&2
        exit 1
    }
done

QB_URL="${QB_URL%/}"

# Authenticate each request with the API key.
qb_api() {
    curl --fail --silent --show-error \
        --connect-timeout 10 --max-time 60 \
        --referer "$QB_URL/" \
        --header "Authorization: Bearer $QB_API_KEY" \
        "$@"
}

# Fetch finished downloads. This initially includes seeding torrents.
TORRENTS="$(qb_api \
    "$QB_URL/api/v2/torrents/info?filter=completed")"

# Validate the response.
jq -e 'type == "array"' <<< "$TORRENTS" >/dev/null

# Show the values used to decide what qualifies.
#echo "Completed torrents before filtering:"
#jq -r '
#    (["NAME", "STATE", "CATEGORY", "TAGS"] | @tsv),
#    (.[] | [.name, .state, .category, .tags] | @tsv)
#' <<< "$TORRENTS"

# Select only stopped, completed torrents in matching categories.
# Seeding, stalled seeding, and queued seeding torrents are excluded.
TORRENTS="$(jq '
    map(
        select(
            .state == "stoppedUP" or .state == "pausedUP"
        )
        | select(
            .category == "radarr" or .category == "tv-sonarr"
        )
    )
' <<< "$TORRENTS")"

HASHES="$(jq -r 'map(.hash) | join("|")' <<< "$TORRENTS")"

if [[ -z "$HASHES" ]]; then
    echo "No completed, stopped torrents in matching categories."
    echo "Check STATE and CATEGORY in the table above."
    exit 0
fi

echo
echo "Torrents selected for deletion:"
jq -r '.[] |
    "  \(.name) [\(.state)] category: \(.category) — \(.content_path)"
' <<< "$TORRENTS"

if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry run: nothing deleted."
    exit 0
fi

# Remove selected torrents and their downloaded files.
qb_api \
    --data-urlencode "hashes=$HASHES" \
    --data-urlencode "deleteFiles=true" \
    "$QB_URL/api/v2/torrents/delete"

echo "Deletion requested for the selected torrents and their files."
