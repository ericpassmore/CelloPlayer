"""HTTP API and background conversion worker for Cello Player."""

import hmac
import json
import logging
import os
import re
import signal
import sys
import tempfile
import threading
from dataclasses import dataclass
from http import HTTPStatus
from pathlib import Path
from typing import Callable

from audiveris import ScanError, scan_pdf
from jobs import InvalidPDF, JobStore, QueueFull


LOG = logging.getLogger("cello-scan")
TICKET_PATH = re.compile(r"/scans/([0-9a-f]{32})(/result)?")
COORDINATES = {"unit": "normalized", "origin": "lower-left", "page_index_base": 0, "box": "crop-box"}


@dataclass(frozen=True, kw_only=True)
class Settings:
    data_dir: Path
    token: str
    host: str = "127.0.0.1"
    port: int = 8080
    max_pdf_bytes: int = 25 * 1024 * 1024
    max_pending: int = 16
    executable: str = "audiveris"
    scan_timeout: float = 300

    @classmethod
    def from_environment(cls):
        return cls(
            data_dir=Path(os.getenv("CELLO_SCAN_DATA_DIR", str(Path.home() / ".local/share/cello-scan"))),
            token=os.getenv("CELLO_SCAN_TOKEN", ""),
            host=os.getenv("CELLO_SCAN_HOST", "127.0.0.1"),
            port=int(os.getenv("CELLO_SCAN_PORT", "8080")),
            max_pdf_bytes=int(os.getenv("CELLO_SCAN_MAX_PDF_BYTES", str(25 * 1024 * 1024))),
            max_pending=int(os.getenv("CELLO_SCAN_MAX_PENDING", "16")),
            executable=os.getenv("AUDIVERIS_EXECUTABLE", "audiveris"),
            scan_timeout=int(os.getenv("CELLO_SCAN_TIMEOUT_SECONDS", "300")),
        )

    def __post_init__(self):
        if not re.fullmatch(r"[!-~]+", self.token):
            raise ValueError("Set CELLO_SCAN_TOKEN to a non-empty ASCII bearer token without spaces.")
        if not 1 <= self.port <= 65535 or not 5 <= self.max_pdf_bytes or not 1 <= self.max_pending:
            raise ValueError("Port, upload limit, and queue capacity must be positive and valid.")
        if not 0 < self.scan_timeout < float("inf"):
            raise ValueError("The scan timeout must be finite and positive.")


