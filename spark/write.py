"""Dataproc entry point for a single reservation test write."""

import argparse
import json
from datetime import date
from typing import TypedDict

from pyspark.sql import SparkSession


class WriteConfig(TypedDict):
    mode: str
    partition_mode: str
    options: dict[str, str]
    version: str


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("batch")
    parser.add_argument("config", type=json.loads)
    args = parser.parse_args()
    config: WriteConfig = args.config
    spark = SparkSession.builder.appName(args.batch).getOrCreate()
    spark.conf.set("spark.sql.sources.partitionOverwriteMode", config["partition_mode"])
    version = spark._jvm.com.google.cloud.spark.bigquery.SparkBigQueryConnectorVersionProvider(
        spark.sparkContext._jsc.sc()
    ).getVersion()
    print(
        json.dumps(
            {"batch": args.batch, "version": version, "options": config["options"]}
        ),
        flush=True,
    )
    if version.split()[0] != f"spark-bigquery-connector/{config['version']}":
        raise RuntimeError(f"Expected {config['version']}, loaded {version}")
    frame = spark.createDataFrame(
        [(10, "new", date(2026, 1, 1))], "id long, payload string, event_date date"
    )
    frame.coalesce(1).write.format("bigquery").mode(config["mode"]).options(
        **config["options"]
    ).save()


if __name__ == "__main__":
    main()
