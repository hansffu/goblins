"""Scripted Anthropic and OpenAI models on loopback, run inside a goblin.

The conversation in every request is appended to requests.jsonl in the folder argv[2], and answered
with one word; while the file `hold` is there, the answer waits."""
import json
import sys
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

FOLDER = Path(sys.argv[2])


def anthropic(request):
    message = {"id": "msg_" + uuid.uuid4().hex, "type": "message", "role": "assistant",
               "model": request["model"], "content": [], "stop_reason": None, "stop_sequence": None,
               "usage": {"input_tokens": 1, "output_tokens": 1}}
    if not request.get("stream"):
        return None, {**message, "content": [{"type": "text", "text": "answered"}], "stop_reason": "end_turn"}
    return [{"type": "message_start", "message": message},
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "answered"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None},
             "usage": {"output_tokens": 1}},
            {"type": "message_stop"}], None


def openai(_request):
    id = str(uuid.uuid4())
    return [{"type": "response.created", "response": {"id": id}},
            {"type": "response.output_item.done", "item": {
                "type": "message", "role": "assistant", "id": id,
                "content": [{"type": "output_text", "text": "answered"}]}},
            {"type": "response.completed", "response": {"id": id, "usage": {
                "input_tokens": 0, "output_tokens": 0, "total_tokens": 0}}}], None


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        path = self.path.partition("?")[0]
        if path not in ("/v1/messages", "/v1/responses"):
            self.send_error(404)
            return
        with (FOLDER / "requests.jsonl").open("a") as log:
            log.write(json.dumps(request.get("messages") or request["input"]) + "\n")
        while (FOLDER / "hold").exists():
            time.sleep(.05)
        events, whole = (anthropic if path == "/v1/messages" else openai)(request)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if events else "application/json")
        self.end_headers()
        for event in events or []:
            self.wfile.write(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode())
        if whole:
            self.wfile.write(json.dumps(whole).encode())


FOLDER.mkdir(exist_ok=True)
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Provider).serve_forever()
