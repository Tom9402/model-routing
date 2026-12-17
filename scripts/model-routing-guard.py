#!/usr/bin/env python3
"""Local HTTP guard that rejects disabled Luna models before CC Switch."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import http.client
import io
import json
import os
import re
import sys
import threading
import time
import tomllib
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit


HOP_BY_HOP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
}
SKIP_FORWARD_REQUEST_HEADERS = HOP_BY_HOP_HEADERS | {
    "host",
    "content-length",
    "expect",
}
DISABLED_LUNA_PATTERN = re.compile(
    r"(?:^|[./:_])gpt-[0-9]+(?:\.[0-9]+)*-luna(?:$|[-._@:])",
    re.IGNORECASE,
)
MODEL_ENDPOINT_SUFFIXES = (
    "/responses",
    "/responses/compact",
    "/chat/completions",
    "/completions",
    "/messages",
    "/messages/count_tokens",
    "/embeddings",
    "/images/generations",
    "/audio/speech",
    "/audio/transcriptions",
    "/audio/translations",
    "/moderations",
)
GUARD_VERSION = "4"
try:
    SOURCE_SHA256 = hashlib.sha256(Path(__file__).resolve().read_bytes()).hexdigest()
except OSError:
    SOURCE_SHA256 = ""
MAX_REQUEST_BODY_BYTES = 32 * 1024 * 1024
MAX_CHUNK_LINE_BYTES = 4096
MAX_TRAILER_LINES = 100
STREAM_CHUNK_BYTES = 64 * 1024
_MISSING = object()


class GuardRequestError(Exception):
    def __init__(self, status: int, error_type: str, code: str, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.error_type = error_type
        self.code = code
        self.message = message


class ConfigRewriteError(ValueError):
    pass


class GuardSettings:
    def __init__(self, args: argparse.Namespace) -> None:
        self.listen_host = args.listen_host
        self.listen_port = args.listen_port
        upstream = urlsplit(args.upstream)
        if upstream.scheme != "http" or not upstream.hostname:
            raise ValueError("--upstream must be an http:// URL")
        self.upstream_host = upstream.hostname
        self.upstream_port = upstream.port or 80
        self.upstream_netloc = upstream.netloc
        self.log_file = Path(args.log_file).expanduser().resolve() if args.log_file else None
        self.config_file = Path(args.config).expanduser().resolve() if args.config else None
        self.rewrite_from = tuple(args.rewrite_from or ())
        self.rewrite_to = args.rewrite_to
        self.pid_file = Path(args.pid_file).expanduser().resolve() if args.pid_file else None
        self._log_lock = threading.Lock()

    def log(self, event: str, **fields: object) -> None:
        if self.log_file is None:
            return
        entry = {
            "time": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "event": event,
            **fields,
        }
        line = json.dumps(entry, ensure_ascii=False, separators=(",", ":"))
        try:
            self.log_file.parent.mkdir(parents=True, exist_ok=True)
            with self._log_lock:
                with self.log_file.open("a", encoding="utf-8") as handle:
                    handle.write(line + "\n")
        except OSError:
            pass


def is_disabled_model(model: str | None) -> bool:
    if not model:
        return False
    return DISABLED_LUNA_PATTERN.search(model.strip()) is not None


def _is_json_content_type(content_type: str | None) -> bool:
    if not content_type:
        return False
    media_type = content_type.split(";", 1)[0].strip().lower()
    return media_type == "application/json" or media_type.endswith("+json")


def is_model_endpoint(path: str) -> bool:
    normalized = urlsplit(path).path.rstrip("/").lower()
    return any(normalized == suffix or normalized.endswith(suffix) for suffix in MODEL_ENDPOINT_SUFFIXES)


def _normalize_content_encoding(content_encoding: str | None) -> str:
    encoding = (content_encoding or "").strip().lower()
    if encoding in ("", "identity"):
        return "identity"
    if encoding in ("gzip", "x-gzip"):
        return "gzip"
    raise GuardRequestError(
        415,
        "unsupported_media_type",
        "unsupported_content_encoding",
        "The request uses an unsupported Content-Encoding.",
    )


def _decode_request_body(body: bytes, content_encoding: str | None) -> str:
    encoding = _normalize_content_encoding(content_encoding)
    if encoding == "identity":
        decoded = body
    else:
        try:
            with gzip.GzipFile(fileobj=io.BytesIO(body)) as compressed:
                decoded = compressed.read(MAX_REQUEST_BODY_BYTES + 1)
        except (OSError, EOFError, zlib.error) as exc:
            raise GuardRequestError(
                400,
                "invalid_request",
                "invalid_gzip_body",
                "The gzip-compressed request body is invalid.",
            ) from exc
        if len(decoded) > MAX_REQUEST_BODY_BYTES:
            raise GuardRequestError(
                413,
                "request_too_large",
                "request_body_too_large",
                "The decompressed request body exceeds the local guard limit.",
            )
    try:
        return decoded.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise GuardRequestError(
            400,
            "invalid_request",
            "invalid_utf8_body",
            "The request body must be valid UTF-8.",
        ) from exc


def extract_request_model(
    body: bytes,
    content_type: str | None,
    content_encoding: str | None,
    *,
    require_model: bool = False,
) -> str | None:
    if not _is_json_content_type(content_type):
        raise GuardRequestError(
            415,
            "unsupported_media_type",
            "unsupported_content_type",
            "Model API requests must use a JSON Content-Type.",
        )
    if not body:
        raise GuardRequestError(
            400,
            "invalid_request",
            "empty_json_body",
            "The JSON request body is empty.",
        )
    text = _decode_request_body(body, content_encoding)
    try:
        payload = json.loads(text)
    except json.JSONDecodeError as exc:
        raise GuardRequestError(
            400,
            "invalid_request",
            "invalid_json_body",
            "The request body is not valid JSON.",
        ) from exc
    if not isinstance(payload, dict):
        raise GuardRequestError(
            400,
            "invalid_request",
            "invalid_json_root",
            "The request body must be a JSON object.",
        )
    if "model" not in payload:
        if require_model:
            raise GuardRequestError(
                400,
                "invalid_request",
                "missing_model",
                "The model API request must include a top-level model string.",
            )
        return None
    model = payload["model"]
    if not isinstance(model, str) or not model.strip():
        raise GuardRequestError(
            400,
            "invalid_request",
            "invalid_model",
            "The top-level model field must be a non-empty string.",
        )
    return model


def _strip_toml_comment(text: str) -> str:
    quote: str | None = None
    escaped = False
    for index, char in enumerate(text):
        if quote == '"':
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quote = None
        elif quote == "'":
            if char == "'":
                quote = None
        elif char in ('"', "'"):
            quote = char
        elif char == "#":
            return text[:index]
    return text


def _find_comment_index(text: str) -> int:
    quote: str | None = None
    escaped = False
    for index, char in enumerate(text):
        if quote == '"':
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quote = None
        elif quote == "'":
            if char == "'":
                quote = None
        elif char in ('"', "'"):
            quote = char
        elif char == "#":
            return index
    return -1


def _find_assignment_equals(text: str) -> int:
    quote: str | None = None
    escaped = False
    for index, char in enumerate(text):
        if quote == '"':
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quote = None
        elif quote == "'":
            if char == "'":
                quote = None
        elif char in ('"', "'"):
            quote = char
        elif char == "=":
            return index
    return -1


def _split_toml_dotted_key(token: str) -> list[str] | None:
    parts: list[str] = []
    start = 0
    quote: str | None = None
    escaped = False
    for index, char in enumerate(token):
        if quote == '"':
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                quote = None
        elif quote == "'":
            if char == "'":
                quote = None
        elif char in ('"', "'"):
            quote = char
        elif char == ".":
            parts.append(token[start:index])
            start = index + 1
    if quote is not None:
        return None
    parts.append(token[start:])
    return parts


def _parse_toml_key(token: str) -> tuple[str, ...] | None:
    segments = _split_toml_dotted_key(token.strip())
    if not segments:
        return None
    path: list[str] = []
    for raw_segment in segments:
        segment = raw_segment.strip()
        if not segment:
            return None
        if segment[0] in ('"', "'"):
            if len(segment) < 2 or segment[-1] != segment[0]:
                return None
            try:
                decoded = tomllib.loads(f"key = {segment}\n")["key"]
            except (tomllib.TOMLDecodeError, KeyError):
                return None
            if not isinstance(decoded, str):
                return None
            path.append(decoded)
        else:
            if not re.fullmatch(r"[A-Za-z0-9_-]+", segment):
                return None
            path.append(segment)
    return tuple(path)


def _split_line_ending(line: str) -> tuple[str, str]:
    if line.endswith("\r\n"):
        return line[:-2], "\r\n"
    if line.endswith("\n"):
        return line[:-1], "\n"
    if line.endswith("\r"):
        return line[:-1], "\r"
    return line, ""


def _contains_unescaped_triple(text: str) -> bool:
    index = 0
    while index <= len(text) - 3:
        if text[index : index + 3] == '"""':
            backslashes = 0
            cursor = index - 1
            while cursor >= 0 and text[cursor] == "\\":
                backslashes += 1
                cursor -= 1
            if backslashes % 2 == 0:
                return True
        index += 1
    return False


