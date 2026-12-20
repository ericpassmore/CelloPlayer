FROM ubuntu:24.04

# The official Audiveris 5.11.0 Linux package targets x86-64.
RUN test "$(dpkg --print-architecture)" = amd64 || { echo 'Build with --platform linux/amd64' >&2; exit 1; }
# The package registers a desktop entry and MIME type even on headless Ubuntu.
RUN export DEBIAN_FRONTEND=noninteractive \
    && mkdir -p /usr/share/applications /usr/share/desktop-directories /usr/share/mime/packages \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl fontconfig fonts-dejavu-core python3 python3-venv tesseract-ocr-eng \
    && curl --fail --silent --show-error --location \
        --output /tmp/audiveris.deb \
        https://github.com/Audiveris/audiveris/releases/download/5.11.0/Audiveris-5.11.0-ubuntu24.04-x86_64.deb \
    && echo 'f20113aaa33b3149ec8d6a09b2a7963360e65fafd92d69389987a85bbc3ec7a3  /tmp/audiveris.deb' | sha256sum --check \
    && apt-get install -y --no-install-recommends /tmp/audiveris.deb \
    && test -x /opt/audiveris/bin/Audiveris \
    && test -r /usr/share/tesseract-ocr/5/tessdata/eng.traineddata \
    && rm -rf /tmp/audiveris.deb /var/lib/apt/lists/*

RUN useradd --system --uid 10001 --user-group --create-home --shell /usr/sbin/nologin cello \
    && install -d -m 0700 -o cello -g cello /var/lib/cello-scan \
        /home/cello/.cache /home/cello/.config /home/cello/.local /home/cello/.local/share
ENV HOME=/home/cello \
    LANG=C.UTF-8 \
    GDK_SCALE=1 \
    PYTHONUNBUFFERED=1 \
    TESSDATA_PREFIX=/usr/share/tesseract-ocr/5/tessdata \
    AUDIVERIS_EXECUTABLE=/opt/audiveris/bin/Audiveris \
    CELLO_SCAN_DATA_DIR=/var/lib/cello-scan \
    CELLO_SCAN_HOST=0.0.0.0 \
    CELLO_SCAN_PORT=8080

WORKDIR /app
COPY requirements.txt ./
RUN python3 -m venv /opt/venv \
    && /opt/venv/bin/python -m pip install --no-cache-dir -r requirements.txt
COPY server.py audiveris.py jobs.py ./
USER cello
VOLUME ["/var/lib/cello-scan"]
EXPOSE 8080
CMD ["/opt/venv/bin/python", "server.py"]
