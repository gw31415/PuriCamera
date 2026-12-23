import asyncio
import plistlib
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace
from pathlib import Path as FilePath

import av
import numpy as np
from discovery import Endpoint
from receiver import Path, Receiver, annex_b
from wire import encode, enroll, new_id


def fixture():
    codec = av.CodecContext.create("libx264", "w")
    codec.width, codec.height = 1280, 720
    codec.pix_fmt = "yuv420p"
    codec.options = {"preset": "ultrafast", "tune": "zerolatency"}
    frame = av.VideoFrame.from_ndarray(np.full((720, 1280, 3), 100, np.uint8), format="rgb24")
    data = bytes(codec.encode(frame)[0])
    delim = bytes([0, 0, 1])
    nals = data.replace(bytes([0]) + delim, delim).split(delim)[1:]
    sample = b"".join(len(n).to_bytes(4, "big") + n for n in nals[2:])
    return plistlib.dumps([*nals[:2], sample], fmt=plistlib.FMT_BINARY)


class Interop(unittest.IsolatedAsyncioTestCase):
    def test_invalid_nal(self):
        parts = plistlib.loads(fixture())
        parts[2] = parts[2][:-2]
        with self.assertRaises(ValueError):
            annex_b(encode(plistlib.dumps(parts)))

    async def test_switch_and_recover(self):
        lan = Endpoint(False, "192.168.1.5", 49722)
        usb = Endpoint(True, "2", 49722)
        routes = [lan]
        output = []
        events = []
        client = Receiver(SimpleNamespace(key=b"", candidates=lambda: routes), output.append, events.append)

        class FakePath(Path):
            async def start(self, key, session):
                self.session = session or new_id()
                self.seq = 2 if self.endpoint.usb else 1
                self.frame = self.endpoint
                self.task = asyncio.create_task(asyncio.sleep(60))

            async def write(self, kind, **fields):
                self.ack = fields["operation"]

        async def until(condition):
            async with asyncio.timeout(2):
                while not condition():
                    await asyncio.sleep(.01)

        with patch("receiver.Path", FakePath):
            task = asyncio.create_task(client.run())
            try:
                await until(lambda: output == [lan])
                routes.insert(0, usb)
                await until(lambda: output == [lan, usb])
                routes.remove(usb)
                client.current.task.cancel()
                await until(lambda: output == [lan, usb, lan])
                self.assertEqual(client.operation, 3)
            finally:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)

    async def test_rollback(self):
        old = Path(Endpoint(False, "192.168.1.5", 49722), new_id())
        old.task = asyncio.create_task(asyncio.sleep(60))
        old.session = new_id()
        client = Receiver(SimpleNamespace(key=b""), None, lambda _: None)
        client.current = old
        client.published = 25
        operations = []

        class StalePath(Path):
            async def start(self, key, session):
                self.session = session
                self.seq = 24
                self.task = asyncio.create_task(asyncio.sleep(60))

            async def write(self, kind, **fields):
                self.ack = fields["operation"]
                operations.append(self.ack)

        async def restore(kind, **fields):
            old.ack = fields["operation"]
            operations.append(old.ack)

        old.write = restore
        with patch("receiver.Path", StalePath):
            await client.switch(Endpoint(True, "2", 49722))
        self.assertIs(client.current, old)
        self.assertFalse(old.task.done())
        self.assertEqual(operations, [1, 2])
        await old.close()

    async def test_swift(self):
        with tempfile.TemporaryDirectory() as directory:
            file = FilePath(directory) / "sample"
            file.write_bytes(fixture())
            server = await asyncio.create_subprocess_exec(".build/check-windows", str(file),
                                                          stdout=asyncio.subprocess.PIPE)
            try:
                async with asyncio.timeout(12):
                    port = int(await server.stdout.readline())
                    reader, writer = await asyncio.open_connection("127.0.0.1", port)

                    async def compare(digits):
                        self.assertEqual((await server.stdout.readline()).decode().strip(), digits)
                        return True

                    key = await enroll(reader, writer, compare)
                    writer.close()
                    port = int(await server.stdout.readline())
                    path = Path(Endpoint(False, "127.0.0.1", port, "127.0.0.1"), new_id())
                    try:
                        await path.start(key, None)
                        self.assertEqual(path.seq, 7)
                        self.assertEqual(path.frame.shape, (720, 1280, 3))
                        self.assertLess(abs(float(path.frame.mean())-100), 5)
                        await path.write("commit", operation=1)
                        await path.wait(lambda: path.ack == 1)
                    finally:
                        await path.close()
            finally:
                if server.returncode is None:
                    server.terminate()
                await server.wait()


if __name__ == "__main__":
    unittest.main()
