import asyncio
import contextlib
import plistlib
import ssl
import time
from collections import deque

import av

from wire import decode, new_id, receive, send


def annex_b(image):
    parts = plistlib.loads(decode(image))
    if not isinstance(parts, list) or len(parts) != 3 or not all(
            isinstance(p, bytes) and p for p in parts):
        raise ValueError("不正な映像データ")
    sps, pps, sample = parts
    if sps[0] & 31 != 7 or pps[0] & 31 != 8:
        raise ValueError("不正なH.264パラメータ")
    start = bytes([0, 0, 0, 1])
    result = bytearray(start + sps + start + pps)
    pos = 0
    while pos < len(sample):
        length = int.from_bytes(sample[pos:pos+4], "big")
        pos += 4
        if not length or pos + length > len(sample):
            raise ValueError("不正なNAL長")
        result.extend(start)
        result.extend(sample[pos:pos+length])
        pos += length
    return bytes(result)


class Decoder:
    def __init__(self):
        self.codec = av.CodecContext.create("h264", "r")
        self.codec.thread_count = 1

    def decode(self, image):
        frames = self.codec.decode(av.Packet(annex_b(image)))
        if len(frames) != 1 or (frames[0].width, frames[0].height) != (1280, 720):
            raise ValueError("720pの独立フレームが必要です")
        return frames[0].to_ndarray(format="rgb24")


class Path:
    def __init__(self, endpoint, usage):
        self.endpoint = endpoint
        self.id = new_id()
        self.usage = usage
        self.session = self.writer = self.task = None
        self.ack = self.seq = 0
        self.frame = None
        self.updated = asyncio.Event()
        self.last = self.pong = time.monotonic()

    async def write(self, kind, **fields):
        await send(self.writer, kind, id=self.id, videoSession=self.session, **fields)

    async def start(self, key, session):
        self.reader, self.writer = await self.endpoint.connect(key)
        self.session = session
        await self.write("videoHello", videoVersion=1)
        msg = await receive(self.reader)
        if (msg["kind"] != "videoWelcome" or msg["id"] != self.id or msg.get("videoVersion") != 1
                or not msg.get("videoSession") or (session and msg["videoSession"] != session)):
            raise ValueError("映像専用接続に失敗しました。配信先とアプリの版を確認してください")
        self.session = msg["videoSession"]
        await self.write("prepare", mode=dict(phone=True, usb=self.endpoint.usb),
                         automaticRender=False, usage=self.usage)
        self.last = self.pong = time.monotonic()
        self.task = asyncio.create_task(self.pump())
        self.task.add_done_callback(lambda _: self.updated.set())
        await self.wait(lambda: self.frame is not None)

    async def wait(self, predicate):
        while True:
            self.updated.clear()
            if self.task.done():
                await self.task
                raise ConnectionError("切断")
            if predicate():
                return
            await self.updated.wait()

    async def pump(self):
        decoder = Decoder()

        async def heartbeat():
            while True:
                await self.write("ping")
                await asyncio.sleep(1)
                if time.monotonic() - min(self.pong, self.last) >= 3:
                    raise TimeoutError("映像または応答が途絶えました")

        async def read():
            while True:
                p = await receive(self.reader)
                if p["id"] != self.id or p.get("videoSession") != self.session:
                    raise ValueError("セッション不一致")
                if p["kind"] == "pong":
                    self.pong = time.monotonic()
                elif p["kind"] == "ack":
                    self.ack = p["operation"]
                elif p["kind"] == "frame" and p.get("usage") == self.usage and p["seq"] > self.seq:
                    self.frame = await asyncio.to_thread(decoder.decode, p["image"])
                    self.seq, self.last = p["seq"], time.monotonic()
                elif p["kind"] == "error":
                    raise ValueError("iPhoneの映像生成に失敗しました")
                self.updated.set()

        tasks = [asyncio.create_task(f()) for f in (heartbeat, read)]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                await task
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    async def close(self):
        if self.task:
            self.task.cancel()
            await asyncio.gather(self.task, return_exceptions=True)
        if self.writer:
            self.writer.transport.abort()