def _detect_multiline_string_start(value_text: str) -> str | None:
    value = _strip_toml_comment(value_text).lstrip()
    if value.startswith('"""') and not _contains_unescaped_triple(value[3:]):
        return '"""'
    if value.startswith("'''") and "'''" not in value[3:]:
        return "'''"
    return None


def _multiline_string_closed(line: str, delimiter: str) -> bool:
    if delimiter == "'''":
        return "'''" in line
    return _contains_unescaped_triple(line)


def _parse_simple_value(value_text: str) -> Any:
    candidate = _strip_toml_comment(value_text).strip()
    try:
        return tomllib.loads(f"value = {candidate}\n")["value"]
    except (tomllib.TOMLDecodeError, KeyError):
        return _MISSING


def _toml_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def _replace_assignment_value(line: str, token: str) -> str:
    body, ending = _split_line_ending(line)
    equals_index = _find_assignment_equals(body)
    if equals_index < 0:
        raise ConfigRewriteError("Could not locate an assignment while rewriting config.toml.")
    rhs = body[equals_index + 1 :]
    comment_index = _find_comment_index(rhs)
    if comment_index >= 0:
        before_comment = rhs[:comment_index]
        comment = rhs[comment_index:]
    else:
        before_comment = rhs
        comment = ""
    match = re.match(r"^(\s*)(.*?)(\s*)$", before_comment, re.DOTALL)
    if match is None:
        raise ConfigRewriteError("Could not preserve whitespace while rewriting config.toml.")
    return body[: equals_index + 1] + match.group(1) + token + match.group(3) + comment + ending