class ScanApplication:
    def __init__(self, settings: Settings, *, scanner: Callable[[Path, Path, str, float], dict] = scan_pdf):
        self.settings = settings
        self.store = JobStore(settings.data_dir, settings.max_pending)
        self.scanner = scanner
        self.token = settings.token.encode("ascii")
        self.stop = threading.Event()
        self.wake = threading.Event()

    def __enter__(self):
        self.lease = self.store.exclusive_access()
        self.lease.__enter__()
        self.worker = threading.Thread(target=self._work, name="audiveris-worker")
        try:
            self.worker.start()
        except BaseException:
            self.lease.__exit__(*sys.exc_info())
            raise
        return self

    def __exit__(self, exc_type, exc, traceback):
        self.stop.set()
        self.wake.set()
        self.worker.join()
        self.lease.__exit__(exc_type, exc, traceback)

    def _work(self):
        while not self.stop.is_set():
            self.wake.clear()
            try:
                job = self.store.claim()
                if job is not None:
                    self._scan(job["ticket"], job["pdf_sha256"])
                    continue
            except Exception:
                LOG.exception("Couldn’t process the scan queue")
            self.wake.wait(timeout=1)

    def _scan(self, ticket: str, signature: str):
        folder = self.store.job_directory(ticket)
        pdf = folder / "input.pdf"
        try:
            if not pdf.is_file():
                raise ScanError("upload_missing", "The uploaded PDF is missing. Upload it again to retry.")
            with tempfile.TemporaryDirectory(prefix="scan-", dir=folder) as output:
                result = self.scanner(pdf, Path(output), self.settings.executable, self.settings.scan_timeout)
            result.update({"pdf_sha256": signature, "coordinate_system": COORDINATES})
            self.store.complete(ticket, result)
            LOG.info("Scan %s completed", ticket)
        except ScanError as error:
            self.store.fail(ticket, error.code, error.message)
            LOG.warning("Scan %s failed (%s)", ticket, error.code)
        except Exception:
            LOG.exception("Scan %s failed unexpectedly", ticket)
            self.store.fail(ticket, "scan_failed", "The server couldn’t finish this scan. Upload the PDF again to retry.")

    @staticmethod
    def _json(start, code: int, payload: dict, headers: tuple = ()):
        body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        start(f"{code} {HTTPStatus(code).phrase}", [
            ("Content-Type", "application/json; charset=utf-8"), ("Content-Length", str(len(body))),
            ("Cache-Control", "no-store"), *headers,
        ])
        return [body]

    def _error(self, start, code: int, kind: str, message: str, headers: tuple = ()):
        return self._json(start, code, {"error": {"code": kind, "message": message}}, headers)

    @staticmethod
    def _status(job: dict) -> dict:
        result = {key: job[key] for key in ("ticket", "status", "created_at", "updated_at", "pdf_sha256")}
        result["status_url"] = f"/scans/{job['ticket']}"
        if job["status"] == "completed":
            result["result_url"] = result["status_url"] + "/result"
        if job["status"] == "failed":
            result["error"] = {"code": job["error_code"], "message": job["error_message"]}
        return result

    def __call__(self, environ, start):
        try:
            return self._dispatch(environ, start)
        except Exception:
            LOG.exception("Scan API request failed")
            return self._error(start, 500, "server_error", "The scan service couldn’t complete this request.")

    def _dispatch(self, environ, start):
        path = environ["PATH_INFO"]
        method = environ["REQUEST_METHOD"]
        if path == "/healthz" and method == "GET":
            return self._json(start, 200, {"status": "ok"})
        scheme, _, credential = environ.get("HTTP_AUTHORIZATION", "").partition(" ")
        if scheme.lower() != "bearer" or not hmac.compare_digest(credential.strip().encode("latin-1"), self.token):
            return self._error(start, 401, "unauthorized", "A valid bearer token is required.",
                               (("WWW-Authenticate", 'Bearer realm="cello-scan"'),))
        if path == "/scans":
            if method != "POST":
                return self._error(start, 405, "method_not_allowed", "Use POST to submit a PDF.", (("Allow", "POST"),))
            return self._submit(environ, start)
        match = TICKET_PATH.fullmatch(path)
        if not match:
            return self._error(start, 404, "not_found", "No scan resource at this URL.")
        if method != "GET":
            return self._error(start, 405, "method_not_allowed", "Use GET to retrieve a scan.", (("Allow", "GET"),))
        ticket, wants_result = match.groups()
        job = self.store.get(ticket, include_result=bool(wants_result))
        if job is None:
            return self._error(start, 404, "unknown_ticket", "No scan exists for this ticket.")
        if not wants_result:
            return self._json(start, 200, self._status(job))
        if job["status"] != "completed":
            return self._json(start, 409, self._status(job))
        return self._json(start, 200, json.loads(job["result"]))

    def _submit(self, environ, start):
        content_type = environ.get("CONTENT_TYPE", "").split(";", 1)[0].strip().lower()
        if content_type != "application/pdf":
            return self._error(start, 415, "invalid_content_type", "Send the PDF as an application/pdf request body.")
        size = environ.get("CONTENT_LENGTH", "")
        if not size:
            return self._error(start, 411, "length_required", "Provide a Content-Length for the PDF upload.")
        if not re.fullmatch(r"[0-9]+", size):
            return self._error(start, 400, "invalid_length", "Content-Length must be a non-negative integer.")
        size = size.lstrip("0") or "0"
        limit = str(self.settings.max_pdf_bytes)
        if len(size) > len(limit) or int(size) > self.settings.max_pdf_bytes:
            return self._error(start, 413, "pdf_too_large", "The PDF exceeds this server’s upload limit.")
        try:
            job = self.store.submit(environ["wsgi.input"], int(size))
        except InvalidPDF as error:
            return self._error(start, 400, "invalid_pdf", str(error))
        except QueueFull as error:
            return self._error(start, 503, "queue_full", str(error), (("Retry-After", "30"),))
        self.wake.set()
        status = self._status(job)
        return self._json(start, 202, status, (("Location", status["status_url"]),))


def main():
    from waitress import serve

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    try:
        settings = Settings.from_environment()
        # Let the active conversion reach a recorded terminal state on graceful shutdown.
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        with ScanApplication(settings) as app:
            serve(app, host=settings.host, port=settings.port, max_request_body_size=settings.max_pdf_bytes,
                  max_request_header_size=16 * 1024, connection_limit=50, channel_timeout=60)
    except (ValueError, RuntimeError) as exc:
        raise SystemExit(str(exc)) from exc


if __name__ == "__main__":
    main()
