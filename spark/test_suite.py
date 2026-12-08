import unittest

from suite import SCENARIOS, Job, Run, evaluate

RESOURCE = "projects/p/locations/eu/reservations/r"
TARGET = {"projectId": "p", "datasetId": "d", "tableId": "t"}


def job(stage: str, parent: str | None = None) -> Job:
    return {
        "type": "LOAD" if stage == "LOAD" else "QUERY",
        "statement_type": stage,
        "sql": None,
        "write_disposition": "WRITE_TRUNCATE",
        "parent_job_id": parent,
        "job": {"jobId": stage},
        "destination": {**TARGET, "tableId": "tmp"} if stage == "LOAD" else TARGET,
        "requested_reservation": RESOURCE,
        "actual_reservation": "p:eu.r",
        "status": {"state": "DONE"},
    }


class StorageOnlyTest(unittest.TestCase):
    def test_labeled_child_without_parent(self) -> None:
        run: Run = {"table": "p.d.t", "reservations": {}}
        for jobs, expected in [([], "PASS"), ([job("SELECT", "SCRIPT")], "FAIL")]:
            with self.subTest(jobs=jobs):
                result = evaluate(
                    SCENARIOS["D1"], run, jobs, "SUCCEEDED", [1], [1, 10], 0
                )
                self.assertEqual(result["verdict"], expected)


class PartitionOverwriteTest(unittest.TestCase):
    def setUp(self) -> None:
        self.run_info: Run = {
            "table": "p.d.t",
            "reservations": {
                "loadJobReservation": RESOURCE,
                "queryJobReservation": RESOURCE,
            },
        }
        self.jobs = [
            job("LOAD"),
            job("SCRIPT"),
            job("SELECT", "SCRIPT"),
            job("MERGE", "SCRIPT"),
        ]
        self.jobs[1]["actual_reservation"] = None

    def verdict(self, success: bool = True, after: list[int] | None = None) -> str:
        rows = [2, 10] if success else [1, 2]
        return evaluate(
            SCENARIOS["I3"],
            self.run_info,
            self.jobs,
            "SUCCEEDED" if success else "FAILED",
            [1, 2],
            rows if after is None else after,
            int(not success),
        )["verdict"]

    def test_select_child_allowed(self) -> None:
        self.assertEqual(self.verdict(), "PASS")

    def test_wrong_rows(self) -> None:
        self.assertEqual(self.verdict(after=[999]), "FAIL")

    def test_wrong_load_destination(self) -> None:
        self.jobs[0]["destination"] = TARGET
        self.assertEqual(self.verdict(), "FAIL")

    def test_missing_merge_child(self) -> None:
        self.jobs.pop()
        self.assertEqual(self.verdict(), "FAIL")

    def test_wrong_merge_parent(self) -> None:
        self.jobs[-1]["parent_job_id"] = "other"
        self.assertEqual(self.verdict(), "FAIL")

    def test_wrong_actual_reservation(self) -> None:
        self.jobs[-1]["actual_reservation"] = "p:eu.other"
        self.assertEqual(self.verdict(), "FAIL")

    def test_query_only_rejection(self) -> None:
        del self.run_info["reservations"]["loadJobReservation"]
        self.jobs = self.jobs[:1]
        self.jobs[0]["requested_reservation"] = None
        self.jobs[0]["status"]["errorResult"] = {
            "message": "Enterprise Plus required for failover dataset"
        }
        self.assertEqual(self.verdict(False), "PASS")
        self.assertEqual(self.verdict(False, [999]), "FAIL")
        self.jobs[0]["status"]["errorResult"] = {"message": "Permission denied"}
        self.assertEqual(self.verdict(False), "FAIL")

    def test_load_only_rejection(self) -> None:
        del self.run_info["reservations"]["queryJobReservation"]
        self.jobs = self.jobs[:3]
        self.jobs[1]["requested_reservation"] = None
        self.jobs[1]["status"]["errorResult"] = {"message": "Script failed"}
        self.jobs[2]["status"]["errorResult"] = {
            "message": "Enterprise Plus required for failover dataset"
        }
        self.assertEqual(self.verdict(False), "PASS")
