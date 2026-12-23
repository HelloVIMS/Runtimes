import http.client
import json
import os
import secrets
import shutil
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

from server import Handler


class Gateway(BaseHTTPRequestHandler):
    """Loopback protocol fixture; the actual CLI runs in the networkless image."""
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if (self.path != "/v1/chat/completions" or request.get("model") != "test-model"
                or self.headers.get("Authorization") != "Bearer " + os.environ["VIMS_GATEWAY_TOKEN"]
                or "test-question" not in str(request["messages"])):
            self.send_error(400)
            return
        answer = {"role": "assistant", "content": "test-answer"}
        result = {"id": "test", "model": "test-model", "choices": [
            {"index": 0, "message": answer, "delta": answer, "finish_reason": "stop"}]}
        data = json.dumps(result).encode()
        self.send_response(200)
        if request.get("stream"):
            self.send_header("Content-Type", "text/event-stream")
            data = b"data: " + data + b"\n\ndata: [DONE]\n\n"
        else:
            self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(data)


class RuntimeTest(unittest.TestCase):
    def serve(self, handler):
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return server.server_port

    def setUp(self):
        self.token = secrets.token_hex(32)
        env = patch.dict(os.environ, VIMS_GATEWAY_TOKEN=self.token, FREEHAND_MODEL="test-model")
        env.start()
        self.addCleanup(env.stop)
        self.port = self.serve(Handler)
        self.turn = {"messages": [{"role": "user", "content": "test-question"}]}

    def post(self, body, auth=True):
        client = http.client.HTTPConnection("127.0.0.1", self.port, timeout=25)
        self.addCleanup(client.close)
        headers = {"Authorization": "Bearer " + self.token} if auth else {}
        client.request("POST", "/v1/chat/completions", json.dumps(body), headers)
        reply = client.getresponse()
        return reply.status, json.loads(reply.read())

    def test_rejects_invalid_requests_and_contention(self):
        self.assertEqual(self.post(self.turn, False)[0], 401)
        for body in ({}, [], {"messages": [None]}, dict(self.turn, stream=True),
                     dict(self.turn, tools=[{}]), {"messages": [{"role": "system", "content": "x"}]}):
            self.assertEqual(self.post(body)[0], 400)
        client = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        self.addCleanup(client.close)
        client.request("POST", "/v1/chat/completions", headers={
            "Authorization": "Bearer " + self.token, "Content-Length": str((1 << 20) + 1)})
        self.assertEqual(client.getresponse().status, 413)
        with Handler.slot:
            self.assertEqual(self.post(self.turn)[0], 409)

    @unittest.skipUnless(shutil.which("freehand") and os.getenv("VIMS_TEST_IMAGE"), "container test")
    def test_real_harness(self):
        os.environ["FREEHAND_GATEWAY"] = f"http://127.0.0.1:{self.serve(Gateway)}/v1"
        status, result = self.post(self.turn)
        self.assertEqual(status, 200, result)
        self.assertIn("test-answer", result["choices"][0]["message"]["content"])