def transform_config_text(
    original: str,
    rewrite_from: tuple[str, ...] | list[str],
    rewrite_to: str,
    *,
    disable_ambient: bool = True,
) -> tuple[str, dict[str, object]]:
    rewrite_sources = tuple(rewrite_from)
    if not rewrite_sources or not rewrite_to:
        raise ConfigRewriteError("Config rewrite requires both source and target URLs.")
    try:
        data = tomllib.loads(original)
    except tomllib.TOMLDecodeError as exc:
        raise ConfigRewriteError(f"config.toml is not valid TOML: {exc}") from exc

    providers = data.get("model_providers")
    provider_name: str | None = None
    provider_base_url: str | None = None
    declared_provider = data.get("model_provider")
    if isinstance(declared_provider, str):
        if isinstance(providers, dict):
            provider_entry = providers.get(declared_provider)
            if isinstance(provider_entry, dict) and isinstance(provider_entry.get("base_url"), str):
                provider_name = declared_provider
                provider_base_url = provider_entry["base_url"]
    elif declared_provider is None and isinstance(providers, dict):
        eligible_names: list[str] = []
        expected_urls = set(rewrite_sources) | {rewrite_to}
        for name, entry in providers.items():
            if isinstance(entry, dict) and entry.get("base_url") in expected_urls:
                eligible_names.append(name)
        if len(eligible_names) > 1:
            raise ConfigRewriteError(
                "config.toml has multiple matching model providers without a top-level model_provider."
            )
        if eligible_names:
            provider_name = eligible_names[0]
            provider_base_url = providers[provider_name]["base_url"]

    eligible = provider_base_url in rewrite_sources or provider_base_url == rewrite_to
    summary: dict[str, object] = {
        "eligible": eligible,
        "changed": False,
        "provider": provider_name,
        "target_base_url": rewrite_to,
    }
    if not eligible or provider_name is None or provider_base_url is None:
        return original, summary

    lines = original.splitlines(keepends=True)
    newline = "\r\n" if "\r\n" in original else "\n"
    current_table: tuple[str, ...] | None = ()
    multiline_delimiter: str | None = None
    replacements: dict[int, str] = {}
    desktop_header_index: int | None = None
    base_url_line_found = False
    ambient_line_found = False
    base_url_path = ("model_providers", provider_name, "base_url")
    ambient_path = ("desktop", "ambient-suggestions-enabled")

    for index, line in enumerate(lines):
        body, ending = _split_line_ending(line)
        if multiline_delimiter is not None:
            if _multiline_string_closed(body, multiline_delimiter):
                multiline_delimiter = None
            continue

        stripped_without_comment = _strip_toml_comment(body).strip()
        if stripped_without_comment.startswith("[[") and stripped_without_comment.endswith("]]"):
            current_table = None
            continue
        if stripped_without_comment.startswith("[") and stripped_without_comment.endswith("]"):
            table_path = _parse_toml_key(stripped_without_comment[1:-1])
            current_table = table_path
            if table_path == ("desktop",):
                desktop_header_index = index
            continue

        equals_index = _find_assignment_equals(body)
        if equals_index < 0 or current_table is None:
            continue
        key_path = _parse_toml_key(body[:equals_index])
        if key_path is None:
            continue
        full_path = current_table + key_path
        value_text = body[equals_index + 1 :]
        multiline_delimiter = _detect_multiline_string_start(value_text)

        if full_path == base_url_path:
            base_url_line_found = True
            value = _parse_simple_value(value_text)
            if value in rewrite_sources:
                replacements[index] = _replace_assignment_value(line, _toml_string(rewrite_to))
            elif value == rewrite_to:
                pass
            elif isinstance(value, str):
                raise ConfigRewriteError(
                    "The active model provider base_url changed unexpectedly while rewriting config.toml."
                )
        elif full_path == ambient_path:
            ambient_line_found = True
            value = _parse_simple_value(value_text)
            if value is True and disable_ambient:
                replacements[index] = _replace_assignment_value(line, "false")

    if provider_base_url in rewrite_sources and not base_url_line_found:
        raise ConfigRewriteError(
            "Could not safely locate the active model provider base_url assignment in config.toml."
        )

    for index, replacement in replacements.items():
        lines[index] = replacement

    if disable_ambient and not ambient_line_found:
        desktop_value = data.get("desktop", _MISSING)
        if desktop_header_index is not None:
            header_body, header_ending = _split_line_ending(lines[desktop_header_index])
            if not header_ending:
                lines[desktop_header_index] = header_body + newline
            lines.insert(desktop_header_index + 1, "ambient-suggestions-enabled = false" + newline)
        elif desktop_value is _MISSING:
            if lines and not lines[-1].endswith(("\n", "\r")):
                lines[-1] += newline
            if lines and lines[-1].strip():
                lines.append(newline)
            lines.append("[desktop]" + newline)
            lines.append("ambient-suggestions-enabled = false" + newline)
        elif isinstance(desktop_value, dict):
            raise ConfigRewriteError(
                "config.toml uses an inline desktop table that cannot be rewritten safely."
            )
        else:
            raise ConfigRewriteError("config.toml has an unexpected desktop value.")

    rewritten = "".join(lines)
    try:
        parsed_rewritten = tomllib.loads(rewritten)
    except tomllib.TOMLDecodeError as exc:
        raise ConfigRewriteError(f"Refusing to write invalid rewritten TOML: {exc}") from exc

    rewritten_base_url = (
        parsed_rewritten.get("model_providers", {}).get(provider_name, {}).get("base_url")
    )
    expected_base_url = rewrite_to if provider_base_url in rewrite_sources else provider_base_url
    if rewritten_base_url != expected_base_url:
        raise ConfigRewriteError("Rewritten config.toml did not retain the expected active provider URL.")
    if disable_ambient:
        desktop = parsed_rewritten.get("desktop")
        if not isinstance(desktop, dict) or desktop.get("ambient-suggestions-enabled") is not False:
            raise ConfigRewriteError("Rewritten config.toml did not disable desktop ambient suggestions.")

    summary["changed"] = rewritten != original
    return rewritten, summary


