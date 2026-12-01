#!/usr/bin/env python3
"""Webcam companion for Noctalia's ui.pixelStream.

Reads a printer camera's MJPEG stream, decodes frames at preview size into shared
memfd RGBA buffers and serves them on a SOCK_SEQPACKET socket with Noctalia's
pixel-stream protocol v1. Frame data never touches disk or the plugin's Luau.

Decoders:
  turbojpeg (default when libturbojpeg is installed): Python parses the multipart
      stream and libturbojpeg decodes each JPEG straight at a reduced DCT scale
      (e.g. 1280x720 -> 640x360). Only frames that will be shown are decoded.
      About 20 MB of memory in total.
  ffmpeg (fallback): ffmpeg decodes and scales; heavier (~50 MB more).

Flip and rotation are applied by Noctalia when painting, not here.

  * one companion per camera, shared by every view (panel + desktop tile)
  * the camera is only read while a view is connected; the process exits after
    --idle-exit seconds without one
  * --status receives a JSON heartbeat: {state, width, height, error, fps, decoder, ts}

Standard library only (+ libturbojpeg or ffmpeg).
"""

import argparse
import array
import ctypes
import ctypes.util
import errno
import fcntl
import http.client
import json
import mmap
import os
import re
import selectors
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.parse

OUT_BUFFER = 1
OUT_FRAME = 2
MSG_HELLO = 1
MSG_REQUEST = 2
NBUF = 4            # one per client (max 2) + latest frame + the one being written
MAX_CLIENTS = 2
RESTART_BACKOFF = 3.0
HEARTBEAT = 2.0
MAX_JPEG = 8 * 1024 * 1024


# ---------------------------------------------------------------- shared memory

class Buffer:
    def __init__(self, idx, w, h):
        self.idx, self.w, self.h = idx, w, h
        self.size = w * h * 4
        self.fd = os.memfd_create(f"klipper-cam-{idx}", os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
        os.ftruncate(self.fd, self.size)
        fcntl.fcntl(self.fd, fcntl.F_ADD_SEALS, fcntl.F_SEAL_SHRINK)
        self.mm = mmap.mmap(self.fd, self.size)
        self.view = memoryview(self.mm)
        self.cbuf = (ctypes.c_ubyte * self.size).from_buffer(self.mm)

    def close(self):
        del self.cbuf
        self.view.release()
        self.mm.close()
        os.close(self.fd)


# ---------------------------------------------------------------- turbojpeg

class TurboJPEG:
    TJPF_RGBA = 7
    TJFLAG_FASTUPSAMPLE = 256
    TJFLAG_FASTDCT = 2048

    class ScalingFactor(ctypes.Structure):
        _fields_ = [("num", ctypes.c_int), ("denom", ctypes.c_int)]

    def __init__(self):
        name = ctypes.util.find_library("turbojpeg") or "libturbojpeg.so.0"
        lib = ctypes.CDLL(name)
        lib.tjInitDecompress.restype = ctypes.c_void_p
        lib.tjDestroy.argtypes = [ctypes.c_void_p]
        lib.tjDecompressHeader3.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_ulong,
                                            ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                                            ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int)]
        lib.tjDecompress2.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_ulong, ctypes.c_void_p,
                                      ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int]
        lib.tjGetScalingFactors.restype = ctypes.POINTER(self.ScalingFactor)
        lib.tjGetScalingFactors.argtypes = [ctypes.POINTER(ctypes.c_int)]
        lib.tjGetErrorStr2.restype = ctypes.c_char_p
        lib.tjGetErrorStr2.argtypes = [ctypes.c_void_p]
        self.lib = lib
        self.handle = lib.tjInitDecompress()
        if not self.handle:
            raise OSError("tjInitDecompress failed")
        n = ctypes.c_int()
        sf = lib.tjGetScalingFactors(ctypes.byref(n))
        self.factors = sorted(((sf[i].num, sf[i].denom) for i in range(n.value)), key=lambda f: f[0] / f[1])

    def header(self, data):
        w, h, ss, cs = ctypes.c_int(), ctypes.c_int(), ctypes.c_int(), ctypes.c_int()
        if self.lib.tjDecompressHeader3(self.handle, data, len(data), ctypes.byref(w), ctypes.byref(h), ctypes.byref(ss), ctypes.byref(cs)) != 0:
            return None
        return w.value, h.value

    def scaled_size(self, w, h, max_w):
        """Largest DCT scale (never above 1:1) whose width fits max_w."""
        best = None
        for num, denom in self.factors:
            if num > denom:
                continue
            sw, sh = (w * num + denom - 1) // denom, (h * num + denom - 1) // denom
            if sw <= max_w or best is None:
                best = (sw, sh)
        return best

    def decode_into(self, data, buf):
        rc = self.lib.tjDecompress2(self.handle, data, len(data), ctypes.addressof(buf.cbuf), buf.w, 0, buf.h,
                                    self.TJPF_RGBA, self.TJFLAG_FASTDCT | self.TJFLAG_FASTUPSAMPLE)
        return rc == 0

    def close(self):
        if self.handle:
            self.lib.tjDestroy(self.handle)
            self.handle = None


