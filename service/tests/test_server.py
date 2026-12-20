import hashlib
import io
import json
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from wsgiref.simple_server import make_server

from audiveris import ScanError
from jobs import JobStore
from server import ScanApplication, Settings


PDF = b"%PDF-1.4\n%%EOF\n"
FAILING_PDF = b"%PDF-1.4\n% scanner timeout fixture\n%%EOF\n"
MUSICXML = '<score-partwise version="4.0"><part id="P1"><measure number="1"/></part></score-partwise>'
REGION = {"page_index": 0, "x": 0.1, "y": 0.7, "width": 0.5, "height": 0.15}
RESULT = {
    "schema_version": 1,
    "movements": [{"id": 0, "name": "Score", "musicxml": MUSICXML, "measure_regions": [REGION]}],
}
TOKEN = "test-auth-token-0123456789abcdef"


def immediate_scan(pdf, output, executable, timeout):
    if pdf.read_bytes() == FAILING_PDF:
        raise ScanError("scan_timeout", "The PDF scan timed out.")
    return RESULT.copy()


class ServerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.settings = Settings(data_dir=Path(temporary.name), token=TOKEN, max_pdf_bytes=512, max_pending=4)

    @contextmanager
    def serve(self, scanner):
        with ScanApplication(self.settings, scanner=scanner) as app:
            with make_server("127.0.0.1", 0, app) as server:
                thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
                thread.start()
                try:
                    yield f"http://127.0.0.1:{server.server_port}"
                finally:
                    server.shutdown()
                    thread.join(timeout=5)

    def request(self, base, path, data=None, *, authenticated=True, content_type="application/pdf"):
        headers = {"Authorization": f"Bearer {TOKEN}"} if authenticated else {}
        if data is not None:
            headers["Content-Type"] = content_type
        request = Request(base + path, data=data, headers=headers)
        try:
            response = urlopen(request, timeout=5)
        except HTTPError as error:
            response = error
        with response:
            return response.code, json.loads(response.read())

    def submit(self, base, pdf=PDF):
        code, accepted = self.request(base, "/scans", pdf)
        self.assertEqual(code, 202)
        ticket = accepted["ticket"]
        self.assertTrue(ticket)
        self.assertEqual(accepted["status_url"], f"/scans/{ticket}")
        self.assertIn(accepted["status"], {"queued", "running"})
        return accepted["status_url"]

    def wait_for_status(self, base, status_url, target):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            code, status = self.request(base, status_url)
            self.assertEqual(code, 200)
            if status["status"] == target:
                return status
            self.assertNotIn(status["status"], {"completed", "failed"}, status)
            time.sleep(0.01)
        self.fail(f"Ticket never reached {target!r}")

    def test_manual_ticket_and_result_persist_after_restart(self):
        started = threading.Event()
        release = threading.Event()

        def scanner(pdf, output, executable, timeout):
            self.assertEqual(pdf.read_bytes(), PDF)
            started.set()
            if not release.wait(timeout=5):
                raise ScanError("fixture_timeout", "The test did not release the scan.")
            return RESULT.copy()

        with self.serve(scanner) as base:
            try:
                status_url = self.submit(base)
                self.assertTrue(started.wait(timeout=5))
                code, status = self.request(base, status_url)
                self.assertEqual(code, 200)
                self.assertEqual(status["status"], "running")
                code, _ = self.request(base, status_url + "/result")
                self.assertEqual(code, 409)
            finally:
                release.set()
            status = self.wait_for_status(base, status_url, "completed")
            code, result = self.request(base, status["result_url"])
            self.assertEqual(code, 200)
            self.assertEqual(result["schema_version"], 1)
            self.assertEqual(result["pdf_sha256"], hashlib.sha256(PDF).hexdigest())
            self.assertIn("coordinate_system", result)
            self.assertEqual(result["movements"], RESULT["movements"])

        with self.serve(immediate_scan) as base:
            code, recovered = self.request(base, status_url)
            self.assertEqual(code, 200)
            self.assertEqual(recovered["status"], "completed")
            self.assertEqual(self.request(base, recovered["result_url"]), (200, result))

    def test_interrupted_running_job_reuses_its_ticket(self):
        store = JobStore(self.settings.data_dir, self.settings.max_pending)
        # Claim a real queued job, then simulate a process stopping before publishing its result.
        with store.exclusive_access():
            job = store.submit(io.BytesIO(PDF), len(PDF))
            self.assertEqual(store.claim()["ticket"], job["ticket"])
            self.assertEqual(store.get(job["ticket"])["status"], "running")

        with self.serve(immediate_scan) as base:
            status = self.wait_for_status(base, f"/scans/{job['ticket']}", "completed")
            code, result = self.request(base, status["result_url"])
            self.assertEqual(code, 200)
            self.assertEqual(result["pdf_sha256"], hashlib.sha256(PDF).hexdigest())

    def test_invalid_uploads_and_unknown_ticket(self):
        with self.serve(immediate_scan) as base:
            self.assertEqual(self.request(base, "/scans", PDF, authenticated=False)[0], 401)
            self.assertEqual(self.request(base, "/scans", PDF, content_type="text/plain")[0], 415)
            self.assertEqual(self.request(base, "/scans", b"plain text")[0], 400)
            self.assertEqual(self.request(base, "/scans", PDF + b"x" * 512)[0], 413)
            self.assertEqual(self.request(base, "/scans/" + "0" * 32)[0], 404)
            status_url = self.submit(base)
            self.assertEqual(self.request(base, status_url, authenticated=False)[0], 401)
            self.assertEqual(self.request(base, status_url + "/result", authenticated=False)[0], 401)

    def test_failed_scan_does_not_block_next_job(self):
        with self.serve(immediate_scan) as base:
            failed_url = self.submit(base, FAILING_PDF)
            self.wait_for_status(base, failed_url, "failed")
            self.assertEqual(self.request(base, failed_url + "/result")[0], 409)
            next_url = self.submit(base)
            status = self.wait_for_status(base, next_url, "completed")
            self.assertEqual(self.request(base, status["result_url"])[0], 200)


if __name__ == "__main__":
    unittest.main()
