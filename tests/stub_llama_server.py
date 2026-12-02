#!/usr/bin/env python3
"""Test double for llama-server: same CLI flags, /health and streaming /v1/chat/completions in the
llama.cpp OpenAI format. Used only by the test suite; ZEUS never ships or falls back to it.
Script: a user message containing 'TOOL:<name> <json>' makes it call that tool once; after a tool
result it answers 'Tool said: <first 40 chars>'. Otherwise it echoes 'Echo: <message>'."""
import argparse
import json
import re
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ap = argparse.ArgumentParser()
ap.add_argument("--port", type=int)
ap.add_argument("--host")
ap.add_argument("-m")
args, _ = ap.parse_known_args()
START = time.time()


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path == "/health":
            ok = time.time() - START > 1  # pretend loading for 1s, like the real server returns 503
            self.send_response(200 if ok else 503)
            self.end_headers()
            self.wfile.write(b'{"status":"ok"}' if ok else b'{"status":"loading"}')

    def chunk(self, delta, timings=None, finish=None):
        ev = {"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
        if timings:
            ev["timings"] = timings
        self.wfile.write(f"data: {json.dumps(ev)}\n\n".encode())
        self.wfile.flush()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        last = body["messages"][-1]
        m = re.search(r"TOOL:(\w+) (\{.*\})", last["content"] or "") if last["role"] == "user" else None
        prompt_mode = "<tool_call>" in body["messages"][0]["content"]
        if last["role"] == "user" and "CUT" in (last["content"] or ""):  # reply hits max_tokens mid tool call
            self.chunk({"tool_calls": [{"index": 0, "id": "c1", "function": {
                "name": "propose_file", "arguments": '{"path": "big.py", "content": "def f():\\n    pa'}}]}, finish="length")
        elif m and prompt_mode:  # text tool protocol: the call arrives as content, split mid-tag
            text = f'Reading it.<tool_call>{{"name": "{m.group(1)}", "arguments": {m.group(2)}}}</tool_call>'
            for i in range(0, len(text), 5):
                self.chunk({"content": text[i:i + 5]})
        elif m and body.get("tools"):
            self.chunk({"reasoning_content": "thinking about tools"})
            args = m.group(2)
            self.chunk({"tool_calls": [{"index": 0, "id": "c1", "function": {"name": m.group(1), "arguments": ""}}]})
            for i in range(0, len(args), 7):  # arguments arrive in fragments, like the real server
                self.chunk({"tool_calls": [{"index": 0, "function": {"arguments": args[i:i + 7]}}]})
        else:
            res = last["role"] == "tool" or (last["content"] or "").startswith("<tool_result")
            text = f"Tool said: {last['content'][:60]}" if res else f"Echo: {last['content'][-60:]}"
            if "SLOW" in (last["content"] or ""):
                text = "word " * 200
            for w in re.findall(r"\S+\s*", text):
                self.chunk({"content": w})
                time.sleep(0.02 if "word" in w else 0)
        self.chunk({}, {"predicted_n": 5, "predicted_per_second": 2.5, "prompt_n": 50, "prompt_per_second": 80})
        self.wfile.write(b"data: [DONE]\n\n")


ThreadingHTTPServer(("127.0.0.1", args.port), H).serve_forever()
