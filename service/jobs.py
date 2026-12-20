"""Durable tickets and the worker's private PDF spool."""

import contextlib
import fcntl
import hashlib
import json
import re
import shutil
import sqlite3
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import BinaryIO


TICKET = re.compile(r"[0-9a-f]{32}")


class InvalidPDF(Exception):
    pass


class QueueFull(Exception):
    pass


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


class JobStore:
    def __init__(self, directory: Path, max_pending: int):
        self.directory = directory.resolve()
        self.spool = self.directory / "uploads"
        self.database = self.directory / "jobs.sqlite3"
        self.max_pending = max_pending

    @contextlib.contextmanager
    def exclusive_access(self):
        """Only one service instance may recover and consume this queue."""
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        with (self.directory / ".service.lock").open("a+b") as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("Another scan service is already using this data directory.") from exc
            self.spool.mkdir(exist_ok=True, mode=0o700)
            self._initialize()
            yield

    @contextlib.contextmanager
    def _connect(self):
        with contextlib.closing(sqlite3.connect(self.database, timeout=5)) as database:
            database.row_factory = sqlite3.Row
            with database:
                yield database

    def _initialize(self):
        with self._connect() as database:
            database.execute("PRAGMA journal_mode=WAL")
            database.executescript("""
                CREATE TABLE IF NOT EXISTS scans (
                    ticket TEXT PRIMARY KEY,
                    status TEXT NOT NULL CHECK (status IN ('queued', 'running', 'completed', 'failed')),
                    pdf_sha256 TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    result TEXT,
                    error_code TEXT,
                    error_message TEXT
                );
                CREATE INDEX IF NOT EXISTS scans_queue ON scans (status, created_at, ticket);
            """)
            started = now()
            database.execute("""
                UPDATE scans SET status='failed', updated_at=?, error_code='scan_interrupted',
                    error_message='The worker stopped twice while scanning this PDF. Upload it again to retry.'
                WHERE status='running' AND attempts >= 2
            """, (started,))
            database.execute("""
                UPDATE scans SET status='queued', updated_at=? WHERE status='running'
            """, (started,))
            pending = {row["ticket"] for row in database.execute(
                "SELECT ticket FROM scans WHERE status='queued'"
            )}
        for folder in self.spool.iterdir():
            if TICKET.fullmatch(folder.name) and folder.name not in pending:
                self.cleanup(folder.name)

    def submit(self, stream: BinaryIO, byte_count: int) -> dict:
        if byte_count < 5:
            raise InvalidPDF("Upload a PDF with a valid %PDF- header.")
        header = stream.read(5)
        if header != b"%PDF-":
            raise InvalidPDF("Upload a PDF with a valid %PDF- header.")
        ticket = uuid.uuid4().hex
        folder = self.job_directory(ticket)
        folder.mkdir(mode=0o700)
        try:
            digest = hashlib.sha256(header)
            with (folder / "input.pdf").open("xb") as pdf:
                pdf.write(header)
                remaining = byte_count - len(header)
                while remaining:
                    data = stream.read(min(remaining, 64 * 1024))
                    if not data:
                        raise InvalidPDF("The upload ended before its declared length.")
                    pdf.write(data)
                    digest.update(data)
                    remaining -= len(data)
            created = now()
            signature = digest.hexdigest()
            with self._connect() as database:
                database.execute("BEGIN IMMEDIATE")
                pending = database.execute(
                    "SELECT count(*) FROM scans WHERE status IN ('queued', 'running')"
                ).fetchone()[0]
                if pending >= self.max_pending:
                    raise QueueFull("The scan queue is full. Try again after a scan finishes.")
                database.execute("""
                    INSERT INTO scans(ticket,status,pdf_sha256,created_at,updated_at)
                    VALUES (?, 'queued', ?, ?, ?)
                """, (ticket, signature, created, created))
        except BaseException:
            self.cleanup(ticket)
            raise
        return {"ticket": ticket, "status": "queued", "pdf_sha256": signature,
                "created_at": created, "updated_at": created}

    def claim(self) -> sqlite3.Row | None:
        with self._connect() as database:
            database.execute("BEGIN IMMEDIATE")
            job = database.execute("""
                SELECT ticket, pdf_sha256 FROM scans WHERE status='queued' ORDER BY created_at,ticket LIMIT 1
            """).fetchone()
            if job is not None:
                database.execute("""
                    UPDATE scans SET status='running', updated_at=?, attempts=attempts+1 WHERE ticket=?
                """, (now(), job["ticket"]))
            return job

    def get(self, ticket: str, *, include_result: bool = False) -> dict | None:
        with self._connect() as database:
            extra = ", result" if include_result else ""
            job = database.execute(
                "SELECT ticket,status,pdf_sha256,created_at,updated_at,error_code,error_message"
                + extra + " FROM scans WHERE ticket=?", (ticket,)
            ).fetchone()
            return dict(job) if job is not None else None

    def complete(self, ticket: str, result: dict):
        encoded = json.dumps(result, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
        with self._connect() as database:
            database.execute("UPDATE scans SET status='completed', updated_at=?, result=? WHERE ticket=?",
                             (now(), encoded, ticket))
        self.cleanup(ticket)

    def fail(self, ticket: str, code: str, message: str):
        with self._connect() as database:
            database.execute("""
                UPDATE scans SET status='failed', updated_at=?, error_code=?, error_message=? WHERE ticket=?
            """, (now(), code, message, ticket))
        self.cleanup(ticket)

    def job_directory(self, ticket: str) -> Path:
        if not TICKET.fullmatch(ticket):
            raise ValueError("Invalid scan ticket")
        return self.spool / ticket

    def cleanup(self, ticket: str):
        shutil.rmtree(self.job_directory(ticket), ignore_errors=True)