class MjpegReader(threading.Thread):
    """Reads a multipart MJPEG stream and keeps only the newest JPEG (older ones are dropped)."""

    def __init__(self, url, wake_fd):
        super().__init__(daemon=True)
        self.url = url
        self.wake_fd = wake_fd
        self.lock = threading.Lock()
        self.latest = None
        self.error = ""
        self.done = False
        self.stop_flag = False
        self.conn = None

    def take(self):
        with self.lock:
            data, self.latest = self.latest, None
            return data

    def _wake(self):
        try:
            os.write(self.wake_fd, b"x")
        except (BlockingIOError, OSError):
            pass

    def _put(self, jpeg):
        with self.lock:
            self.latest = jpeg
        self._wake()

    def stop(self):
        self.stop_flag = True
        conn = self.conn
        if conn:
            try:
                conn.sock and conn.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def run(self):
        try:
            self._run()
        except Exception as exc:  # network errors end the thread; the server restarts it
            if not self.stop_flag:
                self.error = str(exc)[:200] or exc.__class__.__name__
        finally:
            self.done = True
            if self.conn:
                self.conn.close()
            self._wake()

    def _run(self):
        u = urllib.parse.urlsplit(self.url)
        cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
        self.conn = cls(u.hostname, u.port, timeout=10)
        path = (u.path or "/") + ("?" + u.query if u.query else "")
        self.conn.request("GET", path, headers={"Accept": "multipart/x-mixed-replace, image/jpeg"})
        resp = self.conn.getresponse()
        if resp.status != 200:
            raise OSError(f"HTTP {resp.status} {resp.reason}")
        ctype = resp.getheader("Content-Type", "")
        if ctype.startswith("image/jpeg"):  # a single snapshot, not a stream
            raise OSError("camera returned a single image, not an MJPEG stream")
        buf = bytearray()
        while not self.stop_flag:
            chunk = resp.read1(65536)
            if not chunk:
                raise OSError("stream closed by camera")
            buf += chunk
            # Frames are found by JPEG markers, which works for every multipart flavour
            # (mjpg-streamer, ustreamer, crowsnest, camera-streamer) with or without Content-Length.
            while True:
                start = buf.find(b"\xff\xd8")
                if start < 0:
                    del buf[:-1]
                    break
                end = buf.find(b"\xff\xd9", start + 2)
                if end < 0:
                    if start:
                        del buf[:start]
                    if len(buf) > MAX_JPEG:
                        buf.clear()
                    break
                self._put(bytes(buf[start:end + 2]))
                del buf[:end + 2]


# ---------------------------------------------------------------- server

class Client:
    def __init__(self, sock):
        self.sock = sock
        self.hello = False
        self.pending = False
        self.has_buffers = False
        self.sent = None
        self.sent_seq = 0


