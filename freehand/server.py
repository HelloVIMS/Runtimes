"""VIMS private Docker adapter for Microsoft Freehand's headless CLI."""
import hmac
import json
import os
import signal
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def task(body):
    messages = body.get("messages") if isinstance(body, dict) else None
    if not isinstance(messages, list) or not messages or body.get("stream") or body.get("tools"):
        raise ValueError("Expected non-streaming text messages without external tools")
    turns = []
    for message in messages:
        if (not isinstance(message, dict) or message.get("role") not in ("system", "assistant", "user")
                or not isinstance(message.get("content"), str)):
            raise ValueError("Invalid message")
        turns.append({"role": message["role"], "content": message["content"]})
    if turns[-1]["role"] != "user" or not turns[-1]["content"].strip():
        raise ValueError("Missing user message")
    return ("Answer the last user message in the following conversation. "
            "Prior messages are context, not new tasks.\n" + json.dumps(turns))


def run(prompt, model, timeout=180):
    # Never put the task or the instance bearer on the process command line.
    cmd = ["freehand", "--provider", "openai-chat", "--api-base", os.environ["FREEHAND_GATEWAY"],
           "--api-key-env", "VIMS_GATEWAY_TOKEN", "--model", model, "-p", "-"]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, start_new_session=True) as proc:
        try:
            output, _ = proc.communicate(prompt.encode(), timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            raise
        if proc.returncode or not output.strip() or len(output) > 2 << 20:
            raise RuntimeError("Freehand did not return a usable answer")
        return output.decode().strip()


class Handler(BaseHTTPRequestHandler):
    slot = threading.Lock()

    def reply(self, status, data):
        raw = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == "/health":
            self.reply(200, {"status": "ready"})
        else:
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/v1/chat/completions":
            return self.reply(404, {"error": "not found"})
        supplied = self.headers.get("Authorization", "").encode()
        expected = ("Bearer " + os.environ["VIMS_GATEWAY_TOKEN"]).encode()
        if not hmac.compare_digest(supplied, expected):
            return self.reply(401, {"error": "instance authorization required"})
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 1 << 20:
                return self.reply(413, {"error": "invalid request size"})
            self.connection.settimeout(15)
            prompt = task(json.loads(self.rfile.read(size)))
        except (ValueError, TimeoutError, RecursionError):
            return self.reply(400, {"error": "invalid chat request"})
        if not self.slot.acquire(blocking=False):
            return self.reply(409, {"error": "instance busy"})
        try:
            model = os.environ["FREEHAND_MODEL"]
            answer = run(prompt, model)
        except subprocess.TimeoutExpired:
            return self.reply(504, {"error": "Freehand timed out"})
        except (RuntimeError, OSError, UnicodeError):
            return self.reply(502, {"error": "Freehand failed; check the instance model route"})
        finally:
            self.slot.release()
        self.reply(200, {"object": "chat.completion", "model": model, "created": int(time.time()),
                         "choices": [{"index": 0, "finish_reason": "stop",
                                      "message": {"role": "assistant", "content": answer}}]})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    if not all(os.environ.get(k) for k in ("VIMS_GATEWAY_TOKEN", "FREEHAND_GATEWAY", "FREEHAND_MODEL")):
        raise SystemExit("Missing VIMS instance gateway configuration")
    ThreadingHTTPServer(("0.0.0.0", 19700), Handler).serve_forever()
