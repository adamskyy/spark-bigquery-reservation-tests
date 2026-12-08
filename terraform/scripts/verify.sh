#!/usr/bin/env bash
set -euo pipefail

scripts=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
config=$(terraform -chdir="$scripts/.." output -json dr_configuration)
PROJECT_ID=$(jq -er '.project_id' <<<"$config")
DATASET_ID=$(jq -er '.dataset_id' <<<"$config")
PRIMARY_LOCATION=$(jq -er '.primary_location' <<<"$config")
SECONDARY_LOCATION=$(jq -er '.secondary_location' <<<"$config")
RESERVATION=$(jq -er '.reservation' <<<"$config")
export PROJECT_ID DATASET_ID PRIMARY_LOCATION SECONDARY_LOCATION RESERVATION
exec bash "$scripts/configure_dataset_dr.sh" --verify-only