class _ConcurrentConfigChange(Exception):
    pass


def _reconcile_config_file(settings: GuardSettings) -> tuple[bool, bool]:
    if (
        settings.config_file is None
        or not settings.rewrite_from
        or not settings.rewrite_to
        or not settings.config_file.is_file()
    ):
        return True, False
    for _attempt in range(4):
        temp_path: Path | None = None
        try:
            before_bytes = settings.config_file.read_bytes()
            before_text = before_bytes.decode("utf-8")
            after_text, summary = transform_config_text(
                before_text,
                settings.rewrite_from,
                settings.rewrite_to,
                disable_ambient=True,
            )
            if not summary["eligible"] or not summary["changed"]:
                return True, False
            after_bytes = after_text.encode("utf-8")
            if settings.config_file.read_bytes() != before_bytes:
                raise _ConcurrentConfigChange()
            temp_path = settings.config_file.with_name(
                f".{settings.config_file.name}.model-routing-{os.getpid()}-{threading.get_ident()}.tmp"
            )
            with temp_path.open("wb") as handle:
                handle.write(after_bytes)
                handle.flush()
                os.fsync(handle.fileno())
            if settings.config_file.read_bytes() != before_bytes:
                raise _ConcurrentConfigChange()
            os.replace(temp_path, settings.config_file)
            temp_path = None
            settings.log(
                "config_rewritten",
                path=str(settings.config_file),
                provider=summary.get("provider"),
                target=settings.rewrite_to,
            )
            return True, True
        except _ConcurrentConfigChange:
            if temp_path is not None:
                try:
                    temp_path.unlink()
                except OSError:
                    pass
            continue
        except (OSError, UnicodeDecodeError, ConfigRewriteError) as exc:
            if temp_path is not None:
                try:
                    temp_path.unlink()
                except OSError:
                    pass
            settings.log(
                "config_rewrite_failed",
                path=str(settings.config_file),
                error=type(exc).__name__,
            )
            return False, False
    settings.log(
        "config_rewrite_deferred",
        path=str(settings.config_file),
        reason="concurrent_update",
    )
    return False, False


