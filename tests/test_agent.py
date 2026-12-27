#!/usr/bin/env python3
import base64
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
AGENT = ROOT / "build/tests/Zazu"
ANA = "+15555550101"
BEN = "+15555550102"
EPOCH = 978307200
BODY = ("BAtzdHJlYW10eXBlZIHoA4QBQISEhBJOU0F0dHJpYnV0ZWRTdHJpbmcAhIQITlNPYmplY3QAhZKEhIQITlNTdHJpbmcBlIQBKw1m"
        "cm9tIHRoZSBib2R5hoQCaUkBDZKEhIQMTlNEaWN0aW9uYXJ5AJSEAWkAhoY=")

SCHEMA = """
create table message (ROWID integer primary key autoincrement, guid text, text text, attributedBody blob, handle_id integer,
  service text default 'iMessage', date integer, is_from_me integer default 0, is_sent integer default 0,
  is_delivered integer default 0, error integer default 0, cache_has_attachments integer default 0,
  is_audio_message integer default 0, item_type integer default 0, associated_message_type integer default 0,
  associated_message_guid text, associated_message_emoji text, balloon_bundle_id text, destination_caller_id text,
  share_status integer default 0, share_direction integer default 0);
create table handle (ROWID integer primary key autoincrement, id text);
create table chat (ROWID integer primary key autoincrement, chat_identifier text, style integer);
create table chat_message_join (chat_id integer, message_id integer);
create table attachment (ROWID integer primary key autoincrement, filename text, mime_type text, uti text);
create table message_attachment_join (message_id integer, attachment_id integer);
"""


def setUpModule():
    AGENT.parent.mkdir(parents=True, exist_ok=True)
    sources = sorted(str(p) for p in ROOT.glob("Sources/Zazu/*.swift"))
    if AGENT.exists() and all(os.path.getmtime(p) < AGENT.stat().st_mtime for p in sources):
        return
    subprocess.run(["xcrun", "swiftc", "-suppress-warnings", "-D", "TESTING", "-module-name", "Zazu", "-o", AGENT, *sources], check=True)


class Bot:
    def __init__(self):
        self.events, self.results, self.jobs, self.replies = [], [], [], []
        self.tokens, self.status, self.refuse, self.lock = set(), 200, None, threading.Lock()
        bot = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def answer(self, status, body):
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                with bot.lock:
                    bot.tokens.add(self.headers.get("Authorization"))
                    jobs, bot.jobs = bot.jobs, []
                self.answer(200, {"jobs": jobs})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                with bot.lock:
                    if self.path == "/events":
                        if bot.status != 200 or bot.refuse and body.get("text") == bot.refuse:
                            bot.events.append({"refused": body["id"]})
                            return self.answer(500, {})
                        bot.events.append(body)
                        jobs, bot.replies = bot.replies, []
                        return self.answer(200, {"jobs": jobs})
                    bot.results.append((self.path.split("/")[2], body))
                self.answer(200, {})

            def log_message(self, *args):
                pass

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.http.daemon_threads = True
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.http.server_port}"

    def close(self):
        self.http.shutdown()
        self.http.server_close()


def until(check, seconds=12):
    end = time.time() + seconds
    while time.time() < end:
        value = check()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("nothing happened in time")


