"""Offline tests for dashboard bindings and safety, not a substitute for KQL execution."""

import base64
from contextlib import redirect_stderr, redirect_stdout
import importlib.util
from io import StringIO
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


MODULE_PATH = Path(__file__).resolve().parents[1] / "fabric" / "build_dashboard.py"
SPEC = importlib.util.spec_from_file_location("demo_dashboard", MODULE_PATH)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("Dashboard builder could not be loaded.")
dashboard = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = dashboard
SPEC.loader.exec_module(dashboard)
DATABASE_ID = "00000000-0000-0000-0000-000000000002"


class DashboardTests(unittest.TestCase):
    def build(self):
        return dashboard.build_dashboard(
            "https://example.z1.kusto.fabric.microsoft.com",
            "00000000-0000-0000-0000-000000000001", DATABASE_ID, "Demo")

    def test_native_fabric_source_uses_item_id_and_rejects_database_display_name(self):
        source = self.build()["dataSources"][0]
        self.assertEqual(source["kind"], "kusto-trident")
        self.assertEqual(source["database"], DATABASE_ID)
        with self.assertRaisesRegex(ValueError, "ID do item KQLDatabase"):
            dashboard.build_dashboard("https://example.z1.kusto.fabric.microsoft.com",
                                      "00000000-0000-0000-0000-000000000001", "uns", "Demo")

    def test_three_pages_fifteen_tiles_and_every_binding_resolves(self):
        result = self.build()
        self.assertEqual(len(result["pages"]), 3)
        self.assertEqual(len(result["tiles"]), 15)
        queries = {query["id"]: query for query in result["queries"]}
        pages = {page["id"] for page in result["pages"]}
        source_id = result["dataSources"][0]["id"]
        for tile in result["tiles"]:
            self.assertIn(tile["pageId"], pages)
            query = queries[tile["queryRef"]["queryId"]]
            self.assertEqual(query["dataSource"]["dataSourceId"], source_id)
            self.assertEqual(query["usedVariables"], ["_startTime", "_endTime"])
        self.assertEqual(result["autoRefresh"]["defaultInterval"], "30s")
        self.assertEqual(result["autoRefresh"]["minInterval"], "30s")

    def test_tiles_do_not_overlap_on_the_same_page(self):
        result = self.build()
        for index, tile in enumerate(result["tiles"]):
            a = tile["layout"]
            self.assertLessEqual(a["x"] + a["width"], 12)
            for other in result["tiles"][index + 1:]:
                if tile["pageId"] != other["pageId"]:
                    continue
                b = other["layout"]
                overlap = (a["x"] < b["x"] + b["width"] and b["x"] < a["x"] + a["width"]
                           and a["y"] < b["y"] + b["height"] and b["y"] < a["y"] + a["height"])
                self.assertFalse(overlap, (tile["title"], other["title"]))

    def test_creation_payload_round_trips_and_has_only_the_new_definition(self):
        result = self.build()
        payload = dashboard.creation_payload(result)
        part = payload["definition"]["parts"][0]
        self.assertEqual(part["path"], "RealTimeDashboard.json")
        self.assertEqual(json.loads(base64.b64decode(part["payload"])), result)
        self.assertNotIn("id", payload)
        self.assertEqual(payload["displayName"], "Demo")

    def test_query_catalogue_rejects_missing_duplicate_or_management_blocks(self):
        for content in (
            "// @tile assets\nprint x=1\n",
            "// @tile assets\n_startTime _endTime\n// @tile assets\n_startTime _endTime\n",
            "// @tile assets\n.drop table canary\n_startTime _endTime\n",
        ):
            with self.subTest(content=content), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "queries.kql"
                path.write_text(content, encoding="utf-8")
                with self.assertRaises(ValueError):
                    dashboard.load_queries(path)

    def test_non_eventhouse_urls_or_invalid_workspace_ids_are_rejected(self):
        for uri in ("http://example.z1.kusto.fabric.microsoft.com", "https://unrelated.invalid",
                    "https://user:password@example.z1.kusto.fabric.microsoft.com",
                    "https://example.z1.kusto.fabric.microsoft.com/path"):
            with self.subTest(uri=uri), self.assertRaises(ValueError):
                dashboard.build_dashboard(uri, "00000000-0000-0000-0000-000000000001", DATABASE_ID, "Demo")
        with self.assertRaises(ValueError):
            dashboard.build_dashboard("https://example.z1.kusto.fabric.microsoft.com", "invalid", DATABASE_ID, "Demo")

    def test_cli_prevents_environment_bound_export_inside_the_repository(self):
        destination = MODULE_PATH.with_name("must-not-be-created.json")
        args = ["build_dashboard.py", "--cluster-uri", "https://example.z1.kusto.fabric.microsoft.com",
                "--workspace-id", "00000000-0000-0000-0000-000000000001",
                "--database-id", DATABASE_ID, "--output", str(destination)]
        with patch.object(sys, "argv", args), redirect_stderr(StringIO()):
            with self.assertRaises(SystemExit) as error:
                dashboard.main()
        self.assertEqual(error.exception.code, 2)
        self.assertFalse(destination.exists())

    def test_cli_does_not_overwrite_an_existing_export(self):
        with tempfile.TemporaryDirectory() as directory:
            destination = Path(directory) / "dashboard.json"
            destination.write_text("existing", encoding="utf-8")
            args = ["build_dashboard.py", "--cluster-uri", "https://example.z1.kusto.fabric.microsoft.com",
                    "--workspace-id", "00000000-0000-0000-0000-000000000001",
                    "--database-id", DATABASE_ID, "--output", str(destination)]
            with patch.object(sys, "argv", args), redirect_stdout(StringIO()):
                with self.assertRaises(FileExistsError):
                    dashboard.main()
            self.assertEqual(destination.read_text(encoding="utf-8"), "existing")


if __name__ == "__main__":
    unittest.main()
