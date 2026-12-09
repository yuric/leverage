"""Hardened JSON-RPC 2.0 stdio transport for the Leverage code-graph MCP server.

Supports newline-delimited JSON (MCP stdio transport) with automatic fallback to
RFC 9110 `Content-Length` framing. Enforces strict frame byte limits, header
limits, and deterministic JSON nesting-depth bounds before parsing.
"""

import json
import os
import re
import sys

MAX_FRAME_BYTES = 1024 * 1024  # 1 MiB
MAX_HEADER_LINE_BYTES = 8192
MAX_HEADER_LINES = 64
MAX_JSON_DEPTH = 64

_EOF = object()
_DIGITS_RE = re.compile(rb"^[0-9]+$")
# RFC 9110 Section 5.6.2 field-name token grammar (1*tchar immediately followed by ':'; no whitespace before ':').
_LSP_HEADER_RE = re.compile(rb"^([!#$%&'*+\-.^_`|~0-9A-Za-z]+):")
# Detect malformed LSP header lines that place whitespace before ':' or omit ':'
# on the known `Content-Length` framing header so they fail fatally as LSP frames
# instead of falling through to recoverable JSONL parsing.
_MALFORMED_LSP_HEADER_RE = re.compile(rb"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+\s+:")
_MALFORMED_CL_NO_COLON_RE = re.compile(rb"^content-length(?![:A-Za-z-])", re.IGNORECASE)
_CTRL_AND_SPACE = bytes(range(0x21)) + b"\x7f"


class FrameError(Exception):
    def __init__(self, message, code=-32700, framing="jsonl", fatal=False):
        super().__init__(message)
        self.code = code
        self.framing = framing
        self.fatal = fatal


def _check_json_depth(text, max_depth=MAX_JSON_DEPTH):
    depth = 0
    in_str = False
    escaped = False
    for ch in text:
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch in "{[":
            depth += 1
            if depth > max_depth:
                raise RecursionError(f"JSON nesting depth exceeds {max_depth}")
        elif ch in "}]":
            if depth > 0:
                depth -= 1


def _reject_json_constant(token):
    raise ValueError(f"Non-standard JSON constant not allowed: {token}")


def _loads_bounded(decoded, framing):
    try:
        _check_json_depth(decoded)
        return json.loads(decoded, parse_constant=_reject_json_constant)
    except (ValueError, RecursionError) as exc:
        raise FrameError(f"Parse error: {exc}", code=-32700, framing=framing) from exc


def _read_exact(stream, length):
    buf = bytearray()
    while len(buf) < length:
        chunk = stream.read(length - len(buf))
        if not chunk:
            raise FrameError(
                "Unexpected EOF reading Content-Length body",
                code=-32700,
                framing="lsp",
                fatal=True,
            )
        buf.extend(chunk)
    return bytes(buf)


def _strip_single_eol(raw):
    if raw.endswith(b"\r\n"):
        return raw[:-2]
    if raw.endswith(b"\n"):
        return raw[:-1]
    return raw


def _parse_header_value(raw_val):
    """Trim HTTP OWS (SP/HTAB) only and reject invalid control bytes (RFC 9110 §5.5)."""
    val = raw_val.strip(b" \t")
    if any((b < 0x20 and b != 0x09) or b == 0x7F for b in val):
        raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)
    return val


def _is_lsp_header_like(raw):
    return bool(
        _LSP_HEADER_RE.match(raw)
        or _MALFORMED_LSP_HEADER_RE.match(raw)
        or _MALFORMED_CL_NO_COLON_RE.match(raw)
    )


