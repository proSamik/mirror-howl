"""Tests for devicemirroring-hid's live touch queue, with the --stub device (no iPhone, no pymobiledevice3).

Run: python3 helper/test_hid_helper.py
"""
import json
import os
import subprocess
import sys
import time
import unittest

HELPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "devicemirroring-hid.py")


def run(lines, delay, settle=0.6, gap=0.0):
    p = subprocess.Popen([sys.executable, HELPER, "--stub", str(delay)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    time.sleep(0.2)
    for line in lines:
        p.stdin.write(json.dumps(line) + "\n")
        p.stdin.flush()
        if gap:
            time.sleep(gap)
    time.sleep(settle)
    p.stdin.close()
    out = [json.loads(l) for l in p.stdout.read().splitlines() if l.strip()]
    p.wait(timeout=5)
    return out


class LiveTouchQueue(unittest.TestCase):
    def test_click_keeps_its_real_timing(self):
        out = run([{"op": "down", "touch": 1, "x": 0.5, "y": 0.5}], 0.0, settle=0.15) 
        self.assertEqual([e["hid"] for e in out if e.get("event") == "stub"], ["start"])
        out = run([{"op": "down", "touch": 1, "x": 0.5, "y": 0.5}, {"op": "up", "touch": 1, "x": 0.5, "y": 0.5}], 0.0, gap=0.12)
        hid = [e for e in out if e.get("event") == "stub"]
        self.assertEqual([e["hid"] for e in hid], ["start", "end"])
        # The finger stays down as long as the mouse button (about 120 ms here), not a fixed tap length.
        self.assertGreater(hid[1]["t"] - hid[0]["t"], 90)

    def test_moves_coalesce_when_the_device_is_slow(self):
        lines = [{"op": "down", "touch": 1, "x": 0.5, "y": 0.9}]
        lines += [{"op": "move", "touch": 1, "x": 0.5, "y": 0.9 - i * 0.01} for i in range(1, 41)]
        lines += [{"op": "up", "touch": 1, "x": 0.5, "y": 0.4}]
        hid = [e for e in run(lines, 0.02, settle=1.5) if e.get("event") == "stub"]
        kinds = [e["hid"] for e in hid]
        self.assertEqual(kinds[0], "start")
        self.assertEqual(kinds[-1], "end")
        moves = [e for e in hid if e["hid"] == "position"]
        self.assertLess(len(moves), 40)                      # backed-up moves were dropped...
        self.assertAlmostEqual(moves[-1]["y"], 0.5, places=6)  # ...but the newest position still went out
        self.assertAlmostEqual(hid[-1]["y"], 0.4, places=6)   # and the up lands at the release point
        self.assertEqual(hid[0]["edge"], 0)

    def test_requests_still_get_replies(self):
        out = run([{"id": 7, "op": "tap", "x": 0.1, "y": 0.2, "hold": 0.01}, {"id": 8, "op": "ping"}], 0.0, settle=0.4)
        replies = {e["id"]: e["ok"] for e in out if "id" in e}
        self.assertEqual(replies, {7: True, 8: True})


if __name__ == "__main__":
    unittest.main()
