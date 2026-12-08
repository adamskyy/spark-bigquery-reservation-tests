"""Check Dataproc and BigQuery evidence against the scenario's write path."""

import argparse
import json
from pathlib import Path
from typing import Any, Literal, TypedDict


class Scenario(TypedDict):
    mode: str
    fixture: str
    stages: list[str]
    rows: list[int]


class Run(TypedDict):
    table: str
    reservations: dict[str, str]


class JobStatus(TypedDict, total=False):
    state: str
    errorResult: dict[str, str]


class Job(TypedDict):
    type: str
    sql: str | None
    statement_type: str | None
    write_disposition: str | None
    parent_job_id: str | None
    job: dict[str, str]
    destination: dict[str, str] | None
    requested_reservation: str | None
    actual_reservation: str | None
    status: JobStatus


class Result(TypedDict):
    verdict: Literal["PASS", "FAIL", "ERROR"]
    outcome: str


SCENARIOS: dict[str, Scenario] = json.loads(
    Path(__file__).with_name("scenarios.json").read_text()
)
FIXTURES: dict[str, list[int] | None] = {
    "existing": [1],
    "partitioned": [1, 2],
    "missing": None,
}


def row_ids(rows: list[dict[str, Any]] | None) -> list[int] | None:
    return None if rows is None else sorted(int(row["id"]) for row in rows)


def is_dr_rejection(job: Job) -> bool:
    message = (
        job["status"]
        .get("errorResult", {})
        .get("message", "")
        .lower()
        .replace("_", " ")
    )
    return "enterprise plus" in message and (
        "failover dataset" in message or "disaster recovery" in message
    )


def stage_name(job: Job) -> str:
    if job["type"] == "QUERY":
        token = (job["sql"] or "").split(maxsplit=1)
        fallback = token[0].upper() if token else "QUERY"
        return job["statement_type"] or (
            "SCRIPT" if fallback == "DECLARE" else fallback
        )
    return job["type"]


def destination(job: Job) -> str:
    table = job["destination"] or {}
    return ".".join(table.get(key, "") for key in ("projectId", "datasetId", "tableId"))


def check_routed_job(
    job: Job,
    stage: str,
    children: list[Job],
    requested: str,
    target: str,
    *,
    temporary_load: bool,
) -> None:
    if job["status"].get("state") != "DONE" or job["status"].get("errorResult"):
        raise ValueError(f"{stage} did not complete successfully")
    if stage == "SCRIPT":
        merges = [child for child in children if stage_name(child) == "MERGE"]
        if len(merges) != 1:
            raise ValueError("Expected one MERGE child of the overwrite script")
        job = merges[0]
        if job["status"].get("state") != "DONE" or job["status"].get("errorResult"):
            raise ValueError("MERGE child did not complete successfully")

    _, project, _, region, _, name = requested.split("/")
    if job["actual_reservation"] not in (
        requested,
        f"{project}:{region}.{name}",
        f"{project}:region-{region}.{name}",
    ):
        raise ValueError(
            f"{stage} used {job['actual_reservation']!r}, expected {requested}"
        )
    if temporary_load:
        if not job["destination"] or destination(job) == target:
            raise ValueError("Expected a load into a temporary table")
    elif destination(job) != target:
        raise ValueError(f"{stage} wrote to {destination(job)}, expected {target}")


