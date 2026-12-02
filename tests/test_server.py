import json
import sys
import threading
import unittest
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import server  # noqa: E402


class PayloadTest(unittest.TestCase):
    def test_health_is_liveness_only(self) -> None:
        status, body = server.payload("/health")
        self.assertEqual(status, 200)
        self.assertEqual(body["status"], "ok")
        self.assertNotIn("color", body)

    def test_version_reports_the_image_identity(self) -> None:
        status, body = server.payload("/version")
        self.assertEqual(status, 200)
        self.assertIn("version", body)
        self.assertIn("color", body)

    def test_unknown_path(self) -> None:
        status, body = server.payload("/admin")
        self.assertEqual(status, 404)
        self.assertEqual(body["error"], "not_found")


class HttpTest(unittest.TestCase):
    def test_health_endpoint(self) -> None:
        httpd = server.make_server("127.0.0.1", 0)
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(httpd.shutdown)
        self.addCleanup(httpd.server_close)
        port = httpd.server_address[1]
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health") as response:
            body = json.load(response)
            self.assertEqual(response.status, 200)
        self.assertEqual(body, {"status": "ok"})


if __name__ == "__main__":
    unittest.main()
