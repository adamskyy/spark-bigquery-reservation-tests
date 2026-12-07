# Spark BigQuery reservation tests

This repository tests which Spark BigQuery connector writes need BigQuery LOAD or QUERY jobs against a dataset attached to a failover reservation.

## Manual configuration

The operator configured the resources below before Terraform deployment.

| Resource | Value |
| --- | --- |
| Project ID | `spark-bq-workload-01` |
| Project number | `145649529497` |
| State bucket | `spark-bq-workload-01-tfstate` |
| Deployment service account | `terraform-deployer@spark-bq-workload-01.iam.gserviceaccount.com` |

### State bucket

The bucket uses `STANDARD` storage in `europe-west4`.
The bucket enforces public access prevention and uses uniform bucket-level access.
The bucket uses object versioning.
The soft delete retention period is seven days.

### Cloud APIs

The manual procedure enabled these APIs:

- `storage.googleapis.com`
- `iam.googleapis.com`
- `iamcredentials.googleapis.com`
- `sts.googleapis.com`
- `cloudresourcemanager.googleapis.com`

### Workload Identity Federation

GitHub Actions uses Workload Identity Federation (WIF) to act as the deployment service account.
The workflow does not use a downloaded service account key.

| Setting | Value |
| --- | --- |
| Pool | `github`, location `global` |
| Provider | `reservation-tests`, state `ACTIVE` |
| OIDC issuer | `https://token.actions.githubusercontent.com` |
| Repository | `adamskyy/spark-bigquery-reservation-tests` |


The operator granted these permissions:

- Repository identity: `roles/iam.workloadIdentityUser` on the deployment service account.
- Deployment service account: `roles/storage.objectAdmin` on the state bucket.

## Infrastructure

Terraform creates these test resources in the same project:

| Resource | Configuration |
| --- | --- |
| Reservation | `central-dr`, `ENTERPRISE_PLUS`, 0 baseline slots, 50 autoscale slots |
| Regions | Primary `europe-west4`; secondary `europe-west1` |
| Dataset | `connector_tests_dr`, with a secondary replica and `failover_reservation` attachment |
| Spark service account | `spark-bq-tests@spark-bq-workload-01.iam.gserviceaccount.com` |
| Work bucket | `spark-bq-workload-01-tests` |
| Network | `spark-bq-tests`, with a regional subnet and Private Google Access |

The configuration creates no reservation assignments.
Terraform enables the required APIs and leaves them enabled after destroy.
The backend uses the existing state bucket with prefix `terraform/state`.
Terraform does not manage the existing project, state bucket, WIF provider, or deployment service account.

### Deployment permissions

Before the first plan, grant the deployment service account these project roles.
Run the commands in Cloud Shell with your project owner account:

```bash
TEST_PROJECT_ID="spark-bq-workload-01"
DEPLOYER_EMAIL="terraform-deployer@${TEST_PROJECT_ID}.iam.gserviceaccount.com"

for role in \
  roles/serviceusage.serviceUsageAdmin \
  roles/bigquery.admin \
  roles/compute.networkAdmin \
  roles/compute.securityAdmin \
  roles/iam.serviceAccountAdmin \
  roles/iam.roleAdmin \
  roles/resourcemanager.projectIamAdmin \
  roles/storage.admin
do
  gcloud projects add-iam-policy-binding "$TEST_PROJECT_ID" \
    --member="serviceAccount:${DEPLOYER_EMAIL}" \
    --role="$role" \
    --condition=None \
    --format=none
done
```

These roles permit resource deployment and IAM configuration in the test project.
The separate Spark service account receives workload permissions through Terraform.

### Run the workflow

Keep the existing GitHub repository variables:
`GCP_PROJECT_ID`, `GCP_WIF_PROVIDER`, `GCP_TERRAFORM_SA`, and `TF_STATE_BUCKET`.

Open **Actions > Infrastructure > Run workflow** and select an operation:

| Operation | Result |
| --- | --- |
| `plan` | Check the files and show proposed changes. This is the default operation. |
| `apply` | Prepare a plan, apply that plan, and verify DR configuration. |
| `destroy` | Prepare a destroy plan, detach the dataset, remove its replica, and apply the plan. |

Start with `plan` and examine the changes before you select `apply`.
The workflow uses WIF and starts only through `workflow_dispatch`.
One infrastructure operation can run at a time.

DR setup waits up to 30 minutes for the replica.
The setup checks the reservation, replica readiness, attachment, and absence of QUERY or PIPELINE assignments.
Run `apply` again if a timeout interrupts setup.

Destroy deletes the test dataset, its tables, and the work bucket contents.
The existing state bucket and WIF configuration remain available.
Cleanup stops if the dataset has another reservation, an unmanaged replica, or an unexpected primary region.

