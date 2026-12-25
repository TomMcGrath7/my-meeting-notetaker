#!/usr/bin/env python3
"""A speech engine that hears nothing and behaves badly on request, for the tests of EngineProcess.

It speaks the protocol in README.md. "Speech" is any block that is not all zeros; a line ends with the
first block of zeros, a jump in time, or `finish`, and its text says how much was heard. Standard library
only.
"""

import argparse
import base64
import json
import os
import subprocess
import sys
import time


def arguments():
    p = argparse.ArgumentParser()
    p.add_argument("--load", type=float, default=0, help="seconds until ready")
    p.add_argument("--no-hello", action="store_true", help="never say anything")
    p.add_argument("--version", type=int, default=1)
    p.add_argument("--languages", default="en,nl,de,es")
    p.add_argument("--error", help="report this instead of ready")
    p.add_argument("--crash-after", type=int, default=0, help="blocks until it dies")
    p.add_argument("--crash-once", help="a file that is made at the first crash; no crash when it exists")
    p.add_argument("--hang-after", type=int, default=0, help="blocks until it stops listening")
    p.add_argument("--slow", type=float, default=0, help="seconds of work per block")
    p.add_argument("--rubbish", type=int, default=0, help="lines of rubbish after every block")
    p.add_argument("--stderr", type=int, default=0, help="bytes of noise on the error output after every block")
    p.add_argument("--ignore-finish", action="store_true")
    p.add_argument("--helper", help="start a helper process and write its number into this file")
    p.add_argument("--log", help="write every start time that was heard into this file")
    return p.parse_args()


def say(**message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def forever():
    while True:
        time.sleep(60)


def main():
    a = arguments()
    if a.helper:
        helper = subprocess.Popen(["sleep", "600"])
        with open(a.helper, "w") as f:
            f.write(str(helper.pid))
    if a.no_hello:
        forever()
    say(type="hello", version=a.version, name="fake engine", languages=a.languages.split(","))

    blocks = 0
    lines = {}  # channel: [start, end]

    def finish_line(channel):
        if channel in lines:
            start, end = lines.pop(channel)
            text = "%.1f seconds" % (end - start)
            say(type="final", channel=channel, start=start, end=end, text=text,
                words=[{"text": text, "start": start, "end": end}])

    for row in sys.stdin:
        m = json.loads(row)
        if m["type"] == "start":
            time.sleep(a.load)
            if a.error:
                say(type="error", message=a.error, fatal=True)
                sys.exit(1)
            say(type="ready")
        elif m["type"] == "finish":
            if a.ignore_finish:
                forever()
            for channel in list(lines):
                finish_line(channel)
            return
        elif m["type"] == "sound":
            blocks += 1
            channel, start = m["channel"], m["start"]
            samples = base64.b64decode(m["samples"])
            end = start + len(samples) / 2 / 16000
            if a.log:
                with open(a.log, "a") as f:
                    f.write("%s %.3f\n" % (channel, start))
            if a.slow:
                time.sleep(a.slow)
            if a.crash_after and blocks == a.crash_after and not (a.crash_once and os.path.exists(a.crash_once)):
                if a.crash_once:
                    open(a.crash_once, "w").close()
                sys.stderr.write("out of memory in layer 7\n")
                sys.stderr.flush()
                os._exit(3)
            if a.hang_after and blocks == a.hang_after:
                forever()
            if a.stderr:
                sys.stderr.write("x" * a.stderr + "\n")
                sys.stderr.flush()
            for i in range(a.rubbish):
                sys.stdout.write(["loading %d%%\n", "{\"type\": %d\n", "[1, %d]\n", "\x00\xff%d\n"][i % 4] % i)
            if any(samples):
                if channel in lines and abs(lines[channel][1] - start) > 0.05:
                    finish_line(channel)
                lines.setdefault(channel, [start, end])[1] = end
                say(type="partial", channel=channel, start=lines[channel][0], text="listening")
            else:
                finish_line(channel)
                say(type="heard", channel=channel, end=end)


if __name__ == "__main__":
    main()
