"""Tiny OpenAI-compatible Chat Completions server.

The completion is x86-64 uasm (or a PATCH block) chosen from the prompt so the
kernel's micro-assembler can run it. No API key is required.
"""
from __future__ import annotations

import json
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


ASM = (
    "mov rdi,r15\n"
    "mov ecx,80\n"
    "mov eax,0x00FF4422\n"
    "red:\n"
    "mov [rdi],eax\n"
    "add rdi,4\n"
    "dec ecx\n"
    "jnz red\n"
    "mov ecx,80\n"
    "mov eax,0x0044FF22\n"
    "grn:\n"
    "mov [rdi],eax\n"
    "add rdi,4\n"
    "dec ecx\n"
    "jnz grn\n"
    "xor eax,eax\n"
    "jmp exit\n"
)


def completion_for(prompt: str) -> str:
    if "```patch" in prompt or "\nPatch:" in prompt:
        nums = [int(n) for n in re.findall(r"(?m)^(\d+): ", prompt)]
        last = max(nums) if nums else 1
        body = (
            "mov rdi,r15\n"
            "mov ecx,80\n"
            "mov eax,0x00FF4422\n"
            "red:\n"
            "mov [rdi],eax\n"
            "add rdi,4\n"
            "dec ecx\n"
            "jnz red\n"
            "mov ecx,80\n"
            "mov eax,0x0044FF22\n"
            "grn:\n"
            "mov [rdi],eax\n"
            "add rdi,4\n"
            "dec ecx\n"
            "jnz grn\n"
            "xor eax,eax\n"
            "jmp exit\n"
        )
        return f"PATCH 1 {last}\n{body}END\n"
    return ASM


class Server(ThreadingHTTPServer):
    def get_request(self):
        sock, addr = super().get_request()
        print(f"accept {addr}", flush=True)
        return sock, addr


class Handler(BaseHTTPRequestHandler):
    log_path = "/tmp/zero-mock.log"

    def log_message(self, fmt: str, *args) -> None:
        return

    def do_POST(self) -> None:  # noqa: N802
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        try:
            body = json.loads(raw.decode("utf-8"))
        except json.JSONDecodeError:
            self.send_error(400, "bad json")
            return
        messages = body.get("messages") or []
        prompt = ""
        for msg in messages:
            if isinstance(msg, dict) and msg.get("role") == "user":
                prompt = str(msg.get("content") or "")
        text = completion_for(prompt)
        with open(self.log_path, "a", encoding="utf-8") as fh:
            fh.write(f"PATH {self.path}\nPROMPT {prompt[:400]!r}\nREPLY {text!r}\n")
        payload = {
            "id": "chatcmpl-zero",
            "object": "chat.completion",
            "created": 0,
            "model": body.get("model") or "mock-asm",
            "choices": [
                {
                    "index": 0,
                    "message": {"role": "assistant", "content": text},
                    "finish_reason": "stop",
                }
            ],
        }
        data = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main() -> None:
    import argparse
    import ssl

    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8765)
    p.add_argument("--tls", action="store_true")
    p.add_argument("--cert", default="")
    p.add_argument("--key", default="")
    args = p.parse_args()
    httpd = Server((args.host, args.port), Handler)
    scheme = "http"
    if args.tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(args.cert, args.key)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        scheme = "https"
    print(f"mock openai {scheme}://{args.host}:{args.port}/v1", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
