#!/usr/bin/env python3
"""Isolated regression tests for scripts/model-routing-guard.py."""

from __future__ import annotations

import gzip
import http.client
import importlib.util
import json
import os
import tempfile
import threading
import tomllib
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]
GUARD_PATH = REPO_ROOT / "scripts" / "model-routing-guard.py"
SPEC = importlib.util.spec_from_file_location("model_routing_guard", GUARD_PATH)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError(f"Unable to load guard module from {GUARD_PATH}")
guard = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(guard)


class UpstreamHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: object) -> None:
        return

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or "0")
        body = self.rfile.read(length)
        self.server.requests.append(  # type: ignore[attr-defined]
            {
                "path": self.path,
                "headers": {name.lower(): value for name, value in self.headers.items()},
                "body": body,
            }
        )
        if self.path.startswith("/v1/stream-delayed"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            first = b"data: first\n\n"
            self.wfile.write(f"{len(first):X}\r\n".encode("ascii"))
            self.wfile.write(first)
            self.wfile.write(b"\r\n")
            self.wfile.flush()
            self.server.stream_first_sent.set()  # type: ignore[attr-defined]
            self.server.stream_release.wait(timeout=3)  # type: ignore[attr-defined]
            second = b"data: second\n\n"
            self.wfile.write(f"{len(second):X}\r\n".encode("ascii"))
            self.wfile.write(second)
            self.wfile.write(b"\r\n")
            self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return
        if self.path.startswith("/v1/stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for chunk in (b"data: one\n\n", b"data: two\n\n"):
                self.wfile.write(f"{len(chunk):X}\r\n".encode("ascii"))
                self.wfile.write(chunk)
                self.wfile.write(b"\r\n")
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return
        payload = json.dumps(
            {
                "ok": True,
                "echo_model": json.loads(body).get("model"),
            }
        ).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
        self.wfile.flush()


class GuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_dir = tempfile.TemporaryDirectory()
        self.log_file = Path(self.temp_dir.name) / "guard.log"
        self.upstream = ThreadingHTTPServer(("127.0.0.1", 0), UpstreamHandler)
        self.upstream.daemon_threads = True
        self.upstream.requests = []  # type: ignore[attr-defined]
        self.upstream.stream_first_sent = threading.Event()  # type: ignore[attr-defined]
        self.upstream.stream_release = threading.Event()  # type: ignore[attr-defined]
        self.upstream_thread = threading.Thread(target=self.upstream.serve_forever, daemon=True)
        self.upstream_thread.start()
        upstream_port = self.upstream.server_address[1]
        args = guard.parse_args(
            [
                "--listen-host",
                "127.0.0.1",
                "--listen-port",
                "0",
                "--upstream",
                f"http://127.0.0.1:{upstream_port}",
                "--log-file",
                str(self.log_file),
            ]
        )
        self.settings = guard.GuardSettings(args)
        self.server = guard.GuardHTTPServer(("127.0.0.1", 0), self.settings)
        self.server_port = self.server.server_address[1]
        self.server_thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.server_thread.start()

    def tearDown(self) -> None:
        self.upstream.stream_release.set()  # type: ignore[attr-defined]
        self.server.shutdown()
        self.server.server_close()
        self.server_thread.join(timeout=5)
        self.upstream.shutdown()
        self.upstream.server_close()
        self.upstream_thread.join(timeout=5)
        self.temp_dir.cleanup()

    def request(
        self,
        method: str,
        path: str,
        payload: dict[str, object] | None = None,
        *,
        headers: dict[str, str] | None = None,
        raw_body: bytes | None = None,
    ) -> tuple[int, dict[str, str], bytes]:
        request_headers = {"Content-Type": "application/json"}
        if headers:
            request_headers.update(headers)
        if payload is not None:
            raw_body = json.dumps(payload).encode("utf-8")
        connection = http.client.HTTPConnection("127.0.0.1", self.server_port, timeout=5)
        try:
            connection.request(method, path, body=raw_body, headers=request_headers)
            response = connection.getresponse()
            body = response.read()
            response_headers = {name.lower(): value for name, value in response.getheaders()}
            return response.status, response_headers, body
        finally:
            connection.close()

    def test_disabled_model_classifier(self) -> None:
        blocked = [
            "gpt-6-luna",
            "gpt-5.6-luna",
            "openai/gpt-6-luna",
            "gpt-6.0-luna-preview",
            " GPT-6-LUNA ",
        ]
        allowed = [
            "gpt-6.2-sol",
            "gpt-6.3-astra",
            "ccs-micu-3/deepseek-v4.1-flash",
            "ccs-micu-2/claude-opus-5-5",
            "luna",
        ]
        for model in blocked:
            with self.subTest(model=model):
                self.assertTrue(guard.is_disabled_model(model))
        for model in allowed:
            with self.subTest(model=model):
                self.assertFalse(guard.is_disabled_model(model))

    def test_luna_is_blocked_before_upstream(self) -> None:
        for model in ("gpt-6-luna", "gpt-5.6-luna", "openai/gpt-6-luna"):
            with self.subTest(model=model):
                status, _, body = self.request(
                    "POST",
                    "/v1/responses",
                    {"model": model, "input": "private prompt text"},
                )
                self.assertEqual(status, 403)
                payload = json.loads(body)
                self.assertEqual(payload["error"]["type"], "model_not_allowed")
                self.assertEqual(payload["error"]["code"], "model_disabled_by_local_guard")
        self.assertEqual([], self.upstream.requests)  # type: ignore[attr-defined]
        log_text = self.log_file.read_text(encoding="utf-8")
        self.assertIn('"event":"blocked"', log_text)
        self.assertNotIn("private prompt text", log_text)

    def test_gzip_request_is_inspected(self) -> None:
        raw = gzip.compress(json.dumps({"model": "gpt-6-luna"}).encode("utf-8"))
        status, _, _ = self.request(
            "POST",
            "/v1/responses",
            raw_body=raw,
            headers={"Content-Encoding": "gzip"},
        )
        self.assertEqual(status, 403)
        self.assertEqual([], self.upstream.requests)  # type: ignore[attr-defined]

    def test_malformed_json_is_rejected_without_forwarding(self) -> None:
        status, _, _ = self.request(
            "POST",
            "/v1/responses",
            raw_body=b'{"model":"gpt-6-luna", broken',
        )
        self.assertEqual(status, 400)
        self.assertEqual([], self.upstream.requests)  # type: ignore[attr-defined]

    def test_nested_model_is_not_misclassified_as_the_request_model(self) -> None:
        status, _, body = self.request(
            "POST",
            "/v1/responses",
            {
                "model": "gpt-6.2-sol",
                "input": {"model": "gpt-6-luna"},
            },
        )
        self.assertEqual(status, 200)
        self.assertEqual("gpt-6.2-sol", json.loads(body)["echo_model"])

        missing_top_level, _, _ = self.request(
            "POST",
            "/v1/responses",
            {"input": {"model": "gpt-6-luna"}},
        )
        self.assertEqual(missing_top_level, 400)
        self.assertEqual(1, len(self.upstream.requests))  # type: ignore[attr-defined]

    def test_invalid_media_type_and_encoding_are_rejected(self) -> None:
        status, _, body = self.request(
            "POST",
            "/v1/responses",
            raw_body=b'{"model":"gpt-6-luna"}',
            headers={"Content-Type": "text/plain"},
        )
        self.assertEqual(status, 415)
        self.assertEqual("unsupported_content_type", json.loads(body)["error"]["code"])

        status, _, body = self.request(
            "POST",
            "/v1/responses",
            raw_body=b'{"model":"gpt-6-luna"}',
            headers={"Content-Encoding": "br"},
        )
        self.assertEqual(status, 415)
        self.assertEqual("unsupported_content_encoding", json.loads(body)["error"]["code"])
        self.assertEqual([], self.upstream.requests)  # type: ignore[attr-defined]

    def test_oversized_content_length_is_rejected_before_upstream(self) -> None:
        original_limit = guard.MAX_REQUEST_BODY_BYTES
        guard.MAX_REQUEST_BODY_BYTES = 64
        try:
            status, _, body = self.request(
                "POST",
                "/v1/responses",
                raw_body=b'{"model":"gpt-6.2-sol","input":"' + (b"x" * 80) + b'"}',
            )
        finally:
            guard.MAX_REQUEST_BODY_BYTES = original_limit
        self.assertEqual(status, 413)
        self.assertEqual("request_body_too_large", json.loads(body)["error"]["code"])
        self.assertEqual([], self.upstream.requests)  # type: ignore[attr-defined]

    def test_gzip_decompression_limit_is_enforced(self) -> None:
        original_limit = guard.MAX_REQUEST_BODY_BYTES
        guard.MAX_REQUEST_BODY_BYTES = 64
        try:
            raw = gzip.compress(
                json.dumps({"model": "gpt-6.2-sol", "input": "x" * 200}).encode("utf-8")
            )
            status, _, body = self.request(
                "POST",
                "/v1/responses",
                raw_body=raw,
                headers={"Content-Encoding": "gzip"},
            )
        finally:
            guard.MAX_REQUEST_BODY_BYTES = original_limit
        self.assertEqual(status, 413)
        self.assertEqual("request_body_too_large", json.loads(body)["error"]["code"])
        self.assertEqual([], self.upstream.requests)  # type: ignore[attr-defined]

    def test_oversized_chunked_body_is_rejected(self) -> None:
        original_limit = guard.MAX_REQUEST_BODY_BYTES
        guard.MAX_REQUEST_BODY_BYTES = 64
        connection = http.client.HTTPConnection("127.0.0.1", self.server_port, timeout=5)
        try:
            def chunks():
                yield b'{"model":"gpt-6.2-sol","input":"'
                yield b"x" * 80
                yield b'"}'

            connection.request(
                "POST",
                "/v1/responses",
                body=chunks(),
                headers={"Content-Type": "application/json"},
                encode_chunked=True,
            )
            response = connection.getresponse()
            status = response.status
            body = response.read()
        finally:
            connection.close()
            guard.MAX_REQUEST_BODY_BYTES = original_limit
        self.assertEqual(status, 413)
        self.assertEqual("request_body_too_large", json.loads(body)["error"]["code"])
        self.assertEqual([], self.upstream.requests)  # type: ignore[attr-defined]

    def test_allowed_models_pass_through_unchanged(self) -> None:
        for model in (
            "ccs-micu-3/deepseek-v4.1-flash",
            "gpt-6.2-sol",
            "gpt-6.3-astra",
        ):
            with self.subTest(model=model):
                payload = {"model": model, "input": "hello"}
                status, _, body = self.request("POST", "/v1/responses?trace=1", payload)
                self.assertEqual(status, 200)
                self.assertEqual(json.loads(body)["echo_model"], model)
        requests = self.upstream.requests  # type: ignore[attr-defined]
        self.assertEqual(3, len(requests))
        self.assertEqual("/v1/responses?trace=1", requests[0]["path"])
        self.assertEqual("application/json", requests[0]["headers"]["content-type"])

    def test_streaming_response_is_forwarded(self) -> None:
        status, headers, body = self.request(
            "POST",
            "/v1/stream",
            {"model": "gpt-6.2-sol", "stream": True},
        )
        self.assertEqual(status, 200)
        self.assertEqual("text/event-stream", headers["content-type"])
        self.assertEqual(b"data: one\n\ndata: two\n\n", body)

    def test_streaming_first_event_is_forwarded_before_upstream_finishes(self) -> None:
        connection = http.client.HTTPConnection("127.0.0.1", self.server_port, timeout=5)
        try:
            payload = json.dumps({"model": "gpt-6.2-sol", "stream": True}).encode("utf-8")
            connection.request(
                "POST",
                "/v1/stream-delayed",
                body=payload,
                headers={"Content-Type": "application/json"},
            )
            response = connection.getresponse()
            self.assertEqual(200, response.status)
            first_line = response.readline()
            self.assertEqual(b"data: first\n", first_line)
            self.upstream.stream_release.set()  # type: ignore[attr-defined]
            remainder = response.read()
            self.assertEqual(b"\ndata: second\n\n", remainder)
        finally:
            self.upstream.stream_release.set()  # type: ignore[attr-defined]
            connection.close()

    def test_health_endpoint(self) -> None:
        status, _, body = self.request("GET", "/__model_routing_health")
        self.assertEqual(status, 200)
        payload = json.loads(body)
        self.assertEqual("ok", payload["status"])
        self.assertEqual(guard.GUARD_VERSION, payload["version"])
        self.assertEqual(guard.SOURCE_SHA256, payload["source_sha256"])
        self.assertEqual(os.getpid(), payload["pid"])
        self.assertTrue(payload["disabled_luna"])
        self.assertEqual(self.settings.upstream_netloc, payload["upstream"])

    def test_config_rewrite_changes_only_active_provider_and_preserves_comments(self) -> None:
        config_path = Path(self.temp_dir.name) / "config.toml"
        original = (
            'model_provider = "custom" # active provider\n'
            "\n"
            "[model_providers.custom] # local CC Switch\n"
            'base_url = "http://127.0.0.1:15721/v1" # managed upstream\n'
            'other_url = "http://localhost:15721/v1"\n'
            "\n"
            "[model_providers.other] # inactive provider\n"
            'base_url = "http://localhost:15721/v1"\n'
            "\n"
            "[desktop] # desktop options\n"
            "ambient-suggestions-enabled = true # disable only this value\n"
        )
        config_path.write_text(original, encoding="utf-8")
        args = guard.parse_args(
            [
                "--config",
                str(config_path),
                "--rewrite-from",
                "http://127.0.0.1:15721/v1",
                "--rewrite-from",
                "http://localhost:15721/v1",
                "--rewrite-to",
                "http://127.0.0.1:15722/v1",
                "--log-file",
                str(self.log_file),
            ]
        )
        settings = guard.GuardSettings(args)
        self.assertTrue(guard.rewrite_config_if_needed(settings))
        rewritten = config_path.read_text(encoding="utf-8")
        parsed = tomllib.loads(rewritten)
        self.assertEqual(
            "http://127.0.0.1:15722/v1",
            parsed["model_providers"]["custom"]["base_url"],
        )
        self.assertEqual(
            "http://localhost:15721/v1",
            parsed["model_providers"]["custom"]["other_url"],
        )
        self.assertEqual(
            "http://localhost:15721/v1",
            parsed["model_providers"]["other"]["base_url"],
        )
        self.assertFalse(parsed["desktop"]["ambient-suggestions-enabled"])
        self.assertIn("# active provider", rewritten)
        self.assertIn("# local CC Switch", rewritten)
        self.assertIn("# managed upstream", rewritten)
        self.assertIn("# disable only this value", rewritten)
        self.assertEqual(1, rewritten.count("[desktop]"))
        self.assertEqual(1, rewritten.count("http://127.0.0.1:15722/v1"))
        self.assertFalse(guard.rewrite_config_if_needed(settings))

    def test_config_rewrite_inserts_ambient_setting_under_commented_desktop_table(self) -> None:
        original = (
            'model_provider = "custom"\n'
            "[model_providers.custom]\n"
            'base_url = "http://localhost:15721/v1"\n'
            "\n"
            "[desktop] # keep this comment\n"
            "show-context-window-usage = true\n"
        )
        rewritten, summary = guard.transform_config_text(
            original,
            ("http://127.0.0.1:15721/v1", "http://localhost:15721/v1"),
            "http://127.0.0.1:15722/v1",
        )
        self.assertTrue(summary["eligible"])
        self.assertTrue(summary["changed"])
        parsed = tomllib.loads(rewritten)
        self.assertEqual(
            "http://127.0.0.1:15722/v1",
            parsed["model_providers"]["custom"]["base_url"],
        )
        self.assertFalse(parsed["desktop"]["ambient-suggestions-enabled"])
        self.assertIn("[desktop] # keep this comment", rewritten)
        self.assertEqual(1, rewritten.count("[desktop]"))

    def test_config_rewrite_does_not_change_unrelated_or_inactive_provider(self) -> None:
        original = (
            'model_provider = "cloud"\n'
            "[model_providers.cloud]\n"
            'base_url = "https://example.invalid/v1"\n'
            "\n"
            "[model_providers.local]\n"
            'base_url = "http://127.0.0.1:15721/v1"\n'
            "\n"
            "[desktop]\n"
            "ambient-suggestions-enabled = true\n"
        )
        rewritten, summary = guard.transform_config_text(
            original,
            ("http://127.0.0.1:15721/v1",),
            "http://127.0.0.1:15722/v1",
        )
        self.assertFalse(summary["eligible"])
        self.assertFalse(summary["changed"])
        self.assertEqual(original, rewritten)

    def test_unavailable_upstream_returns_502(self) -> None:
        self.upstream.shutdown()
        self.upstream.server_close()
        self.upstream_thread.join(timeout=5)
        status, _, body = self.request(
            "POST",
            "/v1/responses",
            {"model": "gpt-6.2-sol"},
        )
        self.assertEqual(status, 502)
        self.assertEqual(json.loads(body)["error"]["type"], "upstream_unavailable")
        # Make tearDown's idempotent close safe after an explicit shutdown.
        self.upstream = ThreadingHTTPServer(("127.0.0.1", 0), UpstreamHandler)
        self.upstream.daemon_threads = True
        self.upstream.requests = []  # type: ignore[attr-defined]
        self.upstream.stream_first_sent = threading.Event()  # type: ignore[attr-defined]
        self.upstream.stream_release = threading.Event()  # type: ignore[attr-defined]
        self.upstream_thread = threading.Thread(target=self.upstream.serve_forever, daemon=True)
        self.upstream_thread.start()


if __name__ == "__main__":
    unittest.main(verbosity=2)