def read_message(stream, max_frame_bytes=MAX_FRAME_BYTES):
    """Read one JSON-RPC message (newline-delimited JSON or Content-Length framed)."""
    while True:
        line = stream.readline(max_frame_bytes + 1)
        if not line:
            return _EOF, "jsonl"
        if len(line) > max_frame_bytes:
            lead = line.lstrip(_CTRL_AND_SPACE)
            is_lsp_hdr = _is_lsp_header_like(lead)
            raise FrameError(
                f"Frame exceeds maximum size ({max_frame_bytes} bytes)",
                code=-32700,
                framing="lsp" if is_lsp_hdr else "jsonl",
                fatal=True,
            )
        line_no_eol = _strip_single_eol(line)
        stripped = line.strip()
        if not stripped:
            continue

        first_hdr = _LSP_HEADER_RE.match(line_no_eol)
        if not first_hdr:
            if _MALFORMED_LSP_HEADER_RE.match(line_no_eol) or _MALFORMED_CL_NO_COLON_RE.match(line_no_eol):
                raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)
            lead_stripped = line_no_eol.lstrip(_CTRL_AND_SPACE)
            if line_no_eol and (line_no_eol[0] <= 0x20 or line_no_eol[0] == 0x7F) and _is_lsp_header_like(lead_stripped):
                raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)

        if first_hdr:
            if len(line) > MAX_HEADER_LINE_BYTES:
                raise FrameError("Header line exceeds maximum size", code=-32700, framing="lsp", fatal=True)
            headers = [(first_hdr.group(1).lower(), _parse_header_value(line_no_eol[first_hdr.end():]))]
            for _ in range(MAX_HEADER_LINES):
                hdr = stream.readline(MAX_HEADER_LINE_BYTES + 1)
                if not hdr:
                    raise FrameError("Unexpected EOF in frame headers", code=-32700, framing="lsp", fatal=True)
                if len(hdr) > MAX_HEADER_LINE_BYTES:
                    raise FrameError("Header line exceeds maximum size", code=-32700, framing="lsp", fatal=True)
                if hdr in (b"\r\n", b"\n"):
                    break
                hdr_stripped = _strip_single_eol(hdr)
                hdr_match = _LSP_HEADER_RE.match(hdr_stripped)
                if not hdr_match:
                    raise FrameError("Malformed header line in frame", code=-32700, framing="lsp", fatal=True)
                headers.append((hdr_match.group(1).lower(), _parse_header_value(hdr_stripped[hdr_match.end():])))
            else:
                raise FrameError("Too many headers in frame", code=-32600, framing="lsp", fatal=True)

            length = None
            for field_name, field_value in headers:
                if field_name == b"content-length":
                    if not _DIGITS_RE.fullmatch(field_value):
                        raise FrameError("Invalid Content-Length header", code=-32700, framing="lsp", fatal=True)
                    trimmed_digits = field_value.lstrip(b"0") or b"0"
                    if len(trimmed_digits) > 20:
                        raise FrameError("Invalid Content-Length header", code=-32700, framing="lsp", fatal=True)
                    try:
                        parsed_len = int(trimmed_digits.decode("ascii"))
                    except ValueError as exc:
                        raise FrameError("Invalid Content-Length header", code=-32700, framing="lsp", fatal=True) from exc
                    if length is not None and length != parsed_len:
                        raise FrameError("Conflicting Content-Length headers", code=-32600, framing="lsp", fatal=True)
                    length = parsed_len

            if length is None:
                raise FrameError("Missing Content-Length header", code=-32700, framing="lsp", fatal=True)
            if length > max_frame_bytes:
                raise FrameError(
                    f"Content-Length {length} exceeds maximum frame size ({max_frame_bytes} bytes)",
                    code=-32600,
                    framing="lsp",
                    fatal=True,
                )

            body = _read_exact(stream, length)
            try:
                decoded = body.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise FrameError(f"Invalid UTF-8 in frame body: {exc}", code=-32700, framing="lsp") from exc
            return _loads_bounded(decoded, "lsp"), "lsp"

        try:
            decoded = stripped.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise FrameError(f"Invalid UTF-8 in frame: {exc}", code=-32700, framing="jsonl") from exc
        return _loads_bounded(decoded, "jsonl"), "jsonl"


def write_message(stream, payload, framing="jsonl"):
    encoded = json.dumps(payload, separators=(",", ":"), allow_nan=False).encode("utf-8")
    if framing == "lsp":
        header = f"Content-Length: {len(encoded)}\r\n\r\n".encode("ascii")
        stream.write(header + encoded)
    else:
        stream.write(encoded + b"\n")
    stream.flush()


def _silence_broken_stdout(out_stream):
    """Redirect fd 1 to os.devnull so CPython shutdown never flushes a broken pipe."""
    if out_stream is not sys.stdout.buffer:
        return
    try:
        devnull = os.open(os.devnull, os.O_WRONLY)
        try:
            os.dup2(devnull, sys.stdout.fileno())
        finally:
            os.close(devnull)
    except OSError:
        pass


def serve_loop(request_handler, stdin=None, stdout=None, max_frame_bytes=MAX_FRAME_BYTES):
    in_stream = stdin or sys.stdin.buffer
    out_stream = stdout or sys.stdout.buffer
    while True:
        try:
            msg, framing = read_message(in_stream, max_frame_bytes=max_frame_bytes)
        except FrameError as exc:
            try:
                write_message(
                    out_stream,
                    {"jsonrpc": "2.0", "id": None, "error": {"code": exc.code, "message": str(exc)}},
                    framing=exc.framing,
                )
            except BrokenPipeError:
                _silence_broken_stdout(out_stream)
                break
            if exc.fatal:
                break
            continue
        if msg is _EOF:
            break
        reply = request_handler(msg)
        if reply is not None:
            try:
                write_message(out_stream, reply, framing=framing)
            except BrokenPipeError:
                _silence_broken_stdout(out_stream)
                break
