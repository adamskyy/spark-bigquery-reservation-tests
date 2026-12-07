#!/usr/bin/env bash
set -euo pipefail

scenario=${1:-}
spark_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
expected_jobs=0
case "$scenario" in
  collect) batch=${2:?Pass the batch ID printed by the run.} ;;
  *)
    scenario_config=$(jq -ce --arg scenario "$scenario" '.scenarios[$scenario]' "$spark_dir/scenarios.json") || {
      echo "Pass a scenario from spark/scenarios.json or use collect BATCH_ID." >&2
      exit 2
    }
    fixture=$(jq -er '.fixture' <<<"$scenario_config")
    write_config=$(jq -ce '.write' <<<"$scenario_config")
    expected_jobs=$(jq -er '.expected_jobs | length' <<<"$scenario_config")
    suffix=$(python3 -c 'from uuid import uuid4; print(uuid4().hex[:12])')
    batch="bqr-$(printf '%s' "$scenario" | tr '[:upper:]' '[:lower:]')-$suffix"
    ;;
esac

if [[ -n "${RESERVATION_TEST_EVIDENCE_DIR:-}" ]]; then
  evidence_dir=$RESERVATION_TEST_EVIDENCE_DIR
  mkdir -p -- "$evidence_dir"
else
  evidence_dir=$(mktemp -d)
  trap 'rm -rf -- "$evidence_dir"' EXIT
fi