class AgentTest(unittest.TestCase):
    config = {}

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home, self.messages = Path(self.tmp.name, "home"), Path(self.tmp.name, "messages")
        self.home.mkdir()
        self.messages.mkdir()
        self.db = sqlite3.connect(self.messages / "chat.db", isolation_level=None)
        self.db.execute("pragma journal_mode=wal")
        self.db.executescript(SCHEMA)
        self.bot, self.agent, self.log, self.count = Bot(), None, Path(self.tmp.name, "log"), 0
        self.add(ANA, "before the first start")

    def tearDown(self):
        self.stop()
        self.db.close()
        self.bot.close()
        self.tmp.cleanup()

    def env(self, token="test-token-0123456789"):
        env = {"PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"], "ZAZU_HOME": str(self.home), "ZAZU_MESSAGES_DIR": str(self.messages)}
        return {**env, "ZAZU_TOKEN": token} if token else env

    def write_config(self, **changes):
        self.home.joinpath("config.json").write_text(json.dumps({"server": self.bot.url, "dryRun": True, **changes}))

    def start(self, **changes):
        self.write_config(**changes)
        seen = self.log.read_text().count("started ") if self.log.exists() else 0
        with self.log.open("a") as log:
            self.agent = subprocess.Popen([AGENT], env=self.env(), stdout=log, stderr=subprocess.STDOUT)
        until(lambda: self.log.read_text().count("started ") > seen)

    def stop(self):
        if self.agent:
            self.agent.terminate()
            self.agent.wait()
            self.agent = None

    def add(self, who, text=None, style=45, age=0, **columns):
        self.count += 1
        guid = columns.pop("guid", f"GUID-{self.count}")
        handle = self.db.execute("select ROWID from handle where id = ?", [who]).fetchone()
        handle = handle[0] if handle else self.db.execute("insert into handle (id) values (?)", [who]).lastrowid
        chat = self.db.execute("select ROWID from chat where chat_identifier = ? and style = ?", [who, style]).fetchone()
        chat = chat[0] if chat else self.db.execute("insert into chat (chat_identifier, style) values (?, ?)", [who, style]).lastrowid
        row = {"guid": guid, "text": text, "handle_id": handle, "date": int((time.time() - EPOCH - age) * 1e9), **columns}
        self.db.execute("begin")
        rowid = self.db.execute(f"insert into message ({','.join(row)}) values ({','.join('?' * len(row))})", list(row.values())).lastrowid
        self.db.execute("insert into chat_message_join values (?, ?)", [chat, rowid])
        self.db.execute("commit")
        return guid

    def attach(self, guid, filename, mime=None, uti=None):
        row = self.db.execute("select ROWID from message where guid = ?", [guid]).fetchone()[0]
        file = self.db.execute("insert into attachment (filename, mime_type, uti) values (?, ?, ?)", [filename, mime, uti]).lastrowid
        self.db.execute("insert into message_attachment_join values (?, ?)", [row, file])

    def event(self, guid):
        return until(lambda: next((e for e in self.bot.events if e.get("id") == guid), None))

    def result(self, job, **fields):
        self.bot.jobs.append({"id": job, "to": ANA, **fields})
        return until(lambda: next((b for i, b in self.bot.results if i == job), None))


class Messages(AgentTest):
    def test_new_message_reaches_the_server(self):
        self.start()
        event = self.event(self.add(ANA, "hello there"))
        self.assertEqual((event["type"], event["from"], event["text"]), ("message", ANA, "hello there"))
        self.assertEqual(len(self.bot.events), 1)
        self.assertIn("Bearer test-token-0123456789", self.bot.tokens)

    def test_only_fresh_direct_imessages_count(self):
        self.start()
        self.add("group", "group chat", style=43)
        self.add(ANA, "mine", is_from_me=1)
        self.add(ANA, "sms", service="SMS")
        self.add(ANA, "old", age=1200)
        self.add(ANA, "to myself", destination_caller_id="tel:" + ANA)
        self.event(self.add(ANA, "last"))
        self.assertEqual([e["text"] for e in self.bot.events], ["last"])

    def test_text_kept_only_in_the_attributed_body(self):
        self.start()
        self.assertEqual(self.event(self.add(ANA, None, attributedBody=base64.b64decode(BODY)))["text"], "from the body")

    def test_allow_list(self):
        self.start(allow=[ANA])
        self.add(BEN, "not me")
        self.event(self.add(ANA, "me"))
        self.assertEqual([e["from"] for e in self.bot.events], [ANA])
        self.assertEqual(self.result("other", to=BEN, type="send", text="hi")["code"], "not_allowed")

    def test_retry_and_restart_lose_and_repeat_nothing(self):
        self.start()
        self.bot.status = 500
        first = self.add(ANA, "first")
        until(lambda: self.bot.events)
        self.stop()
        second = self.add(ANA, "second")
        self.bot.status = 200
        self.bot.events.clear()
        self.start()
        self.event(first)
        self.event(second)
        self.stop()
        self.start()
        self.event(self.add(ANA, "third"))
        self.assertEqual([e["text"] for e in self.bot.events], ["first", "second", "third"])

    def test_one_refused_message_does_not_hold_others(self):
        self.start()
        self.bot.refuse = "poison"
        self.add(ANA, "poison")
        until(lambda: self.bot.events)
        self.event(self.add(BEN, "fine"))

    def test_a_flood_loses_nothing(self):
        self.start()
        self.stop()
        for i in range(520):
            last = self.add(ANA, f"n{i}")
        self.add(ANA, "Loved", associated_message_type=2000, associated_message_guid="p:0/" + last)
        self.start()
        until(lambda: len(self.bot.events) == 521, 40)
        self.assertEqual([e["text"] for e in self.bot.events[:520]], [f"n{i}" for i in range(520)])

    def test_reaction(self):
        self.start()
        target = self.add(ANA, "nice", is_from_me=1)
        event = self.event(self.add(ANA, "Loved", associated_message_type=2000, associated_message_guid="p:0/" + target))
        self.assertEqual((event["type"], event["emoji"], event["target"], event["text"]), ("reaction", "heart", target, "nice"))

    def test_attachment_kind(self):
        self.start()
        self.bot.status = 500
        guid = self.add(ANA, "\ufffc", cache_has_attachments=1)
        self.attach(guid, "~/x.heic", "image/heic")
        until(lambda: self.bot.events)
        self.bot.status = 200
        self.assertEqual(self.event(guid)["attachment"], {"kind": "image"})

    def test_log_holds_no_words_or_handles(self):
        self.start(location=True)
        self.event(self.add(ANA, "secret words"))
        self.result("quiet", type="send", text="secret answer")
        self.result("quiet-place", type="location")
        log = self.log.read_text()
        for private in ["secret", ANA, "5550101", "test-token"]:
            self.assertNotIn(private, log)


