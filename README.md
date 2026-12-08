# Spark BigQuery connector reservation tests

These Dataproc integration tests reproduce [connector issue #1576](https://github.com/GoogleCloudDataproc/spark-bigquery-connector/issues/1576) against a BigQuery Managed DR dataset. They check which writes submit a BigQuery job, whether the job requests and uses the failover reservation, and which rows reach the destination.

[Released connector baseline](https://github.com/adamskyy/spark-bigquery-reservation-tests/actions/runs/47935272790) · [D2 and I3 results for PR #1588 at ed872a5](https://github.com/adamskyy/spark-bigquery-reservation-tests/actions/runs/47944539841) · [Infrastructure setup and teardown](docs/setup.md)

## Run a comparison

In **Actions → Spark BigQuery reservation tests → Run workflow**, select a scenario or `all`. After one DR preflight, each selected scenario appears as a named job with its own verdict and evidence artifact. The jobs run one at a time and continue after a failed case. Each scenario starts one billable Dataproc batch. Use the same infrastructure for each comparison.

| Connector | Reservation mode | What it tests |
| --- | --- | --- |
| Published release, default `0.46.0` | `unset` | Reproduce the baseline |
| Custom commit SHA, release field ignored | `unset` | Compare default behavior to the release |
| Same SHA | `auto` | Set the options needed by each path. Storage-only controls receive both options. |
| Same SHA, scenario I3 | `query`, then `load` in separate runs | Reject the unreserved stage and preserve existing rows |

A custom run builds the Spark 4.2 JAR once and uses it for every selected scenario. The driver checks the loaded version before writing. Run `all` for each of the first three rows and I3 twice for the last row to cover the full comparison (26 batches). Each run can also target a single case.

## Expected behavior

The test project uses an Enterprise Plus failover reservation with no effective QUERY or PIPELINE assignment. D1 and D5 succeed without submitting a BigQuery job. For the other scenarios, the first job without the required reservation should fail with the Managed DR reservation error. The fixture rows must survive that rejection.

| ID | Write | Job path on success | Final row IDs on success |
| --- | --- | --- | --- |
| D1 | Direct append | Storage Write API only | 1, 10 |
| D2 | Direct overwrite, existing table | MERGE | 10 |
| D3 | Direct overwrite, touched partitions | Script with MERGE child | 2, 10 |
| D4 | Direct at-least-once append | SELECT, WRITE_APPEND | 1, 10 |
| D5 | Direct overwrite, new table | Storage Write API only | 10 |
| I1 | Indirect append | LOAD, WRITE_APPEND | 1, 10 |
| I2 | Indirect overwrite | LOAD, WRITE_TRUNCATE | 10 |
| I3 | Indirect overwrite, touched partitions | Temporary-table LOAD → script with MERGE child | 2, 10 |

Each case uses a fresh table. Existing tables start with row 1. Partitioned tables also contain row 2 in a partition the write must preserve. The new row is 10. Only connector jobs carrying the batch label and their children count toward the verdict. The fixture setup job requests its own reservation.

Download the evidence artifact for the batch state, loaded version (driver transcript), submitted options, before/after rows, and BigQuery job metadata. For a script, inspect the parent’s requested reservation and the MERGE child’s actual reservation. A failed batch counts as PASS only when the expected stage reports the reservation rejection and the rows are intact.

## Local use

With the Terraform backend initialized and an authenticated test identity, run from the repository root:

```bash
bash terraform/scripts/verify.sh
bash spark/run.sh D2
```

The runner defaults to `RESERVATION_MODE=unset` and exits zero when the scenario passes, including a verified reservation rejection. It prints the directory containing the evidence. To choose the location, set `RESERVATION_TEST_EVIDENCE_DIR` to a fresh directory for each case. To replay a saved verdict, run `python3 spark/suite.py evaluate D2 EVIDENCE_DIR`. To collect job metadata again, use `bash spark/run.sh collect BATCH_ID`.

Set `CONNECTOR_VERSION` for another published Spark 4.2 release. For a custom build set `CONNECTOR_JAR_URI` and its matching `CONNECTOR_VERSION`.

Run the offline assertion tests with `python3 -m unittest discover -s spark`. Scenario definitions live in [spark/scenarios.json](spark/scenarios.json).
