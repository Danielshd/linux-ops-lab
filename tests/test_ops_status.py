"""Tests for the ops-status service. Run with: python3 -m unittest discover tests"""

import importlib.util
import json
import pathlib
import threading
import unittest
import urllib.error
import urllib.request

APP = pathlib.Path(__file__).parent.parent / "ansible/roles/app/files/ops_status.py"
spec = importlib.util.spec_from_file_location("ops_status", APP)
ops_status = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ops_status)


class OpsStatusTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ops_status.make_server("127.0.0.1", 0)  # port 0: any free port
        cls.base = f"http://127.0.0.1:{cls.server.server_address[1]}"
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def get(self, path):
        try:
            with urllib.request.urlopen(self.base + path, timeout=5) as resp:
                return resp.status, resp.headers, resp.read().decode()
        except urllib.error.HTTPError as err:
            return err.code, err.headers, err.read().decode()

    def test_health(self):
        status, _, body = self.get("/health")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body), {"status": "ok"})

    def test_root_reports_host_and_uptime(self):
        status, headers, body = self.get("/")
        data = json.loads(body)
        self.assertEqual(status, 200)
        self.assertEqual(headers["Content-Type"], "application/json")
        self.assertEqual(data["service"], "ops-status")
        self.assertIn("host", data)
        self.assertGreaterEqual(data["uptime_seconds"], 0)
        self.assertEqual(len(data["load_average"]), 3)

    def test_unknown_path_is_404(self):
        status, _, body = self.get("/nope")
        self.assertEqual(status, 404)
        self.assertEqual(json.loads(body), {"error": "not found"})

    def test_query_string_is_ignored_for_routing(self):
        status, _, _ = self.get("/health?probe=1")
        self.assertEqual(status, 200)

    def test_metrics_count_requests_by_route(self):
        self.get("/health")
        self.get("/does-not-exist-1")
        self.get("/does-not-exist-2")
        status, headers, body = self.get("/metrics")
        self.assertEqual(status, 200)
        self.assertTrue(headers["Content-Type"].startswith("text/plain"))
        self.assertIn("# TYPE ops_status_requests_total counter", body)
        self.assertRegex(body, r'ops_status_requests_total\{route="/health",code="200"\} \d+')
        # unknown paths share one label, so they cannot blow up cardinality
        self.assertRegex(body, r'ops_status_requests_total\{route="other",code="404"\} [2-9]\d*')
        self.assertNotIn("does-not-exist", body)


if __name__ == "__main__":
    unittest.main()
