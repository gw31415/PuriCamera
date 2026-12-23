"""Windows receiver. Run with Python 3.13 or newer."""
import argparse
import asyncio
import multiprocessing as mp
import sys
import time
from queue import Empty, Full

from discovery import Discovery
from receiver import Receiver
from wire import enroll, key_path, load_key, save_key


def camera(frames, ready, stopped):
    import numpy as np
    import pyvirtualcam
    black = np.zeros((720, 1280, 3), dtype=np.uint8)
    with pyvirtualcam.Camera(width=1280, height=720, fps=30, backend="obs") as cam:
        ready.set()
        stamp, image = 0, black
        while not stopped.is_set() and mp.parent_process().is_alive():
            try:
                stamp, image = frames.get_nowait()
            except Empty:
                pass
            cam.send(image if time.monotonic() - stamp < 3 else black)
            cam.sleep_until_next_frame()
        cam.send(black)


async def confirm(digits):
    print(f"iPhoneの番号と照合してください  {digits}", flush=True)
    import msvcrt
    print("一致する場合のみ同じ6桁を入力して Enter。中止は Esc > ", end="", flush=True)
    value = ""
    while True:
        if not msvcrt.kbhit():
            await asyncio.sleep(.05)
            continue
        char = msvcrt.getwch()
        if char in ("\r", "\x1b"):
            print()
            return char == "\r" and value == digits
        if char == "\b" and value:
            value = value[:-1]
            print("\b \b", end="", flush=True)
        elif char in "0123456789" and len(value) < 6:
            value += char
            print("*", end="", flush=True)


async def register(route):
    print("iPhoneで配信先を Windows にしてペアリングを開始してください")
    async with Discovery(route, None) as discovery:
        await asyncio.sleep(1.5)
        async with asyncio.timeout(90):
            while not discovery.candidates():
                await asyncio.sleep(.25)
            options = discovery.usb or list(discovery.lan.values())
            if len(options) != 1:
                raise ValueError("登録するiPhoneだけを接続するか、他の端末の登録画面を閉じてください")
            ep = options[0]
            print("USBで登録" if ep.usb else "LANで登録")
            while True:
                try:
                    reader, writer = await ep.connect()
                    break
                except ConnectionRefusedError:
                    await asyncio.sleep(.5)
            try:
                key = await enroll(reader, writer, confirm)
                save_key(key)
                print("登録完了。配信は run で開始できます")
            finally:
                writer.close()


async def run(route):
    key = load_key()
    frames = mp.Queue(maxsize=2)
    frames.cancel_join_thread()
    ready, stopped = mp.Event(), mp.Event()
    process = mp.Process(target=camera, args=(frames, ready, stopped))
    process.start()

    def publish(image):
        try:
            frames.put_nowait((time.monotonic(), image))
        except Full:
            return False
        return True

    try:
        async with asyncio.timeout(12):
            while not ready.is_set() and process.is_alive():
                await asyncio.sleep(.1)
        if not ready.is_set():
            raise RuntimeError("OBS Virtual Camera のインストールと使用状態を確認してください")
        print("iPhoneを探索中。終了は Ctrl+C")
        async with Discovery(route, key) as discovery:
            task = asyncio.create_task(Receiver(discovery, publish).run())
            try:
                while process.is_alive() and not task.done():
                    await asyncio.sleep(.25)
                if task.done():
                    await task
                raise RuntimeError("仮想カメラが終了しました")
            finally:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)
    finally:
        stopped.set()
        process.join(2)
        if process.is_alive():
            process.terminate()
            process.join()
        frames.close()


if __name__ == "__main__":
    mp.freeze_support()
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["pair", "run", "forget"])
    parser.add_argument("--route", choices=["auto", "usb", "lan"], default="auto")
    args = parser.parse_args()
    try:
        if args.command == "forget":
            key_path().unlink(missing_ok=True)
        elif args.command == "pair":
            asyncio.run(register(args.route))
        else:
            asyncio.run(run(args.route))
    except KeyboardInterrupt:
        pass
    except FileNotFoundError:
        sys.exit("先に pair で登録してください")
    except TimeoutError:
        sys.exit("タイムアウト。iPhoneの登録状態と接続を確認してください")
    except Exception as error:
        sys.exit(str(error) or type(error).__name__)
