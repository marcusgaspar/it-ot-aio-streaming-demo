"""Offline regressions for fresh end-to-end data, routing and HTTP-200 partial-query errors."""

from contextlib import redirect_stdout
from datetime import datetime, timezone
from io import StringIO
import unittest

from tools import validate_environment as validation


def healthy_rows():
    timestamp = datetime.now(timezone.utc).isoformat()
    return [{"Layer": layer, "Asset": asset, "Count": 5, "Last": timestamp, "Invalid": 0, "Seq": 10}
            for layer, asset in (("raw", "britador01"), ("raw", "transportador02"),
                                 ("ctx", "britador01"), ("ctx", "transportador02"),
                                 ("agg", "britador01"), ("canary", "edge"))]


def response(rows):
    columns = ["Layer", "Asset", "Count", "Last", "Invalid", "Seq"]
    return {"Tables": [{"TableName": "PrimaryResult",
                        "Columns": [{"ColumnName": key} for key in columns],
                        "Rows": [[row[key] for key in columns] for row in rows]}]}


class FabricValidationTests(unittest.TestCase):
    def test_six_expected_flows_pass_without_quarantine_or_events(self):
        rows = validation.query_rows(response(healthy_rows()))
        results = []
        with redirect_stdout(StringIO()):
            validation.ingestion(validation.Config({}), rows, results)
        self.assertEqual(validation.exit_code(results), 0)
        self.assertTrue(any("permitido" in result.detail for result in results))

    def test_missing_asset_and_bad_routing_block_readiness(self):
        rows = healthy_rows()
        rows.pop(1)
        rows[0]["Invalid"] = 1
        results = []
        with redirect_stdout(StringIO()):
            validation.ingestion(validation.Config({}), rows, results)
        self.assertEqual(validation.exit_code(results), 1)
        self.assertEqual(sum(result.status == "FAIL" for result in results), 2)

    def test_http_200_with_partial_kql_result_is_rejected(self):
        for extra in ({"HasErrors": True}, {"Exceptions": ["partial result"]}):
            with self.subTest(extra=extra):
                with self.assertRaises(validation.CheckFailure):
                    validation.query_rows(response(healthy_rows()) | extra)
        payload = response(healthy_rows())
        payload["Tables"].append({"TableName": "QueryStatus", "Rows": [["error"]]})
        with self.assertRaises(validation.CheckFailure):
            validation.query_rows(payload)

    def test_truncated_row_is_not_silently_zipped(self):
        payload = response(healthy_rows())
        payload["Tables"][0]["Rows"][0].pop()
        with self.assertRaisesRegex(validation.CheckFailure, "truncada"):
            validation.query_rows(payload)

    def test_canary_must_advance_both_sequence_and_real_timestamp(self):
        initial = {"Seq": 10, "Last": "2026-12-09T12:00:00Z"}
        self.assertTrue(validation.canary_advanced(initial, {"Seq": 11, "Last": "2026-12-09T12:00:00.100Z"}))
        self.assertFalse(validation.canary_advanced(initial, {"Seq": 10, "Last": "2026-12-09T12:00:01Z"}))
        self.assertFalse(validation.canary_advanced(initial, {"Seq": 11, "Last": "2026-12-09T12:00:00Z"}))
        selected = validation.canary_sample([
            {"Layer": "canary", "Asset": "client", "Seq": 100},
            {"Layer": "canary", "Asset": "edge", "Seq": 11},
        ])
        self.assertEqual(selected["Seq"], 11)


if __name__ == "__main__":
    unittest.main()
