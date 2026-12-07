import argparse
import json
from datetime import date
from pathlib import Path

from pyspark.sql import SparkSession


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("scenario")
    parser.add_argument("table")
    parser.add_argument("batch")
    parser.add_argument("bucket")
    parser.add_argument("--write-config", type=json.loads)
    args = parser.parse_args()

    write = args.write_config
    if write is None:
        manifest = json.loads(Path(__file__).with_name("scenarios.json").read_text())
        if args.scenario not in manifest["scenarios"]:
            parser.error(f"unknown scenario {args.scenario}")
        write = manifest["scenarios"][args.scenario]["write"]

    mode = write["mode"]
    partition_mode = write["partition_overwrite_mode"]
    options = {
        "table": args.table,
        "parentProject": args.table.split(".", 1)[0],
        "writeMethod": write["method"],
        "bigQueryJobLabel.reservation_test": args.batch,
    }
    if write["method"] == "direct":
        options["writeAtLeastOnce"] = str(write["write_at_least_once"]).lower()
    else:
        options["temporaryGcsBucket"] = args.bucket
        options["intermediateFormat"] = write["intermediate_format"]

    for key, option in (
        ("query_job_reservation", "queryJobReservation"),
        ("load_job_reservation", "loadJobReservation"),
    ):
        if key in write:
            options[option] = write[key]

    spark = SparkSession.builder.appName(args.batch).getOrCreate()
    spark.conf.set("spark.sql.sources.partitionOverwriteMode", partition_mode)
    version = spark._jvm.com.google.cloud.spark.bigquery.SparkBigQueryConnectorVersionProvider(
        spark.sparkContext._jsc.sc()
    ).getVersion()
    print(json.dumps({
        "scenario": args.scenario,
        "version": version,
        "mode": mode,
        "partitionOverwriteMode": partition_mode,
        "options": options,
    }), flush=True)

    expected_version = write.get("expected_connector_version")
    if expected_version and version.split()[0] != f"spark-bigquery-connector/{expected_version}":
        raise RuntimeError(f"Expected connector {expected_version}, loaded {version}")

    rows = [(10, "new", date(2026, 1, 1))]
    frame = spark.createDataFrame(rows, "id long, payload string, event_date date")
    frame.coalesce(1).write.format("bigquery").mode(mode).options(**options).save()
    print("Connector write succeeded.", flush=True)


if __name__ == "__main__":
    main()
