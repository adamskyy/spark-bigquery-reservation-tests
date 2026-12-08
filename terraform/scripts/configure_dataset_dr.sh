#!/usr/bin/env bash
set -euo pipefail

mode="${1:-configure}"
if [[ "$mode" != "configure" && "$mode" != "--verify-only" ]] || (( $# > 1 )); then
  echo "Usage: configure_dataset_dr.sh [--verify-only]" >&2
  exit 1
fi

for name in PROJECT_ID DATASET_ID PRIMARY_LOCATION SECONDARY_LOCATION RESERVATION; do
  if [[ -z "${!name:-}" ]]; then
    echo "Missing environment variable: $name" >&2
    exit 1
  fi
done

if [[ ! "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*$ ||
      ! "$DATASET_ID" =~ ^[a-zA-Z0-9_]+$ ||
      ! "$PRIMARY_LOCATION" =~ ^[a-z]+-[a-z]+[0-9]+$ ||
      ! "$SECONDARY_LOCATION" =~ ^[a-z]+-[a-z]+[0-9]+$ ||
      "$PRIMARY_LOCATION" == "$SECONDARY_LOCATION" ||
      ! "$RESERVATION" =~ ^[a-z][a-z0-9-]*$ ]]; then
  echo "Invalid project, dataset, region, or reservation." >&2
  exit 1
fi

timeout="${DR_TIMEOUT_SECONDS:-1800}"
if [[ ! "$timeout" =~ ^[0-9]+$ ]]; then
  echo "DR_TIMEOUT_SECONDS must be a non-negative integer." >&2
  exit 1
fi
deadline=$(( SECONDS + timeout ))

query() {
  bq --project_id="$PROJECT_ID" --location="$PRIMARY_LOCATION" --format=json \
    query --use_legacy_sql=false "$@"
}

attachment() {
  bq --format=prettyjson show --dataset=true "${PROJECT_ID}:${DATASET_ID}" |
    jq -er 'objects | .failoverReservationId | if . == null then "" else strings end'
}

replica_status() {
  query --parameter="dataset::${DATASET_ID}" --parameter="location::${SECONDARY_LOCATION}" \
    "SELECT replica_name, creation_complete
     FROM \`${PROJECT_ID}.region-${PRIMARY_LOCATION}\`.INFORMATION_SCHEMA.SCHEMATA_REPLICAS
     WHERE schema_name = @dataset AND LOWER(location) = LOWER(@location)"
}

expected="${PROJECT_ID}.${RESERVATION}"
current=$(attachment)
if [[ -n "$current" && "$current" != "$expected" ]]; then
  echo "The dataset is attached to another reservation. No configuration was changed." >&2
  exit 1
fi

reservation=$(bq --project_id="$PROJECT_ID" --location="$PRIMARY_LOCATION" --format=prettyjson \
  show --reservation=true "$RESERVATION") || {
  printf 'Could not read reservation %s in %s.\n%s\n' "$expected" "$PRIMARY_LOCATION" "$reservation" >&2
  exit 1
}
jq -e --arg primary "$PRIMARY_LOCATION" --arg secondary "$SECONDARY_LOCATION" '
  type == "object" and
  .edition == "ENTERPRISE_PLUS" and
  ((.primaryLocation // "") | ascii_downcase) == $primary and
  ((.secondaryLocation // "") | ascii_downcase) == $secondary
' <<<"$reservation" >/dev/null || {
  printf 'Reservation %s must have edition ENTERPRISE_PLUS, primary %s and secondary %s.\n' \
    "$expected" "$PRIMARY_LOCATION" "$SECONDARY_LOCATION" >&2
  jq -c '{edition, slotCapacity, autoscaleMaxSlots: .autoscale.maxSlots, primaryLocation, secondaryLocation, ignoreIdleSlots}' \
    <<<"$reservation" >&2
  exit 1
}

# Search from the assignee so inherited bindings and other reservation admin projects are included.
token=$(gcloud auth print-access-token)
page=""
while :; do
  assignments=$(curl --fail --silent --show-error --get \
    -H "Authorization: Bearer $token" -H "X-Goog-User-Project: $PROJECT_ID" \
    --data-urlencode "query=assignee=projects/$PROJECT_ID" --data-urlencode "pageToken=$page" \
    "https://bigqueryreservation.googleapis.com/v1/projects/-/locations/$PRIMARY_LOCATION:searchAllAssignments")
  if jq -e 'any(.assignments[]?; .jobType == "QUERY" or .jobType == "PIPELINE")' <<<"$assignments" >/dev/null; then
    echo "Found an effective QUERY or PIPELINE assignment for $PROJECT_ID in $PRIMARY_LOCATION." >&2
    exit 1
  fi
  page=$(jq -r '.nextPageToken // ""' <<<"$assignments")
  [[ -n "$page" ]] || break
done

replica=$(replica_status)
jq -e 'type == "array" and length <= 1' <<<"$replica" >/dev/null
if [[ $(jq 'length' <<<"$replica") -eq 0 ]]; then
  if [[ "$mode" == "--verify-only" ]]; then
    echo "The secondary replica is missing." >&2
    exit 1
  fi
  echo "Creating the secondary replica for ${PROJECT_ID}.${DATASET_ID}."
  query "ALTER SCHEMA \`${PROJECT_ID}.${DATASET_ID}\`
         ADD REPLICA \`${SECONDARY_LOCATION}\`
         OPTIONS (location = '${SECONDARY_LOCATION}')" >/dev/null
fi

while :; do
  replica=$(replica_status)
  ready=$(jq -er '
    if type != "array" or length > 1 then error("Unexpected replica metadata")
    elif length == 0 then "pending"
    else .[0].creation_complete | tostring end' <<<"$replica")
  if [[ "$ready" == "true" ]]; then
    break
  fi
  if [[ "$ready" != "false" && "$ready" != "pending" ]]; then
    echo "Unexpected replica status: $ready" >&2
    exit 1
  fi
  if (( SECONDS >= deadline )); then
    echo "The replica did not become ready. Run apply again to retry." >&2
    exit 1
  fi
  echo "Waiting for the secondary replica."
  sleep 10
done

current=$(attachment)
if [[ -n "$current" && "$current" != "$expected" ]]; then
  echo "The dataset is attached to another reservation." >&2
  exit 1
fi
if [[ -z "$current" ]]; then
  if [[ "$mode" == "--verify-only" ]]; then
    echo "The failover reservation attachment is missing." >&2
    exit 1
  fi
  echo "Attaching ${PROJECT_ID}.${DATASET_ID} to ${expected}."
  query "ALTER SCHEMA \`${PROJECT_ID}.${DATASET_ID}\`
         SET OPTIONS (failover_reservation = '${expected}')" >/dev/null
fi

if [[ $(attachment) != "$expected" ]]; then
  echo "The failover reservation attachment could not be verified." >&2
  exit 1
fi
echo "Verified: Enterprise Plus, ready replica, DR attachment, and no effective QUERY or PIPELINE assignments for the workload project."