class JobTests(AgentTest):
    def test_send_from_an_event_reply(self):
        self.start()
        self.bot.replies = [{"id": "reply-1", "type": "send", "to": ANA, "text": "hi"}]
        self.add(ANA, "hello")
        until(lambda: self.bot.results)
        job, result = self.bot.results[0]
        self.assertEqual((job, result["ok"], result["final"], result["dryRun"]), ("reply-1", True, True, True))

    def test_job_runs_once(self):
        self.start()
        self.result("one", type="send", text="hi")
        self.bot.jobs.append({"id": "one", "to": ANA, "type": "send", "text": "hi"})
        self.result("two", type="typing", on=True)
        self.stop()
        self.start()
        self.bot.jobs.append({"id": "one", "to": ANA, "type": "send", "text": "hi"})
        self.result("three", type="react", target="GUID-1", emoji="👍")
        self.assertEqual([i for i, _ in self.bot.results].count("one"), 1)

    def test_bad_jobs(self):
        self.start()
        self.assertEqual(self.result("a", type="dance")["code"], "unknown_type")
        self.assertEqual(self.result("b", type="react")["code"], "bad_job")
        self.assertEqual(self.result("c", type="send", text="")["code"], "empty")
        self.assertEqual(self.result("d", type="send", to="", text="x")["code"], "no_recipient")
        for to in ["-e", "--", "-x@example.com", "ana", "a b@example.com"]:
            self.assertEqual(self.result("to" + str(len(self.bot.results)), to=to, type="send", text="x")["code"], "bad_recipient")
        self.bot.jobs.append({"id": "../events", "to": ANA, "type": "send", "text": "x"})
        self.result("e", type="typing")
        self.assertNotIn("..", [i for i, _ in self.bot.results])


class Location(AgentTest):
    def share(self, status):
        self.add(ANA, item_type=4, share_direction=1, share_status=status)

    def pin(self, guid):
        card = self.messages / "pin.loc.vcf"
        card.write_text("BEGIN:VCARD\nURL:https://maps.apple.com/?ll=1.5\\,2.5\nEND:VCARD\n")
        self.attach(guid, str(card), uti="public.vlocation")

    def pinned_text(self):
        self.bot.status = 500
        guid = self.add(ANA, "here", cache_has_attachments=1)
        self.pin(guid)
        until(lambda: self.bot.events)
        self.bot.status = 200
        return self.event(guid)

    def test_off_by_default(self):
        self.start()
        self.share(0)
        self.assertEqual(self.result("read", type="location")["code"], "location_off")
        self.assertEqual(self.result("ask", type="requestLocation")["code"], "location_off")
        event = self.pinned_text()
        self.assertEqual((event["text"], event["attachment"]), ("here", {"kind": "location"}))
        self.assertNotIn("share", [e.get("type") for e in self.bot.events])

    def test_only_people_who_share(self):
        self.start(location=True)
        self.assertEqual(self.result("before", type="location")["code"], "not_sharing")
        self.share(0)
        until(lambda: [e for e in self.bot.events if e.get("type") == "share" and e["started"]])
        self.assertEqual(self.result("during", type="location")["code"], "dry_run")
        self.assertEqual(self.result("again", type="requestLocation")["code"], "already_sharing")
        self.assertEqual(self.result("other", to=BEN, type="location")["code"], "not_sharing")
        self.share(1)
        until(lambda: [e for e in self.bot.events if e.get("type") == "share" and not e["started"]])
        self.assertEqual(self.result("after", type="location")["code"], "not_sharing")

    def test_pin_is_read_when_on(self):
        self.start(location=True)
        self.assertEqual(self.pinned_text()["text"], "here https://maps.apple.com/?ll=1.5,2.5")


