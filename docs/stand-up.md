---
marp: true
---

# Why did a Spark overwrite need a BigQuery reservation?

I traced a failed write to a BigQuery job, patched the connector, and tested the fix on Dataproc.

<!-- 0:00–0:30
I started with an issue about loading data into a BigQuery dataset configured for disaster recovery. What caught my attention was that changing one Spark write from append to overwrite changed whether it succeeded. Following that difference led me to a second part of the fix.
-->

---

## One table, two different write paths

| Spark operation on an existing table | What connector 0.46.0 did | Result in my test |
| --- | --- | --- |
| Direct append | Wrote through the Storage Write API | Succeeded |
| Direct overwrite | Submitted a BigQuery `MERGE` query | BigQuery rejected the job |

The dataset had an Enterprise Plus failover reservation. The project had no default assignment routing queries to it.

[Baseline run on connector 0.46.0](https://github.com/adamskyy/spark-bigquery-reservation-tests/actions/runs/47935272790)

<!-- 0:30–1:30
A reservation is a pool of BigQuery compute capacity. In this setup the capacity already existed, but the job needed to select it. The append went straight through the Storage Write API. Overwriting the same table made the connector issue a MERGE behind the scenes. That explains why “direct write” alone was a poor predictor of success. It also explains why adding a setting only for load jobs would still leave this overwrite broken.
-->

---

## I added two options to the connector

```python
writer = df.write.format("bigquery")
writer.option("loadJobReservation", reservation)
writer.option("queryJobReservation", reservation)
```

`reservation` is the full BigQuery reservation resource name. Each option applies to its own job type. Leaving either unset preserves BigQuery’s usual assignment rules for that job type.

[Connector PR #1588](https://github.com/GoogleCloudDataproc/spark-bigquery-connector/pull/1588)

<!-- 1:30–2:30
For a direct overwrite, the query setting is the one that matters. An indirect partition overwrite is more interesting. The connector first loads the incoming rows into a temporary table. Then it runs a query to merge those rows into the target. A single Spark save can therefore need both settings. I also added unit tests for the configuration and the job requests the connector builds.
-->

---

## What actually landed in BigQuery?

I built a Terraform test environment and ran real Spark writes on Dataproc. **All eight baseline scenarios matched expectations.** Two live overwrite cases also passed on PR commit `ed872a5`.

| Patched write | Reservation routing I verified | Row IDs before / after |
| --- | --- | --- |
| Direct overwrite (D2) | The `MERGE` used the reservation | `[1]` / `[10]` |
| Indirect partition overwrite (I3) | The load and the script’s `MERGE` child used it | `[1, 2]` / `[2, 10]` |

[Patched Dataproc run with both results](https://github.com/adamskyy/spark-bigquery-reservation-tests/actions/runs/47944539841)

<!-- 2:30–4:15
Point to row 2 in the I3 result. I put rows 1 and 2 in different date partitions, then wrote row 10 into row 1’s partition. A whole-table overwrite would have lost row 2. Seeing 2 and 10 together tells us the write touched the right partition. The BigQuery job metadata answers a separate question: which reservation did the work?

If there’s time, open the linked run and show the D2 and I3 results. Explain why the baseline can also be green: for a write that should be rejected, the test checks the reservation error and that the original rows survived. An unrelated Spark failure would fail the test.
-->

---

## What’s next for the PR

- I’ve prepared a workflow change that gives each scenario its own GitHub Actions job, verdict, and evidence.
- Next I’ll link the baseline and patched runs in the PR and ask an upstream collaborator to trigger the project’s own CI with `/gcbrun`.

[Upstream presubmit check](https://github.com/GoogleCloudDataproc/spark-bigquery-connector/runs/147061561317)

<!-- 4:15–5:00
The two live cases give the reviewer concrete examples of the fix working. The upstream project also runs its own integration suite across Spark versions. My next handoff is to give the reviewer the direct run links and get that suite started. Leave the remaining time for questions.
-->
