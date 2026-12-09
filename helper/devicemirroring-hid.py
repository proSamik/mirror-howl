#!/usr/bin/env python3
"""devicemirroring-hid: fast touch for Device Mirroring through iOS's CoreDevice HID service.

Device Mirroring (the Mac app) starts one of these per iPhone or iPad and talks to it with newline-delimited JSON on
stdin and stdout. It opens Apple's native remoted tunnel to the device once (no root, no Xcode window) and keeps the
"com.apple.coredevice.hid.indigo" service open, so a tap takes about 30 ms instead of about 1.3 s through
WebDriverAgent. Needs iOS/iPadOS 27 with Developer Mode on and the device paired with this Mac.

Requests  {"id": 1, "op": "tap", "x": 0.5, "y": 0.5, "hold": 0.03}
          {"id": 2, "op": "path", "points": [[x, y, ms], ...], "edge": 0}
          {"id": 3, "op": "button", "page": 12, "code": 233, "hold": 0.05}
          {"id": 4, "op": "ping"}     a real round trip to the device; "stale" when the tunnel is half dead (then it
                                      reconnects in the background)
Live touch (no "id", no reply; the finger follows the Mac's mouse, so speed and lift-off velocity are real):
          {"op": "down", "touch": 1, "x": 0.5, "y": 0.9, "edge": 0}
          {"op": "move", "touch": 1, "x": 0.5, "y": 0.6}
          {"op": "up", "touch": 1, "x": 0.5, "y": 0.4}
          {"op": "cancel", "touch": 1}
          Requests run in order on one queue. When moves back up, only the newest move of a touch is sent.
Replies   {"id": 1, "ok": true, "ms": 31.8}   or   {"id": 1, "ok": false, "error": "..."}
Events    {"event": "ready", "tunnel_ms": 271, "service_ms": 62}   {"event": "error", "error": "..."}
          {"event": "reconnected", "ms": 300, "reason": "..."}

x and y are 0...1 in the panel's native portrait orientation. Uses pymobiledevice3 (GPL-3.0), installed by
scripts/install-hid-helper.sh into its own virtual environment.
"""
import argparse
import asyncio
import collections
import json
import sys
import time

try:
    from pymobiledevice3.remote.core_device.hid_service import (
        DIGITIZER_EVENT_END,
        DIGITIZER_EVENT_POSITION,
        DIGITIZER_EVENT_START,
        HID_BUTTON_STATE_DOWN,
        HID_BUTTON_STATE_UP,
        IndigoHIDService,
        UniversalHIDServiceService,
    )
    from pymobiledevice3.remote.native_tunnel import NativeRemotedTunnel
except ImportError:  # --stub (tests) runs without pymobiledevice3
    DIGITIZER_EVENT_START, DIGITIZER_EVENT_POSITION, DIGITIZER_EVENT_END = 0, 1, 2
    HID_BUTTON_STATE_DOWN, HID_BUTTON_STATE_UP = 1, 0


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


class Session:
    def __init__(self, udid):
        self.udid = udid
        self.tunnel = None
        self.svc = None
        # Only for ping: a request with an answer, to find a half-dead tunnel (Indigo sends never answer).
        self.probe = None
        # Live touches: touch id -> last (x, y, edge), to resume after a reconnect and to end on cancel.
        self.touches = {}

    async def open(self):
        t0 = time.perf_counter()
        self.tunnel = NativeRemotedTunnel(serial=self.udid)
        rsd = await self.tunnel.aopen()
        t1 = time.perf_counter()
        self.svc = IndigoHIDService(rsd)
        await self.svc.__aenter__()
        t2 = time.perf_counter()
        try:
            self.probe = UniversalHIDServiceService(rsd)
            await asyncio.wait_for(self.probe.__aenter__(), 3)
        except Exception:  # noqa: BLE001 - ping then only checks the process
            self.probe = None
        return round((t1 - t0) * 1000), round((t2 - t1) * 1000)

    async def reopen(self, reason):
        started = time.perf_counter()
        await self.close()
        await self.open()
        emit({"event": "reconnected", "ms": round((time.perf_counter() - started) * 1000), "reason": reason})

    async def alive(self):
        """A real round trip over the tunnel (False when it is half dead)."""
        if self.probe is None:
            return True
        try:
            await asyncio.wait_for(self.probe.list_connected_services(), 0.7)
            return True
        except Exception:  # noqa: BLE001
            return False

    async def close(self):
        if self.probe is not None:
            try:
                await self.probe.__aexit__(None, None, None)
            except Exception:
                pass
            self.probe = None
        if self.svc is not None:
            try:
                await self.svc.__aexit__(None, None, None)
            except Exception:
                pass
            self.svc = None
        if self.tunnel is not None:
            try:
                await self.tunnel.aclose()
            except Exception:
                pass
            self.tunnel = None

    async def stream(self, op, req):
        touch = req.get("touch", 0)
        s = self.svc
        if op == "cancel":
            last = self.touches.pop(touch, None)
            if last is not None:
                await s.send_digitizer(last[0], last[1], DIGITIZER_EVENT_END, edge=last[2])
            return
        x, y = float(req["x"]), float(req["y"])
        if op == "down":
            edge = int(req.get("edge", 0))
            self.touches[touch] = (x, y, edge)
            await s.send_digitizer(x, y, DIGITIZER_EVENT_START, edge=edge)
        elif op == "move":
            edge = self.touches.get(touch, (x, y, 0))[2]
            self.touches[touch] = (x, y, edge)
            await s.send_digitizer(x, y, DIGITIZER_EVENT_POSITION, edge=edge)
        else:  # up
            edge = self.touches.pop(touch, (x, y, 0))[2]
            await s.send_digitizer(x, y, DIGITIZER_EVENT_END, edge=edge)

    async def run(self, req):
        op = req.get("op")
        s = self.svc
        if op in ("down", "move", "up", "cancel"):
            await self.stream(op, req)
            return
        if op == "tap":
            x, y = float(req["x"]), float(req["y"])
            await s.send_digitizer(x, y, DIGITIZER_EVENT_START)
            await asyncio.sleep(float(req.get("hold", 0.03)))
            await s.send_digitizer(x, y, DIGITIZER_EVENT_END)
            return
        if op == "path":
            points = req["points"]
            edge = int(req.get("edge", 0))
            if not points:
                return
            start = time.perf_counter()
            for i, (x, y, ms) in enumerate(points):
                wait = start + float(ms) / 1000 - time.perf_counter()
                if wait > 0:
                    await asyncio.sleep(wait)
                kind = DIGITIZER_EVENT_START if i == 0 else DIGITIZER_EVENT_POSITION
                await s.send_digitizer(float(x), float(y), kind, edge=edge)
            x, y, _ = points[-1]
            await s.send_digitizer(float(x), float(y), DIGITIZER_EVENT_END, edge=edge)
            return
        if op == "button":
            page, code = int(req["page"]), int(req["code"])
            await s.send_button(page, code, HID_BUTTON_STATE_DOWN)
            await asyncio.sleep(float(req.get("hold", 0.05)))
            await s.send_button(page, code, HID_BUTTON_STATE_UP)
            return
        raise ValueError(f"unknown op {op!r}")


