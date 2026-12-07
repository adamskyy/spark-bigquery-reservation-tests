import argparse
import json
import re
import shutil
from pathlib import Path


MANIFEST = json.loads(Path(__file__).with_name("scenarios.json").read_text())


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def selected_scenarios(selection):
    scenarios = MANIFEST["scenarios"]
    return list(scenarios) if selection == "all" else [selection]


def row_ids(rows):
    return None if rows is None else sorted(int(row["id"]) for row in rows)


def job_statement(job):
    if job["statement_type"]:
        return job["statement_type"]
    sql = (job["sql"] or "").split(maxsplit=1)
    return sql[0].upper() if sql else None


def reservation_rejection(job):
    error = (job["status"] or {}).get("errorResult") or {}
    message = (error.get("message") or "").lower()
    return ("enterprise_plus" in message or "enterprise plus" in message) and (
        "failover dataset" in message or "disaster recovery" in message
    )


def evaluate(evidence, scenario, runner_exit):
    config = MANIFEST["scenarios"][scenario]
    result = {
        "scenario": scenario,
        "description": config["description"],
        "expected_jobs": config["expected_jobs"],
        "rows_after_success": config["rows_after_success"],
        "runner_exit": runner_exit,
    }
    files = ("run", "batch", "before", "after", "jobs", "execution")
    missing = []
    for name in files:
        try:
            result[name] = json.loads((evidence / f"{name}.json").read_text())
        except (OSError, ValueError):
            missing.append(f"{name}.json")

    if missing:
        return {**result, "verdict": "ERROR", "outcome": f"Missing or invalid evidence: {', '.join(missing)}"}

    baseline = MANIFEST["baseline"]
    on_baseline = result["run"]["connector_version"] == baseline["connector_version"]
    expected = config.get("baseline_outcome") if on_baseline else None
    result["expected_outcome"] = expected
    result["reservation_configuration"] = baseline["reservation_configuration"]
    jobs = result["jobs"]
    state = result["batch"]["state"]
    if result["execution"]["collection_exit"]:
        return {**result, "verdict": "ERROR", "outcome": "Evidence collection failed"}
    if on_baseline and config["expected_jobs"] and not jobs:
        return {**result, "verdict": "ERROR", "outcome": "Expected BigQuery job evidence missing. See log"}

    fixture_rows = {"existing": [1], "partitioned": [1, 2], "missing": None}
    if row_ids(result["before"]) != fixture_rows[config["fixture"]]:
        return {**result, "verdict": "ERROR", "outcome": "Unexpected starting table rows"}

    rejection = next((job for job in jobs if reservation_rejection(job)), None)
    if state == "SUCCEEDED" and runner_exit == 0:
        actual = "success"
        outcome = "Write succeeded"
    elif state == "FAILED" and rejection is not None:
        actual = "reservation_rejection"
        outcome = f"{rejection['type']} rejected by Enterprise Plus requirement"
        expects_query = any(job["type"] == "QUERY" for job in config["expected_jobs"])
        observed_query = any(job["type"] == "QUERY" for job in jobs)
        if rejection["type"] == "LOAD" and expects_query and not observed_query:
            outcome += ". MERGE untested"
    else:
        return {**result, "verdict": "ERROR", "outcome": f"Unexpected batch outcome ({state}). See log"}

    result["actual_outcome"] = actual
    if expected is None:
        return {**result, "verdict": "OBSERVED", "outcome": outcome}
    if actual != expected:
        return {**result, "verdict": "FAIL", "outcome": f"{outcome}. Expected {expected.replace('_', ' ')}"}

    expected_jobs = config["expected_jobs"]
    if len(jobs) != len(expected_jobs) or any(
        job["type"] != wanted["type"]
        or ("statement" in wanted and job_statement(job) != wanted["statement"])
        or ("write_disposition" in wanted and job["write_disposition"] != wanted["write_disposition"])
        for job, wanted in zip(jobs, expected_jobs)
    ):
        return {**result, "verdict": "FAIL", "outcome": f"{outcome}. Unexpected BigQuery job path"}

    if rejection is not None and rejection["requested_reservation"] is not None:
        return {**result, "verdict": "FAIL", "outcome": f"{outcome}. Job explicitly requested a reservation"}

    expected_rows = config["rows_after_success"] if actual == "success" else row_ids(result["before"])
    if row_ids(result["after"]) != expected_rows:
        return {**result, "verdict": "FAIL", "outcome": f"{outcome}. Unexpected final table rows"}

    return {**result, "verdict": "PASS", "outcome": outcome}