def rewrite_config_if_needed(settings: GuardSettings) -> bool:
    processed, changed = _reconcile_config_file(settings)
    return processed and changed


def watch_config(settings: GuardSettings, stop_event: threading.Event) -> None:
    if settings.config_file is None or not settings.rewrite_from or not settings.rewrite_to:
        return
    processed, _changed = _reconcile_config_file(settings)
    last_signature: tuple[int, int] | None = None
    if processed:
        try:
            stat = settings.config_file.stat()
            last_signature = (stat.st_mtime_ns, stat.st_size)
        except OSError:
            pass
    while not stop_event.wait(0.5):
        try:
            stat = settings.config_file.stat()
            signature = (stat.st_mtime_ns, stat.st_size)
        except OSError:
            continue
        if signature == last_signature:
            continue
        processed, _changed = _reconcile_config_file(settings)
        if not processed:
            continue
        try:
            stat = settings.config_file.stat()
            last_signature = (stat.st_mtime_ns, stat.st_size)
        except OSError:
            last_signature = None


class GuardHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address: tuple[str, int], settings: GuardSettings) -> None:
        self.settings = settings
        super().__init__(server_address, GuardRequestHandler)


class GuardRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "model-routing-guard/1.0"

    def setup(self) -> None:
        super().setup()
        self.connection.settimeout(60)

    def log_message(self, format: str, *args: object) -> None:
        return

    @property
    def settings(self) -> GuardSettings:
        return self.server.settings  # type: ignore[attr-defined]

    def _send_json(
        self,
        status: int,
        payload: dict[str, object],
        close_connection: bool = True,
    ) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        try:
            self.send_response_only(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            if close_connection:
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            self.close_connection = True

    def _send_guard_error(self, error: GuardRequestError) -> None:
        self._send_json(
            error.status,
            {
                "error": {
                    "type": error.error_type,
                    "code": error.code,
                    "message": error.message,
                }
            },
        )

    def _request_body_framing(self) -> tuple[bool, int | None]:
        transfer_values = self.headers.get_all("Transfer-Encoding", []) or []
        transfer_tokens = [
            token.strip().lower()
            for value in transfer_values
            for token in value.split(",")
            if token.strip()
        ]
        chunked = False
        if transfer_tokens:
            if transfer_tokens != ["chunked"]:
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "unsupported_transfer_encoding",
                    "Only chunked transfer encoding is supported by the local guard.",
                )
            chunked = True

        length_values = self.headers.get_all("Content-Length", []) or []
        normalized_lengths = {value.strip() for value in length_values if value.strip()}
        if len(normalized_lengths) > 1:
            raise GuardRequestError(
                400,
                "invalid_request",
                "conflicting_content_length",
                "Conflicting Content-Length headers were provided.",
            )
        content_length: int | None = None
        if normalized_lengths:
            raw_length = next(iter(normalized_lengths))
            if not raw_length.isdigit():
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "invalid_content_length",
                    "The Content-Length header is invalid.",
                )
            content_length = int(raw_length)
        if chunked and content_length is not None:
            raise GuardRequestError(
                400,
                "invalid_request",
                "ambiguous_body_length",
                "Content-Length cannot be combined with chunked transfer encoding.",
            )
        if content_length is not None and content_length > MAX_REQUEST_BODY_BYTES:
            raise GuardRequestError(
                413,
                "request_too_large",
                "request_body_too_large",
                "The request body exceeds the local guard limit.",
            )
        return chunked, content_length

    def _read_chunked_body(self) -> bytes:
        chunks: list[bytes] = []
        total = 0
        while True:
            size_line = self.rfile.readline(MAX_CHUNK_LINE_BYTES + 1)
            if not size_line:
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "incomplete_chunked_body",
                    "The chunked request body is incomplete.",
                )
            if len(size_line) > MAX_CHUNK_LINE_BYTES:
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "invalid_chunk_size",
                    "A chunk size line is too long.",
                )
            try:
                size = int(size_line.split(b";", 1)[0].strip(), 16)
            except ValueError as exc:
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "invalid_chunk_size",
                    "A chunk size is invalid.",
                ) from exc
            if size < 0:
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "invalid_chunk_size",
                    "A chunk size is negative.",
                )
            if size == 0:
                for _ in range(MAX_TRAILER_LINES + 1):
                    trailer = self.rfile.readline(MAX_CHUNK_LINE_BYTES + 1)
                    if trailer in (b"\r\n", b"\n"):
                        return b"".join(chunks)
                    if not trailer:
                        raise GuardRequestError(
                            400,
                            "invalid_request",
                            "incomplete_chunked_body",
                            "The chunked request trailers are incomplete.",
                        )
                    if len(trailer) > MAX_CHUNK_LINE_BYTES:
                        raise GuardRequestError(
                            400,
                            "invalid_request",
                            "invalid_trailer",
                            "A request trailer line is too long.",
                        )
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "too_many_trailers",
                    "Too many request trailers were provided.",
                )
            total += size
            if total > MAX_REQUEST_BODY_BYTES:
                raise GuardRequestError(
                    413,
                    "request_too_large",
                    "request_body_too_large",
                    "The request body exceeds the local guard limit.",
                )
            chunk = self.rfile.read(size)
            if len(chunk) != size:
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "incomplete_chunked_body",
                    "A chunk body is shorter than its declared size.",
                )
            ending = self.rfile.read(2)
            if ending != b"\r\n":
                raise GuardRequestError(
                    400,
                    "invalid_request",
                    "invalid_chunk_ending",
                    "A chunk did not end with CRLF.",
                )
            chunks.append(chunk)

    def _read_request_body(self, chunked: bool, content_length: int | None) -> bytes:
        if chunked:
            return self._read_chunked_body()
        if not content_length:
            return b""
        data = self.rfile.read(content_length)
        if len(data) != content_length:
            raise GuardRequestError(
                400,
                "invalid_request",
                "incomplete_request_body",
                "The request body ended before Content-Length bytes were received.",
            )
        return data

    def _handle(self) -> None:
        parsed = urlsplit(self.path)
        if parsed.path == "/__model_routing_health" and self.command == "GET":
            self._send_json(
                200,
                {
                    "status": "ok",
                    "version": GUARD_VERSION,
                    "source_sha256": SOURCE_SHA256,
                    "pid": os.getpid(),
                    "upstream": self.settings.upstream_netloc,
                    "disabled_luna": True,
                },
            )
            return

        try:
            chunked, content_length = self._request_body_framing()
            model_endpoint = is_model_endpoint(parsed.path) and self.command in ("POST", "PUT", "PATCH")
            content_type = self.headers.get("Content-Type")
            json_content = _is_json_content_type(content_type)
            inspect_json = model_endpoint or (
                json_content
                and (
                    chunked
                    or bool(content_length)
                    or self.command in ("POST", "PUT", "PATCH")
                )
            )
            if model_endpoint and not json_content:
                raise GuardRequestError(
                    415,
                    "unsupported_media_type",
                    "unsupported_content_type",
                    "Model API requests must use a JSON Content-Type.",
                )
            if inspect_json:
                _normalize_content_encoding(self.headers.get("Content-Encoding"))

            if (self.headers.get("Expect") or "").strip().lower() == "100-continue":
                self.send_response_only(100, "Continue")
                self.end_headers()
            body = self._read_request_body(chunked, content_length)
            model: str | None = None
            if inspect_json:
                model = extract_request_model(
                    body,
                    content_type,
                    self.headers.get("Content-Encoding"),
                    require_model=model_endpoint,
                )
        except GuardRequestError as exc:
            self._send_guard_error(exc)
            return
        except (OSError, ValueError, TimeoutError):
            self._send_guard_error(
                GuardRequestError(
                    400,
                    "invalid_request",
                    "invalid_request_body",
                    "The request body could not be read.",
                )
            )
            return

        if is_disabled_model(model):
            self.settings.log("blocked", method=self.command, path=parsed.path, model=model)
            self._send_json(
                403,
                {
                    "error": {
                        "type": "model_not_allowed",
                        "code": "model_disabled_by_local_guard",
                        "message": f"Model '{model}' is disabled by the local model-routing guard.",
                    }
                },
            )
            return

        connection = http.client.HTTPConnection(
            self.settings.upstream_host,
            self.settings.upstream_port,
            timeout=30,
        )
        try:
            connection.connect()
            if connection.sock is not None:
                connection.sock.settimeout(600)
            forwarded_headers: dict[str, str] = {}
            request_connection_tokens = {
                token.strip().lower()
                for token in (self.headers.get("Connection") or "").split(",")
                if token.strip()
            }
            for name, value in self.headers.items():
                lower_name = name.lower()
                if lower_name in SKIP_FORWARD_REQUEST_HEADERS or lower_name in request_connection_tokens:
                    continue
                forwarded_headers[name] = value
            forwarded_headers["Host"] = self.settings.upstream_netloc
            forwarded_headers["Connection"] = "close"
            forwarded_headers["Content-Length"] = str(len(body))
            connection.request(self.command, self.path, body=body, headers=forwarded_headers)
            upstream = connection.getresponse()
        except (OSError, TimeoutError, http.client.HTTPException) as exc:
            connection.close()
            self.settings.log(
                "upstream_error",
                method=self.command,
                path=parsed.path,
                error=type(exc).__name__,
            )
            self._send_json(
                502,
                {
                    "error": {
                        "type": "upstream_unavailable",
                        "message": "The local CC Switch proxy is unavailable.",
                    }
                },
            )
            return

        try:
            if self.connection is not None:
                self.connection.settimeout(600)
            no_body = (
                self.command == "HEAD"
                or upstream.status in (204, 304)
                or 100 <= upstream.status < 200
            )
            upstream_headers = upstream.getheaders()
            response_connection_tokens = {
                token.strip().lower()
                for name, value in upstream_headers
                if name.lower() == "connection"
                for token in value.split(",")
                if token.strip()
            }
            upstream_content_length = upstream.getheader("Content-Length")
            bodyless_with_length = (
                upstream_content_length is not None
                and upstream_content_length.isdigit()
                and int(upstream_content_length) == 0
            )
            self.send_response_only(upstream.status, upstream.reason)
            for name, value in upstream_headers:
                lower_name = name.lower()
                if (
                    lower_name in HOP_BY_HOP_HEADERS
                    or lower_name in response_connection_tokens
                    or lower_name == "content-length"
                ):
                    continue
                self.send_header(name, value)
            if no_body:
                if upstream_content_length and self.command == "HEAD":
                    self.send_header("Content-Length", upstream_content_length)
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                return
            if bodyless_with_length:
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                return
            if upstream_content_length and upstream_content_length.isdigit():
                self.send_header("Content-Length", upstream_content_length)
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                while True:
                    chunk = upstream.read1(STREAM_CHUNK_BYTES)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
                return
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.close_connection = True
            self.end_headers()
            while True:
                chunk = upstream.read1(STREAM_CHUNK_BYTES)
                if not chunk:
                    break
                self.wfile.write(f"{len(chunk):X}\r\n".encode("ascii"))
                self.wfile.write(chunk)
                self.wfile.write(b"\r\n")
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except (OSError, TimeoutError, http.client.HTTPException) as exc:
            self.settings.log(
                "upstream_stream_error",
                method=self.command,
                path=parsed.path,
                error=type(exc).__name__,
            )
        finally:
            connection.close()

    do_GET = _handle
    do_POST = _handle
    do_PUT = _handle
    do_PATCH = _handle
    do_DELETE = _handle
    do_OPTIONS = _handle
    do_HEAD = _handle


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--listen-host", default="127.0.0.1")
    parser.add_argument("--listen-port", type=int, default=15722)
    parser.add_argument("--upstream", default="http://127.0.0.1:15721")
    parser.add_argument("--log-file")
    parser.add_argument("--pid-file")
    parser.add_argument("--config")
    parser.add_argument("--rewrite-from", action="append")
    parser.add_argument("--rewrite-to")
    parser.add_argument("--render-config-output")
    return parser.parse_args(argv)


