#!/usr/bin/env bash
set -euo pipefail

scenario=${1:-}
spark_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
case "$scenario" in
  collect) batch=${2:?Pass the batch ID printed by the run.} ;;
  *)
    scenario_config=$(jq -ce --arg scenario "$scenario" '.[$scenario]' "$spark_dir/scenarios.json") || {
      echo "Pass a scenario from spark/scenarios.json or use collect BATCH_ID." >&2
      exit 2
    }
    fixture=$(jq -er '.fixture' <<<"$scenario_config")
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

connector_version=${CONNECTOR_VERSION:-0.46.0}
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
  local status=0 attempt jobs job_status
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
    jq -s '.' <<<"$jobs" > "$evidence_dir/jobs.json" || status=1
    if (( attempt == 3 || status != 0 )) || [[ "$scenario" == collect ]] ||
      { [[ -n "$jobs" ]] && python3 "$spark_dir/suite.py" ready "$scenario" "$evidence_dir"; }; then
      cat "$evidence_dir/jobs.json"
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
service_account=$(jq -er '.workload_service_account.value' <<<"$config")
bucket=$(jq -er '.workload_bucket.value' <<<"$config")
subnet=$(jq -er '.subnetwork.value' <<<"$config")
tag=$(jq -er '.network_tag.value' <<<"$config")
attachment=$(bq_json show --dataset "$project:$dataset" | jq -r '.failoverReservationId // ""')
profile=${RESERVATION_MODE:-unset}
if [[ "$profile" == auto ]]; then
  profile=$(jq -r 'if .stages == ["LOAD"] then "load"
    elif (.stages | index("LOAD") == null) and (.stages | length > 0) then "query"
    else "both" end' <<<"$scenario_config")
fi
resource="projects/$project/locations/$region/reservations/$reservation"
case "$profile" in
  unset) reservations='{}' ;;
  query) reservations=$(jq -n --arg r "$resource" '{queryJobReservation:$r}') ;;
  load) reservations=$(jq -n --arg r "$resource" '{loadJobReservation:$r}') ;;
  both) reservations=$(jq -n --arg r "$resource" '{queryJobReservation:$r,loadJobReservation:$r}') ;;
  *) echo "Unknown reservation mode: $profile" >&2; exit 2 ;;
esac
write_config=$(jq -c --arg table "$table" --arg project "$project" --arg batch "$batch" \
  --arg bucket "${bucket#gs://}" --arg version "$connector_version" --argjson reservations "$reservations" '
  {mode, partition_mode: (.partition_mode // "static"), version: $version,
   options: ({table:$table,parentProject:$project,writeMethod:.method,"bigQueryJobLabel.reservation_test":$batch}
     + (.options // {}) + $reservations
     + (if .method == "indirect" then {temporaryGcsBucket:$bucket, intermediateFormat:"parquet"} else {} end))}
  ' <<<"$scenario_config")
jq -n --arg scenario "$scenario" --arg batch "$batch" --arg table "$table" \
  --arg version "$connector_version" --arg jar "$connector_jar" --arg sha "${CONNECTOR_SHA:-}" \
  --arg attachment "$attachment" --argjson reservations "$reservations" \
  '{scenario:$scenario,batch_id:$batch,table:$table,connector_version:$version,jar:$jar,
    connector_sha:$sha,failover_reservation:$attachment,reservations:$reservations}' > "$evidence_dir/run.json"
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
  -- "$batch" "$write_config" || batch_status=$?

collection_status=0
collect || collection_status=$?
jq -n --argjson submission "$batch_status" --argjson collection "$collection_status" \
  '{submission_exit: $submission, collection_exit: $collection}' > "$evidence_dir/execution.json"
if (( batch_status != 0 )); then
  exit "$batch_status"
fi
exit "$collection_status"