class Server:
    def __init__(self, args):
        self.args = args
        self.sel = selectors.DefaultSelector()
        self.clients = {}
        self.buffers = []
        self.w = self.h = 0
        self.write_id = None
        self.latest = None
        self.latest_seq = 0
        self.last_publish = 0.0
        self.fps_count = 0
        self.fps_at = time.monotonic()
        self.fps = 0.0
        self.state = "idle"
        self.last_error = ""
        self.got_frame = False
        self.last_status = 0.0
        self.last_client_at = time.monotonic()
        self.next_start = 0.0

        # decoder
        self.decoder = args.decoder
        self.tj = None
        if self.decoder in ("auto", "turbojpeg"):
            try:
                self.tj = TurboJPEG()
                self.decoder = "turbojpeg"
            except OSError as exc:
                if self.decoder == "turbojpeg":
                    raise
                self.decoder = "ffmpeg"
        self.reader = None
        self.ffmpeg = None
        self.ff_off = 0
        self.stderr_buf = b""
        self.out_size = None
        self.wake_r, self.wake_w = os.pipe2(os.O_NONBLOCK | os.O_CLOEXEC)
        self.sel.register(self.wake_r, selectors.EVENT_READ, self.on_wake)

        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.listener.bind(args.socket)
        os.chmod(args.socket, 0o600)
        self.listener.listen(4)
        self.listener.setblocking(False)
        self.sel.register(self.listener, selectors.EVENT_READ, self.on_accept)
        self.write_status(force=True)

    # ------------------------------------------------------------ status

    def set_state(self, state):
        if state != self.state:
            self.state = state
            self.write_status(force=True)

    def write_status(self, force=False):
        now = time.monotonic()
        if not force and now - self.last_status < HEARTBEAT:
            return
        self.last_status = now
        if not self.args.status:
            return
        data = {"state": self.state, "width": self.w, "height": self.h, "error": self.last_error,
                "fps": round(self.fps, 1), "decoder": self.decoder, "ts": int(time.time()), "pid": os.getpid()}
        tmp = self.args.status + ".tmp"
        try:
            with open(tmp, "w") as f:
                json.dump(data, f)
            os.replace(tmp, self.args.status)
        except OSError:
            pass

    # ------------------------------------------------------------ buffers

    def ensure_buffers(self, w, h):
        if self.buffers and (w, h) == (self.w, self.h):
            return
        if self.buffers:
            # Size changed: views reconnect (Noctalia retries every second) and get new buffers.
            for c in list(self.clients.values()):
                self.drop(c, keep_source=True)
            for b in self.buffers:
                b.close()
        self.w, self.h = w, h
        self.buffers = [Buffer(i, w, h) for i in range(NBUF)]
        self.latest = None
        self.pick_write_buffer()
        for c in self.clients.values():
            self.send_buffers(c)

    def send_buffers(self, client):
        if not self.buffers or client.has_buffers or not client.hello:
            return
        try:
            for b in self.buffers:
                client.sock.sendmsg([struct.pack("<4I", OUT_BUFFER, b.idx, b.w, b.h)],
                                    [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [b.fd]))])
            client.has_buffers = True
        except OSError:
            self.drop(client)

    def pick_write_buffer(self):
        busy = {self.latest}
        busy.update(c.sent for c in self.clients.values())
        self.write_id = next((i for i in range(len(self.buffers)) if i not in busy), None)
        self.ff_off = 0

    def rate_ok(self):
        if self.args.fps <= 0:
            return True
        return time.monotonic() - self.last_publish >= 1.0 / self.args.fps - 0.004

    def publish(self):
        if not self.got_frame:
            self.got_frame = True
            self.last_error = ""
            self.set_state("streaming")
        self.last_publish = time.monotonic()
        self.latest = self.write_id
        self.latest_seq += 1
        self.fps_count += 1
        for c in list(self.clients.values()):
            if c.pending:
                self.send_frame(c)
        self.pick_write_buffer()

    # ------------------------------------------------------------ source control

    def start_source(self):
        if (self.reader or self.ffmpeg) or time.monotonic() < self.next_start:
            return
        self.got_frame = False
        self.set_state("connecting")
        if self.decoder == "turbojpeg":
            self.reader = MjpegReader(self.args.url, self.wake_w)
            self.reader.start()
        else:
            self.start_ffmpeg()

    def stop_source(self):
        if self.reader:
            self.reader.stop()
            self.reader = None
        self.stop_ffmpeg()

    def source_failed(self, message):
        if message and not self.got_frame:
            self.last_error = message
        self.stop_source()
        self.next_start = time.monotonic() + RESTART_BACKOFF
        self.set_state("error" if not self.got_frame else "connecting")

    # turbojpeg path ---------------------------------------------

    def on_wake(self, _):
        try:
            while os.read(self.wake_r, 4096):
                pass
        except BlockingIOError:
            pass
        r = self.reader
        if not r:
            return
        jpeg = r.take()
        if jpeg is not None and self.rate_ok():
            self.decode(jpeg)
        if r.done:
            self.reader = None
            self.source_failed(r.error or "stream ended")

    def decode(self, jpeg):
        size = self.tj.header(jpeg)
        if not size:
            return
        self.ensure_buffers(*self.tj.scaled_size(size[0], size[1], self.args.width))
        if self.write_id is None:
            self.pick_write_buffer()
            if self.write_id is None:
                return
        if self.tj.decode_into(jpeg, self.buffers[self.write_id]):
            self.publish()

    # ffmpeg path ------------------------------------------------

    OUTPUT_RE = re.compile(r"Stream #0:0.*rawvideo.*?(\d{2,5})x(\d{2,5})")

    def start_ffmpeg(self):
        a = self.args
        cmd = [a.ffmpeg, "-nostdin", "-hide_banner", "-nostats", "-loglevel", "info",
               "-probesize", "32768", "-analyzeduration", "0", "-fflags", "nobuffer", "-flags", "low_delay",
               "-threads", "1", "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "2",
               "-i", a.url, "-vf", f"scale='min({a.width},iw)':-2:flags=fast_bilinear,format=rgba",
               "-threads", "1", "-f", "rawvideo", "-pix_fmt", "rgba", "-"]
        try:
            self.ffmpeg = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        except OSError as exc:
            self.ffmpeg = None
            self.source_failed(f"cannot start ffmpeg: {exc}")
            return
        self.stderr_buf = b""
        self.out_size = None
        os.set_blocking(self.ffmpeg.stdout.fileno(), False)
        os.set_blocking(self.ffmpeg.stderr.fileno(), False)
        self.sel.register(self.ffmpeg.stderr, selectors.EVENT_READ, self.on_ffmpeg_stderr)

    def stop_ffmpeg(self):
        if not self.ffmpeg:
            return
        for f in (self.ffmpeg.stdout, self.ffmpeg.stderr):
            try:
                self.sel.unregister(f)
            except (KeyError, ValueError):
                pass
        self.ffmpeg.kill()
        self.ffmpeg.wait()
        self.ffmpeg.stdout.close()
        self.ffmpeg.stderr.close()
        self.ffmpeg = None

    def ffmpeg_died(self):
        tail = self.stderr_buf.decode("utf-8", "replace").strip().splitlines()
        self.source_failed(tail[-1][-200:] if tail else "ffmpeg exited")

    def on_ffmpeg_stderr(self, f):
        try:
            chunk = f.read(4096)
        except BlockingIOError:
            return
        if not chunk:
            self.ffmpeg_died()
            return
        self.stderr_buf = (self.stderr_buf + chunk)[-8192:]
        if self.out_size is None:
            m = self.OUTPUT_RE.search(self.stderr_buf.decode("utf-8", "replace"))
            if m:
                self.out_size = (int(m.group(1)), int(m.group(2)))
                self.ensure_buffers(*self.out_size)
                self.sel.register(self.ffmpeg.stdout, selectors.EVENT_READ, self.on_ffmpeg_frame)

    def on_ffmpeg_frame(self, f):
        if self.write_id is None:
            self.pick_write_buffer()
            if self.write_id is None:
                return
        buf = self.buffers[self.write_id]
        try:
            n = f.readinto(buf.view[self.ff_off:])
        except BlockingIOError:
            return
        if not n:
            self.ffmpeg_died()
            return
        self.ff_off += n
        if self.ff_off < buf.size:
            return
        self.ff_off = 0
        if self.rate_ok():  # a frame that comes too soon is simply overwritten
            self.publish()

    # ------------------------------------------------------------ clients

    def on_accept(self, _):
        try:
            sock, _ = self.listener.accept()
        except BlockingIOError:
            return
        _, uid, _ = struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))
        if uid != os.getuid() or len(self.clients) >= MAX_CLIENTS:
            sock.close()
            return
        sock.setblocking(False)
        client = Client(sock)
        self.clients[sock.fileno()] = client
        self.sel.register(sock, selectors.EVENT_READ, self.on_client)
        self.start_source()

    def drop(self, client, keep_source=False):
        try:
            self.sel.unregister(client.sock)
        except (KeyError, ValueError):
            pass
        self.clients.pop(client.sock.fileno(), None)
        client.sock.close()
        if not self.clients and not keep_source:
            self.last_client_at = time.monotonic()
            self.stop_source()
            self.set_state("idle")

    def on_client(self, sock):
        client = self.clients.get(sock.fileno())
        if not client:
            return
        try:
            data = sock.recv(64)
        except BlockingIOError:
            return
        except OSError:
            data = b""
        if len(data) < 8:
            self.drop(client)
            return
        kind, val = struct.unpack_from("<2I", data)
        if kind == MSG_HELLO and val == 1:
            client.hello = True
            self.send_buffers(client)  # buffers only after the shell's HELLO
        elif kind == MSG_REQUEST and client.hello:
            client.pending = True
            client.sent = None  # the shell released the previous frame's buffer
            if self.latest is not None and client.has_buffers and self.latest_seq != client.sent_seq:
                self.send_frame(client)
        else:
            self.drop(client)

    def send_frame(self, client):
        if not client.has_buffers or self.latest is None:
            return
        try:
            client.sock.send(struct.pack("<2I", OUT_FRAME, self.latest))
        except OSError:
            self.drop(client)
            return
        client.pending = False
        client.sent = self.latest
        client.sent_seq = self.latest_seq

    # ------------------------------------------------------------ loop

    def run(self):
        while True:
            for key, _ in self.sel.select(1.0):
                key.data(key.fileobj)
            now = time.monotonic()
            if now - self.fps_at >= 2.0:
                self.fps = self.fps_count / (now - self.fps_at)
                self.fps_count, self.fps_at = 0, now
            if self.clients and not (self.reader or self.ffmpeg):
                self.start_source()
            if not self.clients and now - self.last_client_at > self.args.idle_exit:
                break
            self.write_status()

    def close(self):
        self.stop_source()
        for c in list(self.clients.values()):
            self.drop(c)
        self.listener.close()
        for path in (self.args.socket, self.args.status):
            if path:
                try:
                    os.unlink(path)
                except OSError:
                    pass
        for b in self.buffers:
            b.close()
        if self.tj:
            self.tj.close()


def socket_alive(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    s.settimeout(0.5)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        s.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", required=True)
    ap.add_argument("--status", default="")
    ap.add_argument("--url", required=True)
    ap.add_argument("--width", type=int, default=640, help="maximum output width (never upscaled)")
    ap.add_argument("--fps", type=int, default=30, help="frame-rate cap, 0 = camera rate")
    ap.add_argument("--decoder", choices=["auto", "turbojpeg", "ffmpeg"], default="auto")
    ap.add_argument("--idle-exit", type=float, default=20.0)
    ap.add_argument("--ffmpeg", default="ffmpeg")
    args = ap.parse_args()

    if os.path.exists(args.socket):
        if socket_alive(args.socket):
            return  # another companion already serves this camera
        os.unlink(args.socket)

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        server = Server(args)
    except OSError as exc:
        if exc.errno == errno.EADDRINUSE:
            return
        raise
    try:
        server.run()
    finally:
        server.close()


if __name__ == "__main__":
    main()
