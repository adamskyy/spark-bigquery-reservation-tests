# Test infrastructure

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

## Running identity

The preflight checks effective QUERY and PIPELINE assignments for the workload project in the primary region, including inherited assignments. The caller needs `bigquery.reservationAssignments.search` on the assignee. [BigQuery assignment lookup](https://docs.cloud.google.com/bigquery/docs/reservations-assignments#list_a_projects_reservation_assignment)

The workflow uses the same repository variables and deployment service account as **Infrastructure**. Grant that account `roles/dataproc.serverlessEditor` and `roles/logging.viewer` on the workload project. The existing BigQuery, storage, and Spark service account grants cover the remaining run permissions.

## Local CLI

Use an authenticated Google Cloud CLI with `bq`, Bash, Python 3, and `jq`. Install Terraform `1.17.3` in the shell where you will run the test, including Cloud Shell, and check that `terraform version` works. [Terraform 1.17.3 downloads](https://releases.hashicorp.com/terraform/1.17.3/)

Initialize Terraform against the deployed state from the repository root.

```bash
terraform -chdir=terraform init \
  -backend-config="bucket=spark-bq-workload-01-tfstate" \
  -backend-config="prefix=terraform/state"
```
