#!/usr/bin/env python3
import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

SET_LIMIT = 60
CLEAR_LIMIT = 30
LONGEST_WAIT = 60
PLUGGED_EVERY = float(os.environ.get("PLUGGED_EVERY", "15"))


def parse(text):
    words = text.split()
    if words[:1] == ["clear"] and len(words) <= 2:
        return "clear", words[1] if len(words) == 2 else ""
    if len(words) not in (2, 3):
        return None
    try:
        lat, lng = float(words[0]), float(words[1])
    except ValueError:
        return None
    if not (abs(lat) <= 90 and abs(lng) <= 180):
        return None
    return f"{lat:.6f} {lng:.6f}", words[2] if len(words) == 3 else ""


class Holder:
    def __init__(self, folder, tool):
        self.folder, self.tool = Path(folder), tool
        self.target, self.request, self.state = None, "", "idle"
        self.process, self.ready = None, threading.Event()
        self.began = self.next_try = self.checked = 0.0
        self.failures = 0

    def wanted(self):
        try:
            return parse((self.folder / "target").read_text())
        except OSError:
            return None

    def save(self):
        body = {"target": self.target, "request": self.request, "state": self.state, "at": time.time()}
        temp = self.folder / "state.json.tmp"
        temp.write_text(json.dumps(body))
        os.replace(temp, self.folder / "state.json")

    def end(self):
        if self.process and self.process.poll() is None:
            self.process.send_signal(signal.SIGINT)
            try:
                self.process.wait(5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.process = None

    def failed(self):
        self.end()
        self.state = "failed"
        self.failures += 1
        self.next_try = time.monotonic() + min(2 ** self.failures, LONGEST_WAIT)

    def held(self):
        self.state, self.failures = "held", 0

    def begin(self):
        self.end()
        self.state, self.began, self.checked = "applying", time.monotonic(), 0.0
        self.ready = threading.Event()
        words = ["clear"] if self.target == "clear" else ["set", "--", *self.target.split()]
        try:
            self.process = subprocess.Popen([self.tool, "developer", "dvt", "simulate-location", *words], stdin=subprocess.PIPE,
                                            stdout=subprocess.PIPE, text=True, env={**os.environ, "PYTHONUNBUFFERED": "1"})
        except OSError:
            return self.failed()
        threading.Thread(target=self.listen, args=(self.process, self.ready), daemon=True).start()

    @staticmethod
    def listen(process, ready):
        for line in process.stdout:
            if line.startswith("Press"):
                ready.set()

    def plugged(self):
        try:
            said = subprocess.run([self.tool, "usbmux", "list", "--usb", "--simple"], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, timeout=8).stdout
            return bool(json.loads(said))
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return False

    def watch(self):
        code, age = self.process.poll(), time.monotonic() - self.began
        if self.target == "clear":
            if code == 0:
                self.process = None
                self.held()
            elif code is not None or age > CLEAR_LIMIT:
                self.failed()
        elif code is not None:
            self.failed()
        elif not self.ready.is_set():
            if age > SET_LIMIT:
                self.failed()
        elif time.monotonic() - self.checked >= PLUGGED_EVERY:
            if self.plugged():
                self.checked = time.monotonic()
                self.held()
            else:
                self.failed()

    def step(self):
        want = self.wanted()
        if want and want != (self.target, self.request):
            again = want[0] != self.target or self.state == "failed"
            self.target, self.request = want
            if again:
                self.failures = 0
                self.begin()
        elif self.process:
            self.watch()
        elif self.state == "failed" and time.monotonic() >= self.next_try:
            self.begin()
        self.save()


def main():
    holder = Holder(*sys.argv[1:3])

    def leave(*_):
        holder.end()
        sys.exit(0)

    signal.signal(signal.SIGTERM, leave)
    signal.signal(signal.SIGINT, leave)
    while True:
        holder.step()
        time.sleep(0.5)


if __name__ == "__main__":
    main()