After apply, the outputs give the reservation, dataset, service account, work bucket, subnet, and network tag.
The connector tests target [Dataproc Serverless runtime `4.0` LTS](https://docs.cloud.google.com/managed-spark/docs/concepts/versions/spark-runtime-4.0).
The runner uses Terraform outputs for the project, region, dataset, service account, subnet, and work bucket. The reservation and workload use the same project.

## Run a scenario

Apply the infrastructure and verify that the workload project and Spark service account have no effective `QUERY` or `PIPELINE` reservation assignments. Check for inherited assignments if the project belongs to a folder or organization. [BigQuery assignment lookup](https://docs.cloud.google.com/bigquery/docs/reservations-assignments#list_a_projects_reservation_assignment)

### GitHub Actions

The workflow uses the same repository variables and deployment service account as **Infrastructure**. Grant that account `roles/dataproc.serverlessEditor` and `roles/logging.viewer` on the workload project. The existing BigQuery, storage, and Spark service account grants cover the remaining run permissions.

1. Once the workflow is on the default branch, open **Actions → Spark BigQuery reservation tests → Run workflow**.
2. Select a scenario ID and click **Run workflow**. To compare two direct writes, run **D1** first and then **D2**. Run **I1** to compare against a LOAD.
3. Open the completed run and share its **Summary** URL. The summary shows the outcome, table snapshots, and BigQuery job details. The transcript artifact includes the Spark driver log and is also uploaded when the scenario fails.

Repository visibility controls who can see the run. Artifact downloads require a signed-in GitHub account with read access and obey the repository's retention settings. [GitHub workflow runs](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow) · [Artifact access and retention](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)

### Local CLI

Use an authenticated Google Cloud CLI with `bq`, Bash, Python 3, and `jq`. Install Terraform `1.17.3` in the shell where you will run the test, including Cloud Shell, and check that `terraform version` works. [Terraform 1.17.3 downloads](https://releases.hashicorp.com/terraform/1.17.3/)

Initialize Terraform against the deployed state from the repository root.

```bash
terraform -chdir=terraform init \
  -backend-config="bucket=spark-bq-workload-01-tfstate" \
  -backend-config="prefix=terraform/state"
```

The caller needs state read access, `roles/dataproc.serverlessEditor` on the workload project, and `roles/iam.serviceAccountUser` on the Spark service account. The caller also needs permission to upload the driver to the work bucket, create BigQuery jobs, create and read fixture tables, view the project's BigQuery jobs and batch logs, and use the failover reservation for fixture setup. Terraform gives the Spark account its workload permissions, including `bigquery.reservations.use`.

```bash
set -o pipefail
bash spark/run.sh D3 2>&1 | tee d3.log
```

Pass any scenario ID from the table below. Each invocation uses a fresh batch ID and target table. The runner labels connector jobs with the batch ID, takes row snapshots with `bq head`, and prints job details, script children, and the Spark driver log after the batch ends. The setup query has its own job ID ending in `_setup` and explicitly requests the failover reservation. A failed batch still collects evidence and returns a nonzero exit code.

If jobs or logs are still arriving, or the client disconnects, collect again with the printed batch ID after the batch reaches a terminal state. The collector looks back seven days.

```bash
bash spark/run.sh collect BATCH_ID 2>&1 | tee d3-collected.log
```

The runner pins the official Spark 4.2 connector release `0.46.0`. Set `CONNECTOR_VERSION` to test another official Spark 4.2 release. The connector prints its loaded version and write options in the driver log. For a future reservation-enabled build, the dependency is the `--jars` line in `spark/run.sh`. [Connector release](https://github.com/GoogleCloudDataproc/spark-bigquery-connector/releases/tag/0.46.0) · [Runtime artifact settings](https://docs.cloud.google.com/managed-spark/docs/concepts/spark-properties-serverless)

### Expected paths

These are source-derived hypotheses for `0.46.0`. Compare them with the job records and driver log. [Direct writer](https://github.com/GoogleCloudDataproc/spark-bigquery-connector/blob/0.46.0/spark-bigquery-connector-common/src/main/java/com/google/cloud/spark/bigquery/write/context/BigQueryDirectDataSourceWriterContext.java) · [Indirect write helper](https://github.com/GoogleCloudDataproc/spark-bigquery-connector/blob/0.46.0/spark-bigquery-connector-common/src/main/java/com/google/cloud/spark/bigquery/write/BigQueryWriteHelper.java) · [BigQuery job creation](https://github.com/GoogleCloudDataproc/spark-bigquery-connector/blob/0.46.0/bigquery-connector-common/src/main/java/com/google/cloud/bigquery/connector/common/BigQueryClient.java)

| ID | Write configuration | Expected path | Row IDs after success |
| --- | --- | --- | --- |
| D1 | DIRECT append, `writeAtLeastOnce=false` | Storage Write API only | 1, 10 |
| D2 | DIRECT static overwrite, existing table | Storage Write API → QUERY with `MERGE` | 10 |
| D3 | DIRECT dynamic partition overwrite | Storage Write API → QUERY script with `MERGE` | 2, 10 |
| D4 | DIRECT append, `writeAtLeastOnce=true`, no CDC | Storage Write API → QUERY with `WRITE_APPEND` | 1, 10 |
| D5 | DIRECT overwrite, missing table | Table creation → Storage Write API | 10 |
| I1 | INDIRECT append | LOAD with `WRITE_APPEND` | 1, 10 |
| I2 | INDIRECT static overwrite | LOAD with `WRITE_TRUNCATE` | 10 |
| I3 | INDIRECT dynamic partition overwrite | LOAD to a temporary table → QUERY script with `MERGE` | 2, 10 |

D3 and I3 seed row 1 in the partition being replaced and row 2 in a second partition. D5 prints `null` for the absent target. A failed I3 LOAD leaves its MERGE stage untested. If job history is empty, check Spark logs for a rejected submission. A reservation error on a QUERY in D2, D3, or D4 would support adding QUERY reservation selection independently of the LOAD results. [BigQuery disaster recovery write requirements](https://docs.cloud.google.com/bigquery/docs/managed-disaster-recovery#limitations)

## Local checks

Use Terraform `1.17.3`, Python 3, Bash, and `jq`.
The script tests use mock commands and do not access Google Cloud.

```bash
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false -input=false
terraform -chdir=terraform validate
terraform -chdir=terraform test
python3 -m unittest discover -s terraform/tests -v
bash -n spark/run.sh
```

DR setup follows [bq-central at commit 80d8a28](https://github.com/paragpratim/bq-central/tree/80d8a28ac81196443240e6f9a88ac7d4733a0fa8/terraform).