class StubService:
    """For tests: records every HID event with its time instead of sending it; each send takes `delay` seconds."""

    def __init__(self, delay):
        self.delay = delay
        self.t0 = time.perf_counter()

    async def send_digitizer(self, x, y, kind, edge=0):
        await asyncio.sleep(self.delay)
        name = {DIGITIZER_EVENT_START: "start", DIGITIZER_EVENT_POSITION: "position", DIGITIZER_EVENT_END: "end"}[kind]
        emit({"event": "stub", "hid": name, "x": x, "y": y, "edge": edge, "t": round((time.perf_counter() - self.t0) * 1000, 1)})

    async def send_button(self, page, code, state):
        emit({"event": "stub", "hid": "button", "page": page, "code": code, "state": state})


class StubSession(Session):
    def __init__(self, delay):
        super().__init__("stub")
        self.delay = delay

    async def open(self):
        self.svc = StubService(self.delay)
        return 0, 0

    async def close(self):
        pass

    async def alive(self):
        return True


async def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--udid", help="Hardware UDID of the iPhone or iPad")
    parser.add_argument("--stub", type=float, metavar="SECONDS",
                        help="Tests: no device; record HID events with their times, each send taking SECONDS")
    args = parser.parse_args()
    if args.stub is None and not args.udid:
        parser.error("--udid is required")

    session = StubSession(args.stub) if args.stub is not None else Session(args.udid)
    try:
        t, sv = await session.open()
    except Exception as e:  # noqa: BLE001 - reported to the Mac app, which falls back to the Agent Bridge
        emit({"event": "error", "error": f"{type(e).__name__}: {e}"})
        return 1
    emit({"event": "ready", "tunnel_ms": t, "service_ms": sv})

    queue = collections.deque()
    wake = asyncio.Event()
    io = asyncio.Lock()  # one user of the session at a time (requests, reconnects)

    async def reconnect(reason):
        async with io:
            await session.reopen(reason)

    async def worker():
        while True:
            while not queue:
                wake.clear()
                await wake.wait()
            req = queue.popleft()
            op = req.get("op")
            # Moves backed up: only the newest position of this touch matters (an up carries its own position).
            while op == "move" and queue and queue[0].get("op") == "move" and queue[0].get("touch") == req.get("touch"):
                req = queue.popleft()
            started = time.perf_counter()
            try:
                async with io:
                    try:
                        await session.run(req)
                    except (ConnectionError, OSError, asyncio.IncompleteReadError):
                        # The tunnel dropped (Wi-Fi, sleep): open it again once and retry.
                        await session.reopen("send failed")
                        if op == "move":
                            # The device forgot the finger: put it down again where it is now.
                            req = dict(req, op="down")
                        if op != "up":
                            await session.run(req)
                if "id" in req:
                    emit({"id": req.get("id"), "ok": True, "ms": round((time.perf_counter() - started) * 1000, 1)})
            except Exception as e:  # noqa: BLE001
                if "id" in req:
                    emit({"id": req.get("id"), "ok": False, "error": f"{type(e).__name__}: {e}"})

    async def ping(req):
        started = time.perf_counter()
        if await session.alive():
            emit({"id": req.get("id"), "ok": True, "ms": round((time.perf_counter() - started) * 1000, 1)})
            return
        emit({"id": req.get("id"), "ok": False, "error": "stale"})
        try:
            await reconnect("ping got no answer")
        except Exception as e:  # noqa: BLE001
            emit({"event": "error", "error": f"{type(e).__name__}: {e}"})

    work = asyncio.create_task(worker())
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    try:
        while True:
            line = await reader.readline()
            if not line:
                break
            try:
                req = json.loads(line)
            except ValueError:
                continue
            if req.get("op") == "ping":
                asyncio.create_task(ping(req))  # beside the queue, so a long gesture does not delay it
                continue
            queue.append(req)
            wake.set()
    finally:
        work.cancel()
        await session.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
