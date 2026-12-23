"""Local Apple Mobile Device Service and IPv4 LAN discovery."""
import asyncio
import hmac
import ipaddress
import plistlib
import socket
import struct
import sys
from dataclasses import dataclass

import ifaddr
from zeroconf import IPVersion, ServiceStateChange
from zeroconf.asyncio import AsyncServiceBrowser, AsyncServiceInfo, AsyncZeroconf
from wire import encode, tls_context

SERVICE = "_puriwin._tcp.local."


async def mux(command, **params):
    # Use Apple's local usbmux plist protocol directly, never a network proxy.
    family = socket.AF_UNIX if sys.platform == "darwin" else socket.AF_INET
    addr = "/var/run/usbmuxd" if sys.platform == "darwin" else ("127.0.0.1", 27015)
    sock = socket.socket(family, socket.SOCK_STREAM)
    sock.setblocking(False)
    loop = asyncio.get_running_loop()

    async def read(n):
        buf = bytearray()
        while len(buf) < n:
            part = await loop.sock_recv(sock, n - len(buf))
            if not part:
                raise OSError("USBサービスが切断されました")
            buf.extend(part)
        return buf

    try:
        async with asyncio.timeout(2):
            await loop.sock_connect(sock, addr)
            data = plistlib.dumps(dict(MessageType=command, ClientVersionString="PuriCamera",
                                       ProgName="PuriCamera", kLibUSBMuxVersion=3, **params))
            await loop.sock_sendall(sock, struct.pack("<4I", len(data)+16, 1, 8, 1) + data)
            size, version, kind, tag = struct.unpack("<4I", await read(16))
            if not 16 < size <= 1048576 or (version, kind, tag) != (1, 8, 1):
                raise OSError("不正なUSB応答")
            reply = plistlib.loads(bytes(await read(size-16)))
            if command == "Connect":
                if reply.get("Number") != 0:
                    raise ConnectionRefusedError("iPhoneアプリの待受を確認してください")
                return sock
            sock.close()
            return reply["DeviceList"]
    except BaseException:
        sock.close()
        raise


@dataclass(frozen=True)
class Endpoint:
    usb: bool
    address: str
    port: int
    source: str = ""

    async def connect(self, key=None):
        sock = None
        try:
            if self.usb:
                sock = await mux("Connect", DeviceID=int(self.address), PortNumber=socket.htons(self.port))
                args = dict(sock=sock)
            else:
                args = dict(host=self.address, port=self.port, local_addr=(self.source, 0))
            if key is not None:
                args.update(ssl=tls_context(key), server_hostname="")
            return await asyncio.wait_for(asyncio.open_connection(**args), 3)
        except BaseException:
            if sock:
                sock.close()
            raise


def source_for(addr):
    for adapter in ifaddr.get_adapters():
        for item in adapter.ips:
            if not item.is_IPv4 or item.ip.startswith("127.") or not item.network_prefix:
                continue
            net = ipaddress.ip_network((item.ip, item.network_prefix), strict=False)
            if ipaddress.ip_address(addr) in net:
                return item.ip
    return None


class Discovery:
    def __init__(self, route, key):
        self.route = route
        self.key = key
        self.port = 49723 if key is None else 49722
        self.lan = {}
        self.jobs = {}
        self.usb = []
        self.browser = self.zc = self.monitor = None

    async def __aenter__(self):
        if self.route != "usb":
            self.zc = AsyncZeroconf(ip_version=IPVersion.V4Only)
            self.browser = AsyncServiceBrowser(self.zc.zeroconf, SERVICE, handlers=[self.changed])
        if self.route != "lan":
            self.monitor = asyncio.create_task(self.poll())
        return self

    async def __aexit__(self, *exc):
        if self.browser:
            await self.browser.async_cancel()
        jobs = list(self.jobs.values()) + ([self.monitor] if self.monitor else [])
        for task in jobs:
            task.cancel()
        await asyncio.gather(*jobs, return_exceptions=True)
        if self.zc:
            await self.zc.async_close()

    async def poll(self):
        while True:
            try:
                devices = await mux("ListDevices")
                self.usb = [Endpoint(True, str(d["DeviceID"]), self.port) for d in devices
                            if d["Properties"].get("ConnectionType") == "USB"]
            except (OSError, KeyError, plistlib.InvalidFileException):
                self.usb = []
            await asyncio.sleep(.6)

    def changed(self, zeroconf, service_type, name, state_change):
        prefix = "PuriPair-" if self.key is None else "PuriPhone-"
        if not name.startswith(prefix):
            return
        self.lan.pop(name, None)
        if name in self.jobs:
            self.jobs.pop(name).cancel()
        if state_change != ServiceStateChange.Removed:
            self.jobs[name] = asyncio.create_task(self.resolve(name))

    async def resolve(self, name):
        info = AsyncServiceInfo(SERVICE, name)
        if not await info.async_request(self.zc.zeroconf, 3000) or info.port != self.port:
            return
        if self.key is not None:
            nonce = name.split(".")[0].removeprefix("PuriPhone-").encode()
            derived = hmac.digest(self.key, b"PuriCamera.discovery.v1", "sha256")
            expected = encode(hmac.digest(derived, nonce, "sha256")).encode()
            if not hmac.compare_digest(expected, info.properties.get(b"proof") or b""):
                return
        for addr in info.parsed_addresses(IPVersion.V4Only):
            if source := source_for(addr):
                self.lan[name] = Endpoint(False, addr, self.port, source)
                break

    def candidates(self):
        return self.usb + list(self.lan.values())
