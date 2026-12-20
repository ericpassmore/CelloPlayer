# Cello Player scan service

This service accepts a PDF, runs Audiveris in a background worker, and returns MusicXML with normalized measure rectangles for the source PDF. Jobs and completed results are stored on disk in SQLite. Keep the ticket to check progress later or after an app restart.

## Run on Linux

The Docker image uses the [official Audiveris 5.11.0 Ubuntu amd64 release](https://github.com/Audiveris/audiveris/releases/tag/5.11.0). From the repository root, run the following on a Linux Docker host.

```sh
docker build --platform linux/amd64 -t cello-scan service
export CELLO_SCAN_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
docker volume create cello-scan-data
docker run --init --stop-timeout 310 --platform linux/amd64 --name cello-scan \
  -p 127.0.0.1:8080:8080 -e CELLO_SCAN_TOKEN \
  -v cello-scan-data:/var/lib/cello-scan cello-scan
```

Keep the same token in your deployment configuration for future starts. The example publishes the service on localhost. For a remote iOS client, put it behind an HTTPS reverse proxy and provide the token through the client's secure configuration. One token grants access to this deployment. Use separate authentication and job ownership before sharing a deployment with independent users.

For a native install, install [Audiveris for Linux](https://audiveris.github.io/audiveris/_pages/tutorials/install/binaries/) and Python 3.11 or later. Then run these commands with `CELLO_SCAN_TOKEN` set as above.

```sh
cd service
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -r requirements.txt
AUDIVERIS_EXECUTABLE=/opt/audiveris/bin/Audiveris python server.py
```

The bundled Linux image reads musical notation. For OCR of printed score labels, configure `TESSDATA_PREFIX` with legacy-compatible Tesseract trained data. Audiveris 5.11.0 uses the legacy OCR engine for text, and the bundled Ubuntu English model only provides LSTM data.

### Configuration

| Environment variable | Default in a native install | Purpose |
| --- | --- | --- |
| `CELLO_SCAN_TOKEN` | Required | Shared bearer token |
| `CELLO_SCAN_HOST` | `127.0.0.1` | Bind address |
| `CELLO_SCAN_PORT` | `8080` | Listen port |
| `CELLO_SCAN_DATA_DIR` | `~/.local/share/cello-scan` | Private state directory |
| `AUDIVERIS_EXECUTABLE` | `audiveris` on `PATH` | Audiveris batch launcher |
| `CELLO_SCAN_MAX_PDF_BYTES` | `26214400` | Maximum upload size |
| `CELLO_SCAN_MAX_PENDING` | `16` | Maximum queued and running jobs combined |
| `CELLO_SCAN_TIMEOUT_SECONDS` | `300` | Audiveris time limit for one PDF |

Run one instance per data directory. An interrupted running job is requeued once when the service restarts. Temporary PDFs and Audiveris outputs are removed when a scan completes or fails. The database retains the result for later download. Keep the data directory on a persistent local filesystem.

## HTTP API

Every scan endpoint uses `Authorization: Bearer <token>`. Upload the raw PDF as `application/pdf` with a `Content-Length`.

| Request | Response |
| --- | --- |
| `POST /scans` | `202 Accepted` with `ticket`, `status`, `pdf_sha256`, timestamps, and `status_url`. `Location` points to the status URL. |
| `GET /scans/{ticket}` | `200 OK` with `queued`, `running`, `completed`, or `failed`. Completed tickets include `result_url`. Failed tickets include an error code and message. |
| `GET /scans/{ticket}/result` | `200 OK` with the result. `409 Conflict` with the ticket status before completion or after failure. |
| `GET /healthz` | `200 OK` while the HTTP service is available. |

Submit the PDF, keep the returned `status_url`, and use it each time the user taps **Check Progress**. Once the response includes `result_url`, fetch and save the result.

```sh
base=http://127.0.0.1:8080
curl --fail-with-body -H "Authorization: Bearer $CELLO_SCAN_TOKEN" \
  -H 'Content-Type: application/pdf' --data-binary @'score.pdf' "$base/scans"

# Copy the ticket from the upload response.
ticket='YOUR_TICKET_ID'
curl --fail-with-body -H "Authorization: Bearer $CELLO_SCAN_TOKEN" "$base/scans/$ticket"
curl --fail-with-body -H "Authorization: Bearer $CELLO_SCAN_TOKEN" "$base/scans/$ticket/result"
```

An invalid or missing token returns `401`. An unknown ticket returns `404`. A wrong upload type returns `415`, an invalid PDF upload returns `400`, and an oversized request returns `413`. A full queue returns `503` and a `Retry-After` header. HTTP servers or proxies can reject requests before they reach the API.

### Result format

```json
{
  "schema_version": 1,
  "pdf_sha256": "<hex SHA-256 digest of the uploaded PDF>",
  "coordinate_system": {"unit": "normalized", "origin": "lower-left", "page_index_base": 0, "box": "crop-box"},
  "movements": [
    {
      "id": 0,
      "name": "Score",
      "musicxml": "<score-partwise>…</score-partwise>",
      "measure_regions": [
        {"page_index": 0, "x": 0.106, "y": 0.519, "width": 0.420, "height": 0.137},
        {"page_index": 0, "x": 0.526, "y": 0.519, "width": 0.368, "height": 0.137}
      ]
    }
  ]
}
```

`measure_regions` follows the order of the written measures in the movement's MusicXML. Each rectangle uses zero-based PDF page indexing and coordinates normalized to the displayed crop box, with its origin at the lower left. For a rotated page, map the rectangle back to PDF page space with the inverse crop-box drawing transform, as Cello Player's macOS PDF view does. A `null` entry marks a measure with missing geometry. An empty array means the layout could not be aligned confidently to the movement. The MusicXML remains available for playback in both cases. If a part has a different measure count from the region list, skip the PDF overlay for that part.

The client can compare `pdf_sha256` with its original PDF and cache the score locally. The service returns recognition output. Score corrections and playback stay in the client.

## Tests

```sh
cd service
python3 -m unittest discover -s tests -v
```

These tests use a fake scan worker for HTTP behavior and synthetic Audiveris exports for geometry. Audiveris is needed for an end-to-end scan with a real PDF.
