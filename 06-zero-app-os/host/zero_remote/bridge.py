"""COM-port bridge: Zero-App framed requests -> OpenAI Chat Completions.

The kernel speaks a tiny length-prefixed protocol on the second serial port.
This process performs the HTTPS call with the official OpenAI Python client.
The API key is read from the request only when the kernel sent one; otherwise
ZERO_API_KEY / OPENAI_API_KEY in the environment is used. Nothing is written
back into the repository.
"""
from __future__ import annotations

import os
import socket
import sys

from openai import OpenAI


def read_exact(conn: socket.socket, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError("serial closed")
        buf += chunk
    return buf


def read_line(conn: socket.socket) -> str:
    buf = b""
    while b"\n" not in buf:
        b = conn.recv(1)
        if not b:
            raise EOFError("serial closed")
        buf += b
    return buf.split(b"\n", 1)[0].decode("utf-8", "replace")


def complete(model: str, base: str, key: str, max_tokens: int, prompt: str) -> str:
    if base in ("", "-"):
        base = os.environ.get("ZERO_API_BASE") or os.environ.get("OPENAI_BASE_URL") or ""
    if key in ("", "-"):
        key = os.environ.get("ZERO_API_KEY") or os.environ.get("OPENAI_API_KEY") or ""
    if model in ("", "-"):
        model = os.environ.get("ZERO_MODEL") or "gpt-4o-mini"
    if not base or not key:
        raise RuntimeError("missing base URL or API key (set endpoint/apikey or ZERO_API_BASE/ZERO_API_KEY)")
    client = OpenAI(base_url=base, api_key=key)
    resp = client.chat.completions.create(
        model=model,
        messages=[{"role": "user", "content": prompt}],
        temperature=0,
        max_tokens=max_tokens,
    )
    text = resp.choices[0].message.content or ""
    return text


def handle(conn: socket.socket, fail: bool) -> None:
    line = read_line(conn)
    if line != "ZREQ1":
        conn.sendall(b"ZERR1\nexpected ZREQ1\n")
        return
    fields = {}
    for _ in range(5):
        item = read_line(conn)
        if ":" not in item:
            conn.sendall(b"ZERR1\nbad field\n")
            return
        k, v = item.split(":", 1)
        fields[k] = v
    try:
        n = int(fields["N"])
    except (KeyError, ValueError):
        conn.sendall(b"ZERR1\nbad length\n")
        return
    prompt = read_exact(conn, n).decode("utf-8", "replace")
    print(f"bridge prompt {n} bytes model={fields.get('M')} base={fields.get('B')}", flush=True)
    if fail:
        conn.sendall(b"ZERR1\ninjected failure\n")
        return
    try:
        text = complete(
            fields.get("M", "-"),
            fields.get("B", "-"),
            fields.get("K", "-"),
            int(fields.get("T") or "256"),
            prompt,
        )
    except Exception as exc:  # noqa: BLE001 — report to the kernel, do not crash the listener
        msg = str(exc).replace("\n", " ")[:180]
        conn.sendall(f"ZERR1\n{msg}\n".encode())
        print(f"bridge error: {msg}", flush=True)
        return
    data = text.encode("utf-8")
    conn.sendall(b"ZOK1\n")
    conn.sendall(f"N:{len(data)}\n".encode())
    conn.sendall(data)
    print(f"bridge reply {len(data)} bytes", flush=True)


def main() -> None:
    import argparse

    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=4546)
    p.add_argument("--fail", action="store_true", help="answer ZERR1 (fallback test)")
    args = p.parse_args()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.host, args.port))
    srv.listen(1)
    print(f"bridge listening on {args.host}:{args.port}", flush=True)
    while True:
        conn, _ = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        try:
            while True:
                handle(conn, args.fail)
        except EOFError:
            pass
        except Exception as exc:  # noqa: BLE001
            print(f"bridge session: {exc}", file=sys.stderr)
        finally:
            conn.close()


if __name__ == "__main__":
    main()
