"""PuriCamera Windows v1. The wire format is shared with Shared/Link.swift."""
import asyncio
import base64
import hashlib
import hmac
import json
import os
import ssl
import struct
import uuid
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.kdf.hkdf import HKDF


def new_id():
    return str(uuid.uuid4()).upper()


def encode(data):
    return base64.b64encode(data).decode("ascii")


def decode(value):
    return base64.b64decode(value, validate=True)


def packet(kind, **fields):
    return dict(dict(kind=kind, id=new_id(), mode=dict(phone=True, usb=False),
                     hash="", seq=0, values=[], heat=0), **fields)


async def send(writer, kind, **fields):
    data = json.dumps(packet(kind, **fields), separators=(",", ":")).encode()
    writer.write(struct.pack(">I", len(data)) + data)
    await writer.drain()


async def receive(reader):
    size, = struct.unpack(">I", await reader.readexactly(4))
    if not 0 < size <= 4194304:
        raise ValueError("不正なパケット長")
    value = json.loads(await reader.readexactly(size))
    if not isinstance(value, dict) or not isinstance(value.get("kind"), str):
        raise ValueError("不正なパケット")
    return value


def tls_context(key):
    if len(key) != 16:
        raise ValueError("登録鍵を読み込めません")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # Authentication uses the enrolled PSK exclusively.
    ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_ciphers("PSK-AES128-GCM-SHA256")
    ctx.set_psk_client_callback(lambda hint: ("PuriCamera1", key))
    return ctx


async def enroll(reader, writer, confirm):
    private = X25519PrivateKey.generate()
    public = private.public_key().public_bytes_raw()
    await send(writer, "commitKey", videoVersion=1, image=encode(hashlib.sha256(public).digest()))

    async def expect(kind):
        msg = await receive(reader)
        if msg["kind"] != kind or (kind == "commitKey" and msg.get("videoVersion") != 1):
            raise ValueError("iPhoneを更新し、配信先にWindowsを選んでください")
        data = decode(msg["image"])
        if len(data) != 32:
            raise ValueError("ペアリング情報が不正です")
        return data

    commitment = await expect("commitKey")
    await send(writer, "reveal", image=encode(public))
    remote = await expect("reveal")
    if public == remote or not hmac.compare_digest(commitment, hashlib.sha256(remote).digest()):
        raise ValueError("相手の確認に失敗しました")
    shared = private.exchange(X25519PublicKey.from_public_bytes(remote))

    def derive(label, length):
        return HKDF(hashes.SHA256(), length, remote + public,
                    b"PuriCamera.v2.windows." + label).derive(shared)

    key = derive(b"transport", 16)
    digits = int.from_bytes(derive(b"comparison", 4), "big") % 1000000
    if not await confirm(f"{digits:06d}"):
        raise ValueError("登録を中止しました")
    await send(writer, "approve", image=encode(hmac.digest(key, b"Mac confirmed", "sha256")))
    if not hmac.compare_digest(await expect("approve"), hmac.digest(key, b"iPhone confirmed", "sha256")):
        raise ValueError("承認の確認に失敗しました")
    return key


def key_path():
    return Path(os.environ["LOCALAPPDATA"]) / "PuriCamera" / "phone.dpapi"


def save_key(key):
    import win32crypt
    path = key_path()
    path.parent.mkdir(exist_ok=True, parents=True)
    temporary = path.with_suffix(".tmp")
    temporary.write_bytes(win32crypt.CryptProtectData(key, "PuriCamera", None, None, None, 1))
    temporary.replace(path)


def load_key():
    import win32crypt
    return win32crypt.CryptUnprotectData(key_path().read_bytes(), None, None, None, 1)[1]
