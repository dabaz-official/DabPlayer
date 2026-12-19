#!/usr/bin/env python3
"""Local HTTP fixture server with single-range support for the Phase 0 spike.

Features:
- GET and HEAD for files under --root
- Accept-Ranges: bytes and 206 Partial Content for a single byte range
- 416 Range Not Satisfiable with Content-Range: bytes */<size>
- optional --rate to throttle response bodies (bytes per second)
- one log line per request to stderr
"""

from __future__ import annotations

import argparse
import mimetypes
import sys
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit

CONTENT_TYPES = {
    ".mp3": "audio/mpeg",
    ".m4a": "audio/mp4",
    ".mp4": "audio/mp4",
    ".aac": "audio/aac",
    ".wav": "audio/wav",
    ".json": "application/json",
}

CHUNK_SIZE = 16 * 1024

ICY_STATIC_HEADERS = (
    ("icy-name", "DabPlayer Test Radio"),
    ("icy-genre", "Synthwave"),
    ("icy-br", "128"),
    ("ice-url", "http://example.test/radio"),
)

ICY_TITLES = (
    ("Artist One - Song One", "http://example.test/song-one"),
    ("Artist Two - Song Two", "http://example.test/song-two"),
    ("Artist Three - O'Reilly", "http://example.test/song-three"),
    ("Artist Four - 你好", "http://example.test/song-four"),
)


class FixtureServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, root: Path, rate: int, quiet: bool):
        super().__init__(address, FixtureRequestHandler)
        self.root = root.resolve()
        self.rate = rate
        self.quiet = quiet
        self.icy_lock = threading.Lock()
        self.icy_drop_counts: dict[str, int] = {}
        self.range_fault_lock = threading.Lock()
        self.range_fault_counts: dict[str, int] = {}


class FixtureRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server: FixtureServer

    def log_message(self, format: str, *args) -> None:  # noqa: A002
        # Request lines are emitted by _log_access instead.
        pass

    def do_HEAD(self) -> None:  # noqa: N802
        self._handle(send_body=False)

    def do_GET(self) -> None:  # noqa: N802
        self._handle(send_body=True)

    def _resolve_path(self) -> Path | None:
        raw_path = unquote(urlsplit(self.path).path)
        relative = raw_path.lstrip("/")
        candidate = (self.server.root / relative).resolve()
        try:
            candidate.relative_to(self.server.root)
        except ValueError:
            return None
        if not candidate.is_file():
            return None
        return candidate

    def _parse_range(self, header: str | None, size: int) -> tuple[int, int] | None | str:
        """Return (start, end) inclusive, None for no range, or 'invalid'."""
        if header is None:
            return None
        if not header.startswith("bytes="):
            return "invalid"
        spec = header[len("bytes="):].strip()
        if "," in spec:
            return "invalid"
        start_text, _, end_text = spec.partition("-")
        try:
            if start_text == "":
                if end_text == "":
                    return "invalid"
                suffix = int(end_text)
                if suffix <= 0:
                    return "invalid"
                start = max(0, size - suffix)
                end = size - 1
            else:
                start = int(start_text)
                end = int(end_text) if end_text else size - 1
        except ValueError:
            return "invalid"
        if start < 0 or end < start or start >= size:
            return "invalid"
        return start, min(end, size - 1)

    @staticmethod
    def _query_int(query: dict, name: str, default: int) -> int:
        raw = query.get(name)
        if not raw:
            return default
        try:
            return int(raw[0])
        except ValueError:
            return default

    @staticmethod
    def _query_float(query: dict, name: str, default: float) -> float:
        raw = query.get(name)
        if not raw:
            return default
        try:
            return float(raw[0])
        except ValueError:
            return default

    def _range_fault(
        self,
        query: dict,
        range_header: str | None,
    ) -> tuple[str, int, int] | None:
        mode = query.get("range_fail_mode", [None])[0]
        if mode is None or self.command != "GET" or range_header is None:
            return None
        after = max(0, self._query_int(query, "range_fail_after", 0))
        remaining = self._query_int(query, "range_fail_remaining", 1)
        with self.server.range_fault_lock:
            index = self.server.range_fault_counts.get(self.path, 0)
            self.server.range_fault_counts[self.path] = index + 1
        if index < after:
            return None
        failure_number = index - after
        if remaining >= 0 and failure_number >= remaining:
            return None
        status_code = self._query_int(query, "range_fail_status", 500)
        truncate_bytes = self._query_int(query, "range_fail_truncate_bytes", 0)
        return mode, status_code, truncate_bytes

    def _send_range_fault_status(
        self,
        status_code: int,
        range_header: str | None,
    ) -> None:
        if status_code < 400 or status_code > 599:
            status_code = 500
        self.send_response(status_code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", "0")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()
        self._log_access(range_header, status_code, 0)

    def _send_range_as_ok(
        self,
        path: Path,
        content_type: str,
        size: int,
        range_header: str | None,
    ) -> None:
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", content_type)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(size))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()
        self._log_access(range_header, HTTPStatus.OK, size)
        if self.command == "HEAD":
            return
        try:
            with path.open("rb") as handle:
                while True:
                    chunk = handle.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            return

    def _send_truncated_range(
        self,
        path: Path,
        start: int,
        end: int,
        size: int,
        content_type: str,
        truncate_bytes: int,
        range_header: str | None,
    ) -> None:
        length = max(0, end - start + 1)
        self.send_response(HTTPStatus.PARTIAL_CONTENT)
        self.send_header("Content-Type", content_type)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()
        self._log_access(range_header, HTTPStatus.PARTIAL_CONTENT, length)
        if length == 0:
            return
        send_length = truncate_bytes if truncate_bytes > 0 else max(1, length // 2)
        send_length = min(send_length, length)
        try:
            with path.open("rb") as handle:
                handle.seek(start)
                data = handle.read(send_length)
                if data:
                    self.wfile.write(data)
                    self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            return

    def _handle(self, *, send_body: bool) -> None:
        path = self._resolve_path()
        if path is None:
            self._send_simple(HTTPStatus.NOT_FOUND, b"not found")
            return
        query = parse_qs(urlsplit(self.path).query)
        if query.get("icy", ["0"])[0] == "1":
            self._handle_icy(path, query, send_body=send_body)
            return

        size = path.stat().st_size
        range_header = self.headers.get("Range")
        parsed_range = self._parse_range(range_header, size)
        if parsed_range == "invalid":
            self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
            self.send_header("Content-Range", f"bytes */{size}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            self._log_access(None, HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE, 0)
            return

        content_type = CONTENT_TYPES.get(path.suffix.lower())
        if content_type is None:
            content_type = mimetypes.guess_type(path.name)[0] or "application/octet-stream"

        if self.command == "GET" and range_header is not None:
            range_fault = self._range_fault(query, range_header)
            if range_fault is not None and send_body:
                mode, status_code, truncate_bytes = range_fault
                if mode == "status":
                    self._send_range_fault_status(status_code, range_header)
                    return
                if mode == "ok200":
                    self._send_range_as_ok(path, content_type, size, range_header)
                    return
                if mode == "truncate":
                    if parsed_range is None:
                        start, end = 0, size - 1
                    else:
                        start, end = parsed_range
                    self._send_truncated_range(
                        path, start, end, size, content_type, truncate_bytes, range_header
                    )
                    return
            stall_ms = self._query_float(query, "range_stall_ms", 0.0)
            if stall_ms > 0 and send_body:
                time.sleep(stall_ms / 1000.0)

        if parsed_range is None:
            start, end = 0, size - 1
            status = HTTPStatus.OK
        else:
            start, end = parsed_range
            status = HTTPStatus.PARTIAL_CONTENT

        length = max(0, end - start + 1)
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        if status == HTTPStatus.PARTIAL_CONTENT:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        self._log_access(range_header, status, length)

        if not send_body or length == 0:
            return

        remaining = length
        position = start
        started = time.monotonic()
        sent = 0
        chunk_size = CHUNK_SIZE
        if self.server.rate > 0:
            # About 20 chunks per second so throttling stays smooth on small files.
            chunk_size = max(1, min(CHUNK_SIZE, self.server.rate // 20))
        with path.open("rb") as handle:
            handle.seek(position)
            while remaining > 0:
                chunk = handle.read(min(chunk_size, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    return
                remaining -= len(chunk)
                sent += len(chunk)
                if self.server.rate > 0:
                    target_elapsed = sent / self.server.rate
                    delay = target_elapsed - (time.monotonic() - started)
                    if delay > 0:
                        time.sleep(delay)

    def _build_icy_body(self, data: bytes, metaint: int) -> bytes:
        body = bytearray()
        position = 0
        block_index = 0
        while position < len(data):
            take = min(metaint, len(data) - position)
            body.extend(data[position:position + take])
            position += take
            if take == metaint:
                title, url = ICY_TITLES[block_index % len(ICY_TITLES)]
                block_index += 1
                text = f"StreamTitle='{title}';StreamUrl='{url}';".encode("utf-8")
                units = max(1, (len(text) + 15) // 16)
                if units > 255:
                    units = 255
                    text = text[: units * 16]
                padded = text.ljust(units * 16, b"\x00")
                body.append(units)
                body.extend(padded)
        return bytes(body)

    def _handle_icy(self, path: Path, query: dict, *, send_body: bool) -> None:
        try:
            metaint = int(query.get("metaint", ["2048"])[0])
        except ValueError:
            metaint = 2048
        if metaint <= 0:
            metaint = 2048
        try:
            drop_after_bytes = int(query.get("drop_after_bytes", ["0"])[0])
        except ValueError:
            drop_after_bytes = 0
        try:
            delay_ms = float(query.get("delay_ms", ["0"])[0])
        except ValueError:
            delay_ms = 0.0
        try:
            drop_delay_ms = float(query.get("drop_delay_ms", ["0"])[0])
        except ValueError:
            drop_delay_ms = 0.0
        drop_once = query.get("drop_once", ["0"])[0] == "1"
        try:
            drop_count = int(query.get("drop_count", ["0"])[0])
        except ValueError:
            drop_count = 0
        if drop_once:
            drop_count = max(drop_count, 1)

        do_drop = False
        if send_body and drop_after_bytes > 0:
            if drop_count > 0:
                with self.server.icy_lock:
                    count = self.server.icy_drop_counts.get(self.path, 0)
                    if count < drop_count:
                        self.server.icy_drop_counts[self.path] = count + 1
                        do_drop = True
            else:
                do_drop = True
        body = self._build_icy_body(path.read_bytes(), metaint) if send_body else None

        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "audio/mpeg")
        self.send_header("Cache-Control", "no-store")
        for name, value in ICY_STATIC_HEADERS:
            self.send_header(name, value)
        self.send_header("icy-metaint", str(metaint))
        if do_drop and body is not None:
            # Declare a larger body and close early so URLSession reports a
            # transport error instead of a clean EOF.
            self.send_header("Content-Length", str(len(body) + 64 * 1024))
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()

        if not send_body or body is None:
            self._log_access(self.headers.get("Range"), HTTPStatus.OK, 0)
            return

        payload = body[:drop_after_bytes] if do_drop else body
        self._log_access(self.headers.get("Range"), HTTPStatus.OK, len(payload))
        chunk_size = 512 if delay_ms > 0 else len(payload)
        position = 0
        try:
            while position < len(payload):
                chunk = payload[position:position + chunk_size]
                position += len(chunk)
                self.wfile.write(chunk)
                self.wfile.flush()
                if delay_ms > 0:
                    time.sleep(delay_ms / 1000.0)
            if do_drop and drop_delay_ms > 0:
                time.sleep(drop_delay_ms / 1000.0)
        except (BrokenPipeError, ConnectionResetError):
            return

    def _send_simple(self, status: HTTPStatus, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self._log_access(None, status, len(body))

    def _log_access(self, range_header: str | None, status, length: int) -> None:
        if self.server.quiet:
            return
        sys.stderr.write(
            f"{self.command} {urlsplit(self.path).path} "
            f"range={range_header or '-'} status={int(status)} bytes={length}\n"
        )
        sys.stderr.flush()


def main() -> None:
    parser = argparse.ArgumentParser(description="Serve local audio fixtures over HTTP.")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "Fixtures",
        help="directory to serve (default: Spike/Fixtures)",
    )
    parser.add_argument("--bind", default="127.0.0.1", help="bind address (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8765, help="port; 0 picks a free port (default: 8765)")
    parser.add_argument(
        "--rate",
        type=int,
        default=0,
        help="throttle body to this many bytes per second; 0 is unlimited (default: 0)",
    )
    parser.add_argument("--quiet", action="store_true", help="suppress request logging")
    args = parser.parse_args()

    root = args.root.expanduser().resolve()
    if not root.is_dir():
        sys.exit(f"error: root directory does not exist: {root}")

    server = FixtureServer((args.bind, args.port), root, args.rate, args.quiet)
    host, port = server.server_address[:2]
    print(f"serving {root} at http://{host}:{port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
