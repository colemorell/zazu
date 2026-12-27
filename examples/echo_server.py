#!/usr/bin/env python3
import hmac
import json
import os
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = os.environ.get("ZAZU_TOKEN", "")
PORT = int(os.environ.get("PORT", "8787"))
LIMIT = 1_000_000
asked = {}


def job(kind, to, **fields):
    return {"id": str(uuid.uuid4()), "type": kind, "to": to, **fields}


def on_event(event):
    sender = event["from"]
    words = event.get("text", "").lower().split()
    if event["type"] != "message" or not words or words[0] != "zazu":
        return [job("typing", sender, on=False)]
    if words[1:] == ["where", "am", "i"]:
        read = job("location", sender)
        asked[read["id"]] = sender
        return [read]
    if words[1:] == ["share"]:
        return [job("requestLocation", sender, explicit=True)]
    if words[1:] == ["love"]:
        return [job("react", sender, target=event["id"], emoji="❤️")]
    return [job("send", sender, text="You said: " + (" ".join(event["text"].split()[1:]) or "nothing"))]


def on_result(job_id, result):
    sender = asked.pop(job_id, None)
    if not sender:
        return []
    if not result["ok"]:
        return [job("send", sender, text="No location: " + str(result["code"]))]
    place = result.get("address") or result.get("place")
    return [job("send", sender, text="You're near " + (place or f"{result.get('lat')}, {result.get('lng')}"))]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    waiting = []

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        if hmac.compare_digest(self.headers.get("Authorization", "").encode(), f"Bearer {TOKEN}".encode()):
            return True
        self.reply(401, {})
        return False

    def do_GET(self):
        if not self.allowed():
            return
        if self.path != "/jobs":
            return self.reply(404, {})
        jobs, Handler.waiting = Handler.waiting, []
        self.reply(200, {"jobs": jobs})

    def do_POST(self):
        size = int(self.headers.get("Content-Length", 0))
        if not 0 <= size <= LIMIT or not self.allowed():
            self.close_connection = True
            return
        body = json.loads(self.rfile.read(size) or b"{}")
        if self.path == "/events":
            return self.reply(200, {"jobs": on_event(body)})
        if self.path.startswith("/jobs/") and self.path.endswith("/result"):
            Handler.waiting += on_result(self.path.split("/")[2], body)
            return self.reply(200, {})
        self.reply(404, {})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    if not TOKEN:
        raise SystemExit("set ZAZU_TOKEN to the token from ./zazu new-token")
    print(f"listening on http://127.0.0.1:{PORT}", flush=True)
    try:
        ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
    except KeyboardInterrupt:
        pass