def render_config_mode(args: argparse.Namespace) -> int:
    if not args.config or not args.render_config_output:
        print("--render-config-output requires --config and an output path.", file=sys.stderr)
        return 2
    if not args.rewrite_from or not args.rewrite_to:
        print("--render-config-output requires --rewrite-from and --rewrite-to.", file=sys.stderr)
        return 2
    try:
        original = Path(args.config).expanduser().resolve().read_text(encoding="utf-8")
        rewritten, summary = transform_config_text(
            original,
            tuple(args.rewrite_from),
            args.rewrite_to,
            disable_ambient=True,
        )
        output_path = Path(args.render_config_output).expanduser().resolve()
        output_path.write_text(rewritten, encoding="utf-8", newline="")
    except (OSError, UnicodeDecodeError, ConfigRewriteError) as exc:
        print(f"model-routing-guard: {exc}", file=sys.stderr)
        return 2
    print(json.dumps(summary, ensure_ascii=False, separators=(",", ":")))
    return 0


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    if args.render_config_output:
        return render_config_mode(args)
    settings = GuardSettings(args)
    server = GuardHTTPServer((settings.listen_host, settings.listen_port), settings)
    stop_event = threading.Event()
    watcher = threading.Thread(
        target=watch_config,
        args=(settings, stop_event),
        name="model-routing-config-watch",
        daemon=True,
    )
    watcher.start()
    if settings.pid_file is not None:
        try:
            settings.pid_file.parent.mkdir(parents=True, exist_ok=True)
            settings.pid_file.write_text(str(os.getpid()), encoding="ascii")
        except OSError:
            pass
    settings.log(
        "started",
        listen=f"{settings.listen_host}:{settings.listen_port}",
        upstream=settings.upstream_netloc,
    )
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        stop_event.set()
        server.server_close()
        if settings.pid_file is not None:
            try:
                if settings.pid_file.read_text(encoding="ascii").strip() == str(os.getpid()):
                    settings.pid_file.unlink()
            except OSError:
                pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