connector_version=${CONNECTOR_VERSION:-$(jq -er '.baseline.connector_version' "$spark_dir/scenarios.json")}
connector_jar=${CONNECTOR_JAR_URI:-gs://spark-lib/bigquery/spark-4.2-bigquery-$connector_version.jar}
config=$(terraform -chdir="$spark_dir/../terraform" output -json)
project=$(jq -er '.dr_configuration.value.project_id' <<<"$config")
dataset=$(jq -er '.dr_configuration.value.dataset_id' <<<"$config")
region=$(jq -er '.dr_configuration.value.primary_location' <<<"$config")
table_name=${batch//-/_}
table="$project.$dataset.$table_name"
table_ref="$project:$dataset.$table_name"

bq_json() {
  bq --project_id="$project" --location="$region" --quiet --format=json "$@"
}

snapshot() {
  local rows
  if rows=$(bq_json head "$table_ref" 2>&1); then
    printf '%s\n' "$rows"
  elif [[ "$rows" == *"Not found: Table"* ]]; then
    printf 'null\n'
  else
    printf '%s\n' "$rows" >&2
    return 1
  fi
}

collect_jobs() {
  local job_ids job status=0
  job_ids=$(bq_json query --use_legacy_sql=false --parameter="batch::$batch" "
    WITH recent AS (
      SELECT job_id, parent_job_id, labels, creation_time
      FROM \`$project.region-$region\`.INFORMATION_SCHEMA.JOBS_BY_PROJECT
      WHERE creation_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
    ), tagged AS (
      SELECT job_id FROM recent
      WHERE EXISTS (
        SELECT 1 FROM UNNEST(labels) AS label
        WHERE label.key = 'reservation_test' AND label.value = @batch
      )
    )
    SELECT job_id FROM recent
    WHERE job_id IN (SELECT job_id FROM tagged) OR parent_job_id IN (SELECT job_id FROM tagged)
    ORDER BY creation_time, job_id" | jq -r '.[].job_id') || return 1
  [[ -n "$job_ids" ]] || return 0
  while IFS= read -r job; do
    bq_json show --job "$job" | jq '{
      job: .jobReference,
      parent_job_id: .statistics.parentJobId,
      child_jobs: .statistics.numChildJobs,
      type: .configuration.jobType,
      statement_type: .statistics.query.statementType,
      sql: .configuration.query.query,
      destination: (.configuration.load.destinationTable // .configuration.query.destinationTable),
      write_disposition: (.configuration.load.writeDisposition // .configuration.query.writeDisposition),
      requested_reservation: .configuration.reservation,
      actual_reservation: .statistics.reservation_id,
      edition: .statistics.edition,
      status: .status
    }' || status=1
  done <<<"$job_ids"
  return "$status"
}

collect() {
  local status=0 attempt jobs job_status minimum_jobs=1
  if [[ -n "${CONNECTOR_JAR_URI:-}" && "${batch_status:-1}" == 0 ]]; then
    minimum_jobs=$expected_jobs
  fi
  echo "Batch $batch"
  gcloud dataproc batches describe "$batch" --project="$project" --region="$region" \
    --format='json(state,stateMessage,runtimeConfig.version)' |
    tee "$evidence_dir/batch.json" || status=1
  echo "After write ($table)"
  snapshot | tee "$evidence_dir/after.json" || status=1
  echo "Connector BigQuery jobs"
  # BigQuery job metadata can arrive after Dataproc reports a terminal state.
  for attempt in 1 2 3; do
    job_status=0
    jobs=$(collect_jobs) || job_status=$?
    if (( job_status != 0 )); then
      status=1
    fi
    if (( expected_jobs == 0 || attempt == 3 || job_status != 0 )) ||
      jq -se --argjson minimum "$minimum_jobs" '
        length >= $minimum and ($minimum <= 1 or any(.[]; .statement_type == "MERGE"))
      ' <<<"$jobs" >/dev/null; then
      if [[ -n "$jobs" ]]; then
        printf '%s\n' "$jobs"
      elif (( job_status == 0 )); then
        echo "No connector jobs are visible."
      fi
      jq -s '.' <<<"$jobs" > "$evidence_dir/jobs.json" || status=1
      break
    fi
    sleep 5
  done
  echo "Spark driver log"
  gcloud logging read \
    "resource.type=\"cloud_dataproc_batch\" AND resource.labels.location=\"$region\" AND resource.labels.batch_id=\"$batch\" AND log_id(\"dataproc.googleapis.com/output\")" \
    --project="$project" --freshness=7d --order=asc --format=json |
    jq -r '.[] | .textPayload // .jsonPayload.message // .jsonPayload' || status=1
  return "$status"
}

if [[ "$scenario" == collect ]]; then
  collect
  exit
fi

reservation=$(jq -er '.dr_configuration.value.reservation' <<<"$config")
job_reservation=""
if [[ -n "${CONNECTOR_JAR_URI:-}" ]]; then
  if [[ ! "${CONNECTOR_SHA:-}" =~ ^[0-9a-f]{40}$ || -z "${CONNECTOR_VERSION:-}" ]]; then
    echo "Patched validation requires CONNECTOR_SHA and CONNECTOR_VERSION." >&2
    exit 2
  fi
  case "$scenario" in
    D2|I3) ;;
    *) echo "Patched validation supports D2 and I3." >&2; exit 2 ;;
  esac
  job_reservation="projects/$project/locations/$region/reservations/$reservation"
  write_config=$(jq -c --arg version "$connector_version" --arg reservation "$job_reservation" \
    --arg scenario "$scenario" '
    . + {expected_connector_version: $version, query_job_reservation: $reservation}
    + (if $scenario == "I3" then {load_job_reservation: $reservation} else {} end)
    ' <<<"$write_config")
fi
service_account=$(jq -er '.workload_service_account.value' <<<"$config")
bucket=$(jq -er '.workload_bucket.value' <<<"$config")
subnet=$(jq -er '.subnetwork.value' <<<"$config")
tag=$(jq -er '.network_tag.value' <<<"$config")
attachment=$(bq_json show --dataset "$project:$dataset" | jq -r '.failoverReservationId // ""')
jq -n --arg scenario "$scenario" --arg batch "$batch" --arg table "$table" \
  --arg project "$project" --arg region "$region" --arg version "$connector_version" \
  --arg attachment "$attachment" --arg reservation "$job_reservation" \
  --arg connector_sha "${CONNECTOR_SHA:-}" \
  '{scenario: $scenario, batch_id: $batch, table: $table, project: $project,
    region: $region, connector_version: $version, failover_reservation: $attachment}
    + (if $reservation == "" then {} else {connector_sha: $connector_sha, job_reservation: $reservation} end)' \
  > "$evidence_dir/run.json"
if [[ "$attachment" != "$project.$reservation" ]]; then
  echo "Expected $project.$reservation as the failover reservation on $project.$dataset." >&2
  exit 1
fi

echo "Batch $batch, scenario $scenario, connector $connector_version, failover reservation $attachment"
if [[ "$fixture" != missing ]]; then
  partition=""
  second_row=""
  if [[ "$fixture" == partitioned ]]; then
    partition="PARTITION BY event_date"
    second_row="UNION ALL SELECT 2, 'keep', DATE '2026-01-02'"
  fi
  echo "Setup query job ${batch}_setup"
  bq_json --job_id="${batch}_setup" query --use_legacy_sql=false \
    --reservation_id="$project:$region.$reservation" "
    CREATE TABLE \`$table\` $partition AS
    SELECT 1 AS id, 'old' AS payload, DATE '2026-01-01' AS event_date
    $second_row"
fi

echo "Before write ($table)"
before=$(snapshot)
printf '%s\n' "$before"
printf '%s\n' "$before" > "$evidence_dir/before.json"
if [[ "$fixture" == missing && "$before" != null ]]; then
  echo "$scenario requires a missing target table." >&2
  exit 1
fi

entry_point="${bucket%/}/reservation-tests/$batch/write.py"
gcloud storage cp "$spark_dir/write.py" "$entry_point" --project="$project"
batch_status=0
gcloud dataproc batches submit pyspark "$entry_point" --batch="$batch" \
  --project="$project" --region="$region" --version=4.0 \
  --subnet="$subnet" --tags="$tag" --service-account="$service_account" \
  --user-workload-authentication-type=SERVICE_ACCOUNT \
  --properties=dataproc.artifacts.remove=spark-bigquery-connector \
  --jars="$connector_jar" \
  -- "$scenario" "$table" "$batch" "${bucket#gs://}" --write-config "$write_config" || batch_status=$?

collection_status=0
collect || collection_status=$?
jq -n --argjson submission "$batch_status" --argjson collection "$collection_status" \
  '{submission_exit: $submission, collection_exit: $collection}' > "$evidence_dir/execution.json"
if (( batch_status != 0 )); then
  exit "$batch_status"
fi
exit "$collection_status"