def markdown_cell(value):
    return str(value).replace("|", r"\|").replace("\n", " ")


def summarize(results_dir, output, selection, matrix_status):
    output.mkdir(parents=True, exist_ok=True)
    logs = output / "logs"
    logs.mkdir(exist_ok=True)
    results = []
    for scenario in selected_scenarios(selection):
        attempts = {}
        for folder in results_dir.glob(f"reservation-test-{scenario}-attempt-*"):
            match = re.fullmatch(r".+-attempt-(\d+)", folder.name)
            if match:
                attempts[int(match[1])] = folder
        if not attempts:
            results.append({
                "scenario": scenario,
                "description": MANIFEST["scenarios"][scenario]["description"],
                "verdict": "ERROR",
                "outcome": "Scenario artifact missing. See workflow job",
            })
            continue

        attempt = max(attempts)
        folder = attempts[attempt]
        try:
            result = json.loads((folder / "result.json").read_text())
        except (OSError, ValueError):
            result = {
                "scenario": scenario,
                "description": MANIFEST["scenarios"][scenario]["description"],
                "verdict": "ERROR",
                "outcome": "Scenario result missing or invalid. See workflow job",
            }
        result["attempt"] = attempt
        transcript = folder / "transcript.log"
        if transcript.is_file():
            path = logs / f"{scenario}.log"
            shutil.copyfile(transcript, path)
            result["transcript"] = str(path.relative_to(output))
        results.append(result)

    write_json(output / "results.json", {"matrix_status": matrix_status, "scenarios": results})
    lines = [
        "## Spark BigQuery reservation tests",
        "",
        "| Scenario | Description | Connector | Batch | BigQuery path | Result | Final row IDs | Verdict |",
        "| --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for result in results:
        run = result.get("run", {})
        jobs = result.get("jobs", [])
        stages = (
            " ".join(filter(None, (job["type"], job_statement(job), job["write_disposition"])))
            for job in jobs
        )
        path = ", ".join(dict.fromkeys(stages))
        if not path and result.get("actual_outcome") == "success":
            path = "No labeled BigQuery jobs" if result["expected_jobs"] else "Storage Write API only"
        rows = row_ids(result.get("after"))
        row_text = ", ".join(map(str, rows)) if rows is not None else "—"
        values = (
            result["scenario"], result["description"], run.get("connector_version", "—"),
            result.get("batch", {}).get("state", "—"), path or "—", result["outcome"],
            row_text, result["verdict"],
        )
        lines.append("| " + " | ".join(map(markdown_cell, values)) + " |")
    if matrix_status != "success":
        lines.extend(["", f"Scenario jobs reported **{matrix_status}**. See the workflow jobs for details."])
    (output / "summary.md").write_text("\n".join(lines) + "\n")
    return matrix_status != "success" or any(result["verdict"] in {"FAIL", "ERROR"} for result in results)


def main():
    parser = argparse.ArgumentParser()
    subcommands = parser.add_subparsers(dest="command", required=True)
    choices = list(MANIFEST["scenarios"])
    plan = subcommands.add_parser("plan")
    plan.add_argument("selection", choices=["all", *choices])
    assess = subcommands.add_parser("evaluate")
    assess.add_argument("scenario", choices=choices)
    assess.add_argument("evidence", type=Path)
    assess.add_argument("runner_exit", type=int)
    report = subcommands.add_parser("summarize")
    report.add_argument("selection", choices=["all", *choices])
    report.add_argument("results_dir", type=Path)
    report.add_argument("output", type=Path)
    report.add_argument("matrix_status")
    args = parser.parse_args()

    if args.command == "plan":
        print(json.dumps({"scenario": selected_scenarios(args.selection)}, separators=(",", ":")))
        return 0
    if args.command == "evaluate":
        result = evaluate(args.evidence, args.scenario, args.runner_exit)
        write_json(args.evidence / "result.json", result)
        print(f"{result['scenario']} {result['verdict']}: {result['outcome']}")
        return result["verdict"] in {"FAIL", "ERROR"}
    return summarize(args.results_dir, args.output, args.selection, args.matrix_status)


if __name__ == "__main__":
    raise SystemExit(main())
