#!/usr/bin/env bash
set -euo pipefail

: "${PROJECT_ID:?PROJECT_ID is required}"
if [[ ! "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*$ ]]; then
  echo "Invalid project ID." >&2
  exit 1
fi

timeout="${DR_TIMEOUT_SECONDS:-1800}"
if [[ ! "$timeout" =~ ^[0-9]+$ ]]; then
  echo "DR_TIMEOUT_SECONDS must be a non-negative integer." >&2
  exit 1
fi

state=$(terraform show -json)
dataset=$(jq -c '
  [.values.root_module.resources[]? |
   select(.mode == "managed" and .type == "google_bigquery_dataset" and .name == "dr") |
   .values] |
  if length == 0 then null
  elif length == 1 then .[0]
  else error("Expected one managed DR dataset") end' <<<"$state")
if [[ "$dataset" == "null" ]]; then
  echo "No DR dataset exists in Terraform state."
  exit 0
fi

project=$(jq -er '.project | strings' <<<"$dataset")
dataset_id=$(jq -er '.dataset_id | strings' <<<"$dataset")
primary=$(jq -er '.location | strings | ascii_downcase' <<<"$dataset")
if [[ "$project" != "$PROJECT_ID" ||
      ! "$dataset_id" =~ ^[a-zA-Z0-9_]+$ ||
      ! "$primary" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; then
  echo "The dataset state does not match the test project." >&2
  exit 1
fi

query() {
  bq --project_id="$PROJECT_ID" --location="$primary" --format=json \
    query --use_legacy_sql=false "$@"
}

replica_status() {
  query --parameter="dataset::${dataset_id}" \
    "SELECT replica_name, location, replica_primary_assigned, replica_primary_assignment_complete
     FROM \`${PROJECT_ID}.region-${primary}\`.INFORMATION_SCHEMA.SCHEMATA_REPLICAS
     WHERE schema_name = @dataset"
}

replicas=$(replica_status)
jq -e '
  type == "array" and
  all(.[]; (.replica_name | type == "string") and (.location | type == "string") and
    ((.replica_primary_assigned | tostring) == "true" or (.replica_primary_assigned | tostring) == "false") and
    ((.replica_primary_assignment_complete | tostring) == "true" or (.replica_primary_assignment_complete | tostring) == "false")) and
  all(.[]; (.replica_primary_assigned | tostring) == (.replica_primary_assignment_complete | tostring)) and
  (length == 0 or ([.[] | select((.replica_primary_assigned | tostring) == "true")] | length == 1)) and
  (group_by(.replica_name) | all(.[]; length == 1))
' <<<"$replicas" >/dev/null || {
  echo "Replica metadata is incomplete or inconsistent. Cleanup stopped." >&2
  exit 1
}
if [[ $(jq 'length' <<<"$replicas") -gt 0 ]]; then
  actual_primary=$(jq -r '.[] | select((.replica_primary_assigned | tostring) == "true") | .location | ascii_downcase' <<<"$replicas")
  if [[ "$actual_primary" != "$primary" ]]; then
    echo "The primary region changed. Cleanup stopped." >&2
    exit 1
  fi
fi

attachment=$(query --parameter="dataset::${dataset_id}" \
  "SELECT option_value
   FROM \`${PROJECT_ID}.region-${primary}\`.INFORMATION_SCHEMA.SCHEMATA_OPTIONS
   WHERE schema_name = @dataset AND option_name = 'failover_reservation'" |
  jq -er '
    if type != "array" or length > 1 then error("Unexpected attachment metadata")
    elif length == 0 then ""
    else .[0].option_value | strings | gsub("^\"|\"$"; "") end')
secondaries=$(jq -c '[.[] | select((.replica_primary_assigned | tostring) == "false")]' <<<"$replicas")
if [[ -z "$attachment" && $(jq 'length' <<<"$secondaries") -eq 0 ]]; then
  echo "The dataset has no DR attachment or secondary replica."
  exit 0
fi

reservation=$(jq -ec '
  [.values.root_module.resources[]? |
   select(.mode == "managed" and .type == "google_bigquery_reservation" and .name == "central") |
   .values] |
  if length == 1 then .[0] else error("Expected one managed reservation") end' <<<"$state")
name=$(jq -er '.name | strings' <<<"$reservation")
secondary=$(jq -er '.secondary_location | strings | ascii_downcase' <<<"$reservation")
if [[ $(jq -r '.project' <<<"$reservation") != "$PROJECT_ID" ||
      $(jq -r '.location | ascii_downcase' <<<"$reservation") != "$primary" ||
      ! "$name" =~ ^[a-z][a-z0-9-]*$ ||
      ! "$secondary" =~ ^[a-z]+-[a-z]+[0-9]+$ || "$secondary" == "$primary" ]]; then
  echo "The reservation state does not match the dataset." >&2
  exit 1
fi
if [[ -n "$attachment" && "$attachment" != "$PROJECT_ID.$name" ]]; then
  echo "The dataset is attached to another reservation. Cleanup stopped." >&2
  exit 1
fi
jq -e --arg secondary "$secondary" '
  length <= 1 and all(.[];
    .replica_name == $secondary and (.location | ascii_downcase) == $secondary)
' <<<"$secondaries" >/dev/null || {
  echo "The dataset has an unmanaged secondary replica. Cleanup stopped." >&2
  exit 1
}

if [[ -n "$attachment" ]]; then
  echo "Detaching ${PROJECT_ID}.${dataset_id} from ${attachment}."
  query "ALTER SCHEMA \`${PROJECT_ID}.${dataset_id}\`
         SET OPTIONS (failover_reservation = NULL)" >/dev/null
fi

if [[ $(jq 'length' <<<"$secondaries") -gt 0 ]]; then
  echo "Removing secondary replica ${secondary}."
  query "ALTER SCHEMA \`${PROJECT_ID}.${dataset_id}\`
         DROP REPLICA IF EXISTS \`${secondary}\`" >/dev/null
  deadline=$(( SECONDS + timeout ))
  while :; do
    replicas=$(replica_status)
    remaining=$(jq -er --arg secondary "$secondary" '
      if type != "array" then error("Unexpected replica metadata")
      else [.[] | select(.replica_name == $secondary)] | length end' <<<"$replicas")
    if [[ "$remaining" -eq 0 ]]; then
      break
    fi
    if (( SECONDS >= deadline )); then
      echo "The replica is still present. Cleanup stopped." >&2
      exit 1
    fi
    sleep 10
  done
fi
echo "DR cleanup completed for ${PROJECT_ID}.${dataset_id}."