class Phone(AgentTest):
    def setUp(self):
        super().setUp()
        self.folder, self.calls, self.holder = self.home / "phone", Path(self.tmp.name, "calls"), None
        self.folder.mkdir()
        self.tool = Path(self.tmp.name, "tool")
        self.tool.write_text(f"""#!/bin/sh
cd "{self.tmp.name}"
[ "$1" = usbmux ] && {{ [ -e unplugged ] && echo "[]" || echo '["phone"]'; exit; }}
echo "$@" >> calls
[ -e broken ] && {{ sleep 1; exit 1; }}
[ "$4" = clear ] && exit
sleep 1
echo "Press Ctrl+C"
exec cat > /dev/null
""")
        self.tool.chmod(0o755)

    def tearDown(self):
        if self.holder:
            self.holder.terminate()
            self.holder.wait()
        super().tearDown()

    def hold(self):
        self.holder = subprocess.Popen([sys.executable, ROOT / "scripts/hold_phone_location.py", self.folder, self.tool],
                                       env={**os.environ, "PLUGGED_EVERY": "1"})
        until(lambda: (self.folder / "state.json").exists())

    def move(self, job, **fields):
        self.bot.jobs.append({"id": job, "type": "phoneLocation", **fields})
        return until(lambda: next((b for i, b in self.bot.results if i == job), None), 20)

    def test_off_by_default(self):
        self.start(dryRun=False, typing=False)
        self.assertEqual(self.move("a", lat=1, lng=2)["code"], "phone_location_off")

    def test_move_and_clear(self):
        self.start(dryRun=False, typing=False, phoneLocation=True)
        self.assertEqual(self.move("a", lat=1, lng=2)["code"], "phone_holder_off")
        self.hold()
        self.assertEqual(self.move("b", lat=91, lng=2)["code"], "bad_job")
        self.assertTrue(self.move("c", lat=1.5, lng=-2.5)["ok"])
        self.assertTrue(self.move("d", clear=True)["ok"])
        self.assertEqual(self.calls.read_text().splitlines(), ["developer dvt simulate-location set -- 1.500000 -2.500000",
                                                               "developer dvt simulate-location clear"])

    def test_no_phone_then_a_phone(self):
        broken = Path(self.tmp.name, "broken")
        broken.touch()
        self.hold()
        self.start(dryRun=False, typing=False, phoneLocation=True)
        self.assertEqual(self.move("a", lat=1.5, lng=2.5)["code"], "phone_unreachable")
        broken.unlink()
        self.assertTrue(self.move("b", lat=1.5, lng=2.5)["ok"])

    def test_unplugged_is_not_held(self):
        state = lambda: json.loads((self.folder / "state.json").read_text())["state"]
        unplugged = Path(self.tmp.name, "unplugged")
        self.hold()
        (self.folder / "target").write_text("1.5 2.5\n")
        until(lambda: state() == "held")
        unplugged.touch()
        until(lambda: state() == "failed")
        unplugged.unlink()
        until(lambda: state() == "held")


class Settings(AgentTest):
    def refused(self, token=None, **changes):
        self.write_config(**changes)
        return subprocess.run([AGENT], env=self.env(token), capture_output=True, text=True, timeout=20)

    def test_bad_settings_stop_the_start(self):
        for changes, words in [({"locaton": True}, "unknown key locaton"), ({"location": "yes"}, "must be true or false"),
                               ({"server": "http://example.com"}, "must use https")]:
            run = self.refused(**changes)
            self.assertEqual(run.returncode, 1)
            self.assertIn(words, run.stdout)

    def test_no_token_no_start(self):
        run = self.refused()
        self.assertEqual(run.returncode, 1)
        self.assertIn("no server token", run.stdout)

    def test_doctor(self):
        self.write_config()
        run = subprocess.run([AGENT, "--doctor"], env=self.env(), capture_output=True, text=True, timeout=30)
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertIn("location off", run.stdout)


if __name__ == "__main__":
    unittest.main()
