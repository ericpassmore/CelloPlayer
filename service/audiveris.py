"""Convert a PDF with Audiveris and pair MusicXML measures with PDF regions."""

from __future__ import annotations

import math
import os
import re
import signal
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from zipfile import BadZipFile, ZipFile

_MAX_XML_BYTES = 64 * 1024 * 1024
_SHEET_FIELD = re.compile(r"source-sheet-(\d+)")
_MOVEMENT_NUMBER = re.compile(r"\.mvt(\d+)$", re.IGNORECASE)

Region = dict[str, int | float]


class ScanError(Exception):
    """An Audiveris error with a short message suitable for a ticket response."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def scan_pdf(pdf: Path, output: Path, executable: str, timeout: float) -> dict:
    """Run Audiveris in its own process group so a timeout ends the scan."""
    pdf = pdf.resolve()
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    if os.sep in executable:
        executable = str(Path(executable).resolve())
    command = [
        executable,
        "-batch", "-transcribe", "-export",
        "-constant", "org.audiveris.omr.sheet.BookManager.useCompression=false",
        "-constant", "org.audiveris.omr.sheet.BookManager.useOpus=false",
        "-output", str(output), "--", str(pdf),
    ]
    environment = os.environ.copy()
    if sys.platform.startswith("linux"):
        # Audiveris 5.11 checks GTK display scaling before processing -batch.
        environment.setdefault("GDK_SCALE", "1")
    try:
        process = subprocess.Popen(
            command,
            cwd=pdf.parent,
            env=environment,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError as exc:
        raise ScanError("audiveris_unavailable", "The Audiveris worker could not start.") from exc

    try:
        status = process.wait(timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        finally:
            process.wait()
        raise ScanError("scan_timeout", "Audiveris did not finish within the scan time limit.") from exc
    if status != 0:
        raise ScanError("scan_failed", "Audiveris could not convert this PDF.")

    return read_exports(output, pdf.stem)


def read_exports(output: Path, source_stem: str) -> dict:
    """Read Audiveris's uncompressed MusicXML exports and its optional book."""
    paths = sorted(
        (p for p in output.iterdir() if p.is_file() and p.suffix.lower() in {".xml", ".musicxml"}),
        key=_movement_key,
    )
    if not paths:
        raise ScanError("no_score", "Audiveris did not export a MusicXML score for this PDF.")

    layout = MeasureLayout(output / f"{source_stem}.omr")
    movements = []
    total_bytes = 0
    for path in paths:
        try:
            total_bytes += path.stat().st_size
            if total_bytes > _MAX_XML_BYTES:
                raise ScanError("result_too_large", "The exported MusicXML exceeds the result size limit.")
            score = ET.parse(path).getroot()
        except (ET.ParseError, OSError) as exc:
            raise ScanError("invalid_score", "Audiveris returned an unreadable MusicXML score.") from exc
        if score.tag != "score-partwise":
            continue
        if not score.findall("./part/measure"):
            raise ScanError("invalid_score", "Audiveris returned a score without measures.")

        # The engine records absolute spool paths in these two source fields.
        source = score.find("./identification/source")
        if source is not None:
            source.text = "Score.pdf"
        for field in score.findall("./identification/miscellaneous/miscellaneous-field[@name='source-file']"):
            field.text = "Score.pdf"
        index = len(movements)
        movements.append({
            "id": index,
            "name": f"Movement {index + 1}",
            "musicxml": ET.tostring(score, encoding="unicode"),
            "measure_regions": layout.regions(score),
        })
    if not movements:
        raise ScanError("no_score", "Audiveris did not export a MusicXML score for this PDF.")
    if len(movements) == 1:
        movements[0]["name"] = "Score"
    return {"schema_version": 1, "movements": movements}


def _movement_key(path: Path) -> tuple[int, str]:
    match = _MOVEMENT_NUMBER.search(path.stem)
    return (int(match[1]) if match else 0, path.name)


def _float_attr(element: ET.Element | None, name: str) -> float | None:
    if element is None:
        return None
    try:
        value = float(element.get(name, ""))
    except ValueError:
        return None
    return value if math.isfinite(value) else None


class MeasureLayout:
    def __init__(self, archive: Path) -> None:
        self.archive = archive
        self.sheets: dict[int, dict[int, list[Region | None]]] = {}

    def regions(self, score: ET.Element) -> list[Region | None]:
        systems_by_sheet: dict[int, list[int]] = {}
        for field in score.findall("./identification/miscellaneous/miscellaneous-field"):
            match = _SHEET_FIELD.fullmatch(field.get("name", ""))
            if match is None:
                continue
            sheet = int(match[1])
            try:
                systems = [int(value) for value in (field.text or "").split()]
            except ValueError:
                continue
            if sheet > 0 and systems:
                systems_by_sheet[sheet] = systems

        regions = []
        for sheet, systems in sorted(systems_by_sheet.items()):
            if sheet not in self.sheets:
                self.sheets[sheet] = self._read_sheet(sheet)
            for system in systems:
                measured = self.sheets[sheet].get(system)
                if measured is None:
                    return []
                regions.extend(measured)

        # Compare ordinal counts, since book stack and MusicXML measure labels differ.
        part_counts = {len(part.findall("measure")) for part in score.findall("part")}
        return regions if len(regions) in part_counts else []

    def _read_sheet(self, number: int) -> dict[int, list[Region | None]]:
        member = f"sheet#{number}/sheet#{number}.xml"
        try:
            with ZipFile(self.archive) as book:
                info = book.getinfo(member)
                if info.file_size > _MAX_XML_BYTES:
                    return {}
                with book.open(info) as entry:
                    sheet = ET.parse(entry).getroot()
        except (BadZipFile, KeyError, ET.ParseError, OSError):
            return {}

        picture = sheet.find("picture")
        width, height = _float_attr(picture, "width"), _float_attr(picture, "height")
        if width is None or height is None or width <= 0 or height <= 0:
            return {}
        interline = _float_attr(sheet.find("./scale/interline"), "main")
        result = {}
        for system in sheet.findall("./page/system"):
            try:
                system_id = int(system.get("id", ""))
            except ValueError:
                continue
            result[system_id] = _system_regions(system, number - 1, width, height, interline)
        return result


def _system_regions(
    system: ET.Element, page: int, width: float, height: float, interline: float | None
) -> list[Region | None]:
    stacks = system.findall("stack")
    ordinates = [y for p in system.findall("./part/staff/lines/line/point") if (y := _float_attr(p, "y")) is not None]
    if not ordinates:
        return [None] * len(stacks)
    top, bottom = min(ordinates), max(ordinates)
    if bottom <= top:
        return [None] * len(stacks)
    padding = interline if interline is not None and interline > 0 else (bottom - top) / 4
    low, high = max(0.0, top - padding), min(height, bottom + padding)
    if high <= low:
        return [None] * len(stacks)

    regions = []
    for stack in stacks:
        left, right = _float_attr(stack, "left"), _float_attr(stack, "right")
        if left is None or right is None or min(width, right) <= max(0.0, left):
            regions.append(None)
            continue
        x = max(0.0, left)
        regions.append({
            "page_index": page,
            "x": x / width,
            "y": (height - high) / height,
            "width": (min(width, right) - x) / width,
            "height": (high - low) / height,
        })
    return regions
