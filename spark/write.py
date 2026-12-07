import argparse
import json
from datetime import date

from pyspark.sql import SparkSession


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("scenario", choices=("D1", "D2", "D3", "D4", "D5", "I1", "I2", "I3"))
    parser.add_argument("table")
    parser.add_argument("batch")
    parser.add_argument("bucket")
    args = parser.parse_args()

    direct = args.scenario.startswith("D")
    mode = "append" if args.scenario in ("D1", "D4", "I1") else "overwrite"
    partition_mode = "dynamic" if args.scenario in ("D3", "I3") else "static"
    options = {
        "table": args.table,
        "parentProject": args.table.split(".", 1)[0],
        "writeMethod": "direct" if direct else "indirect",
        "bigQueryJobLabel.reservation_test": args.batch,
    }
    if direct:
        options["writeAtLeastOnce"] = "true" if args.scenario == "D4" else "false"
    else:
        options["temporaryGcsBucket"] = args.bucket
        options["intermediateFormat"] = "parquet"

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

    rows = [(10, "new", date(2026, 1, 1))]
    frame = spark.createDataFrame(rows, "id long, payload string, event_date date")
    frame.coalesce(1).write.format("bigquery").mode(mode).options(**options).save()
    print("Connector write succeeded.", flush=True)


if __name__ == "__main__":
    main()