class Receiver:
    def __init__(self, discovery, output, report=print):
        self.discovery, self.output, self.report = discovery, output, report
        self.current = self.candidate = None
        self.operation = self.published = 0
        self.usage = new_id()
        self.retry = {}
        self.failures = deque()
        self.frozen = False
        self.last_publication = 0

    async def commit(self, path):
        self.operation += 1
        op = self.operation
        await path.write("commit", operation=op)
        await path.wait(lambda: path.ack == op)

    def failed(self, endpoint, error):
        now = time.monotonic()
        count = self.retry.get(endpoint, (0, 0))[0] + 1
        delay = min(10, 2 ** min(count-1, 4))
        if isinstance(error, ssl.SSLError):
            delay = float("inf")
            self.report("認証に失敗しました。iPhoneの配信先と登録を確認し、配信を再開してください")
        self.retry[endpoint] = count, now + delay
        if not endpoint.usb:
            self.failures.append(now)
        self.report(f'{"USB" if endpoint.usb else "LAN"}: {error or type(error).__name__}')

    async def switch(self, endpoint):
        old = self.current
        candidate = Path(endpoint, self.usage)
        committed = False
        try:
            async with asyncio.timeout(6):
                await candidate.start(self.discovery.key, old.session if old else None)
                committed = True
                await self.commit(candidate)
            self.frozen = True
            deadline = (self.last_publication or time.monotonic()) + 3
            try:
                async with asyncio.timeout(1):
                    await candidate.wait(lambda: candidate.seq > self.published)
            except TimeoutError:
                if not old or not old.task.done():
                    raise
                async with asyncio.timeout(max(0, deadline - time.monotonic())):
                    await candidate.wait(lambda: candidate.seq > self.published)
            if self.output(candidate.frame) is False:
                raise BufferError("出力が混雑しています")
            self.published = candidate.seq
            self.last_publication = time.monotonic()
            self.current = candidate
            self.retry.pop(endpoint, None)
            self.report("USB 配信中" if endpoint.usb else "LAN 配信中")
            if old:
                await old.close()
        except Exception as error:
            self.failed(endpoint, error)
            if committed and old and not old.task.done():
                try:
                    remaining = (self.last_publication or time.monotonic()) + 3 - time.monotonic()
                    async with asyncio.timeout(max(0, min(1.5, remaining))):
                        await self.commit(old)
                except Exception:
                    await old.close()
        finally:
            self.frozen = False
            if candidate is not self.current:
                await candidate.close()

    async def run(self):
        try:
            while True:
                now = time.monotonic()
                if self.candidate and self.candidate.done():
                    await self.candidate
                    self.candidate = None
                active = self.current
                if active and active.task.done() and not self.candidate:
                    error = None if active.task.cancelled() else active.task.exception()
                    self.failed(active.endpoint, error or ConnectionError("切断"))
                    await active.close()
                    self.current = None
                    self.published = 0
                    self.last_publication = 0
                    self.usage = new_id()
                    self.failures.clear()
                    self.report("再接続中")
                elif active and not self.frozen and active.seq > self.published:
                    if self.output(active.frame) is not False:
                        self.published = active.seq
                        self.last_publication = time.monotonic()

                while self.failures and self.failures[0] <= now-60:
                    self.failures.popleft()
                if not self.candidate:
                    for ep in self.discovery.candidates():
                        if self.current and (self.current.endpoint.usb or not ep.usb):
                            break
                        if self.retry.get(ep, (0, 0))[1] > now or (not ep.usb and len(self.failures) >= 12):
                            continue
                        self.candidate = asyncio.create_task(self.switch(ep))
                        break
                await asyncio.sleep(.008)
        finally:
            if self.candidate:
                self.candidate.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await self.candidate
            if self.current:
                await self.current.close()