def check_path(scenario: Scenario, run: Run, jobs: list[Job]) -> bool:
    """Return whether the batch should succeed. Raise ValueError for inconsistent job evidence."""
    roots = [job for job in jobs if not job["parent_job_id"]]
    root_ids = {job["job"]["jobId"] for job in roots}
    for job in jobs:
        parent = job["parent_job_id"]
        if parent and parent not in root_ids:
            raise ValueError(f"Missing parent {parent} for job {job['job']['jobId']}")
    options = run["reservations"]
    for index, stage in enumerate(scenario["stages"]):
        if index >= len(roots) or stage_name(roots[index]) != stage:
            raise ValueError(f"Expected {stage} at stage {index + 1}")
        job = roots[index]
        requested = options.get(
            "loadJobReservation" if stage == "LOAD" else "queryJobReservation"
        )
        if job["requested_reservation"] != requested:
            raise ValueError(
                f"{stage} requested {job['requested_reservation']!r}, expected {requested!r}"
            )
        children = [
            child for child in jobs if child["parent_job_id"] == job["job"]["jobId"]
        ]
        if stage in ("LOAD", "SELECT"):
            disposition = (
                "WRITE_APPEND" if scenario["mode"] == "append" else "WRITE_TRUNCATE"
            )
            if job["write_disposition"] != disposition:
                raise ValueError(f"{stage} expected {disposition}")
        if not requested:
            if (
                job["status"].get("state") != "DONE"
                or not job["status"].get("errorResult")
                or not any(is_dr_rejection(j) for j in [job, *children])
            ):
                raise ValueError(
                    f"Expected the Managed DR reservation rejection at {stage}"
                )
            if len(roots) != index + 1:
                raise ValueError(f"Unexpected job after rejected {stage}")
            return False

        check_routed_job(
            job,
            stage,
            children,
            requested,
            run["table"],
            temporary_load=(stage == "LOAD" and "SCRIPT" in scenario["stages"]),
        )

    if len(roots) != len(scenario["stages"]):
        raise ValueError("Unexpected additional BigQuery job")
    return True


def evaluate(
    scenario: Scenario,
    run: Run,
    jobs: list[Job],
    state: str,
    before: list[int] | None,
    after: list[int] | None,
    submission_exit: int,
) -> Result:
    if before != FIXTURES[scenario["fixture"]]:
        return {"verdict": "ERROR", "outcome": f"Unexpected starting rows {before}"}
    try:
        success = check_path(scenario, run, jobs)
    except ValueError as exc:
        return {"verdict": "FAIL", "outcome": str(exc)}
    expected_state = "SUCCEEDED" if success else "FAILED"
    if state != expected_state or (submission_exit == 0) != success:
        return {
            "verdict": "FAIL",
            "outcome": f"Expected {expected_state}, got {state} (exit {submission_exit})",
        }
    expected_rows = scenario["rows"] if success else before
    if after != expected_rows:
        return {
            "verdict": "FAIL",
            "outcome": f"Expected rows {expected_rows}, got {after}",
        }
    return {
        "verdict": "PASS",
        "outcome": "Write succeeded" if success else "Expected reservation rejection",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["ready", "evaluate"])
    parser.add_argument("scenario", choices=SCENARIOS)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    directory: Path = args.directory

    def read(name: str) -> Any:
        return json.loads((directory / f"{name}.json").read_text())

    scenario = SCENARIOS[args.scenario]
    details: dict[str, Any] = {}
    try:
        run, jobs = read("run"), read("jobs")
        if args.command == "ready":
            check_path(scenario, run, jobs)
            # Give late metadata the full polling window before accepting zero jobs.
            return 0 if jobs else 1
        execution = read("execution")
        if execution["collection_exit"]:
            raise ValueError("Evidence collection failed")
        state, after = read("batch")["state"], row_ids(read("after"))
        details = {
            "batch": state,
            "stages": [stage_name(j) for j in jobs],
            "rows": after,
        }
        result = evaluate(
            scenario,
            run,
            jobs,
            state,
            row_ids(read("before")),
            after,
            execution["submission_exit"],
        )
    except (OSError, ValueError, KeyError, TypeError) as exc:
        if args.command == "ready":
            return 1
        result = {"verdict": "ERROR", "outcome": str(exc)}
    (directory / "result.json").write_text(
        json.dumps({**details, **result}, indent=2) + "\n"
    )
    print(f"{args.scenario} {result['verdict']}: {result['outcome']}")
    return int(result["verdict"] != "PASS")


if __name__ == "__main__":
    raise SystemExit(main())
