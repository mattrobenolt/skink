#!/usr/bin/env python3
"""Run the real Skink viewer over the Mermaid acceptance fixture.

The kitty mode captures the image bytes Skink actually transmits through the
kitty graphics protocol and writes each diagram to PNG for visual inspection.
The half mode verifies the half-block fallback emits painted cells without
kitty transmissions. Both modes check that malformed Mermaid source stays
readable in the viewer, and --plain must show every source fence.
"""

import argparse
import base64
import binascii
import fcntl
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import zlib

FENCE_RE = re.compile(r"^```mermaid\n(.*?)\n```$", re.M | re.S)
ANSI_RE = re.compile(
    r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)"
    r"|_[^\x1b]*\x1b\\|P[^\x1b]*\x1b\\|[()][0-9A-Za-z])"
)
KITTY_RE = re.compile(rb"\x1b_G([^;\x1b]*);([^\x1b]*)\x1b\\")


class Child:
    def __init__(self, bin_path, args, cols, rows, kitty, theme="dark"):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.environ["TERM"] = "xterm-256color"
            os.environ["COLORTERM"] = "truecolor"
            os.environ["TERM_PROGRAM"] = "ghostty" if kitty else "xterm"
            os.execv(bin_path, [bin_path] + args)
        fcntl.ioctl(
            self.fd,
            termios.TIOCSWINSZ,
            struct.pack("HHHH", rows, cols, cols * 8, rows * 16),
        )
        self.buf = bytearray()
        self.seen = set()
        self.kitty = kitty
        self.theme = theme
        self.painted = 0

    def send(self, data):
        os.write(self.fd, data.encode())

    def pump(self, duration=0.4, until=None):
        end = time.time() + duration
        while time.time() < end:
            readable, _, _ = select.select([self.fd], [], [], 0.02)
            if not readable:
                if until and until(bytes(self.buf)):
                    return True
                continue
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                break
            if not data:
                break
            self.buf.extend(data)
            if self.answer_queries():
                continue
            if until and until(bytes(self.buf)):
                return True
        return bool(until and until(bytes(self.buf)))

    def answer_queries(self):
        text = self.buf.decode("latin1", "ignore")
        changed = False
        if self.kitty and "a=q" in text and "kittyq" not in self.seen:
            self.seen.add("kittyq")
            self.send("\x1b_Gi=4294967295;OK\x1b\\")
            changed = True
        if "\x1b]10;?" in text and "10" not in self.seen:
            self.seen.add("10")
            fg = "1d1d/1f1f/2121" if self.theme == "light" else "c5c5/c8c8/c6c6"
            self.send(f"\x1b]10;rgb:{fg}\x1b\\")
            changed = True
        if "\x1b]11;?" in text and "11" not in self.seen:
            self.seen.add("11")
            bg = "f8f8/f8f8/f8f8" if self.theme == "light" else "1d1d/1f1f/2121"
            self.send(f"\x1b]11;rgb:{bg}\x1b\\")
            changed = True
        for i in range(16):
            query = f"\x1b]4;{i};?\x1b\\"
            key = f"4;{i}"
            if query in text and key not in self.seen:
                self.seen.add(key)
                self.send(f"\x1b]4;{i};rgb:8080/8080/8080\x1b\\")
                changed = True
        if "\x1b[>0q" in text and "xt" not in self.seen:
            self.seen.add("xt")
            self.send("\x1bP>|ghostty 1.4.0\x1b\\")
            changed = True
        if "\x1b[6n" in text and "cpr" not in self.seen:
            self.seen.add("cpr")
            self.send("\x1b[1;1R")
            changed = True
        if "\x1b[?996n" in text and "cscheme" not in self.seen:
            self.seen.add("cscheme")
            self.send("\x1b[?997;1n")
            changed = True
        if "\x1b[?2027$p" in text and "2027" not in self.seen:
            self.seen.add("2027")
            self.send("\x1b[?2027;1$y")
            changed = True
        if "\x1b[?1016$p" in text and "1016" not in self.seen:
            self.seen.add("1016")
            self.send("\x1b[?1016;0$y")
            changed = True
        if "\x1b[?2031$p" in text and "2031" not in self.seen:
            self.seen.add("2031")
            self.send("\x1b[?2031;0$y")
            changed = True
        if "\x1b[c" in text and "da" not in self.seen:
            self.seen.add("da")
            self.send("\x1b[?62;22c")
            changed = True
        if "\x1b[?u" in text and "kbd" not in self.seen:
            self.seen.add("kbd")
            self.send("\x1b[?0u")
            changed = True
        return changed

    def wait_painted(self, timeout=3.0):
        end = time.time() + timeout
        while time.time() < end:
            self.pump(0.05, until=lambda b: b"\x1b[?2026l" in b)
            if b"\x1b[?2026l" in self.buf:
                self.painted += 1
                return True
        return False

    def close(self):
        try:
            os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            os.waitpid(self.pid, 0)
        except ChildProcessError:
            pass
        try:
            os.close(self.fd)
        except OSError:
            pass


def collect_images(data):
    pending = {}
    images = {}
    active_id = None
    for match in KITTY_RE.finditer(data):
        raw_params = match.group(1).decode("ascii", "ignore")
        payload = match.group(2)
        params = {}
        for item in raw_params.split(","):
            if "=" in item:
                key, value = item.split("=", 1)
                params[key] = value
        if "a" in params:
            if params["a"] not in ("t", "T"):
                continue
            image_id = params.get("i")
            if image_id is None:
                continue
            if image_id.isdigit() and int(image_id) >= 0xFFFFFFF0:
                active_id = None
                continue
            active_id = image_id
        elif "i" in params and any(k in params for k in ("f", "s", "v", "m")):
            image_id = params["i"]
            if image_id.isdigit() and int(image_id) >= 0xFFFFFFF0:
                active_id = None
                continue
            active_id = image_id
        elif active_id is not None:
            image_id = active_id
        else:
            continue
        slot = pending.setdefault(image_id, {"params": {}, "chunks": []})
        for key, value in params.items():
            if key not in ("m", "a", "i"):
                slot["params"][key] = value
        slot["chunks"].append(payload)
        if params.get("m", "0") == "0":
            chunks = b"".join(slot["chunks"])
            pending.pop(image_id)
            active_id = None
            try:
                raw = base64.b64decode(chunks)
            except binascii.Error:
                continue
            p = slot["params"]
            if p.get("o") == "z":
                raw = zlib.decompress(raw)
            fmt = int(p.get("f", "24"))
            width = int(p.get("s", "0"))
            height = int(p.get("v", "0"))
            if width <= 0 or height <= 0:
                continue
            images[image_id] = {
                "width": width,
                "height": height,
                "format": fmt,
                "bytes": raw,
            }
    return images


def png_chunk(tag, data):
    return (
        struct.pack(">I", len(data))
        + tag
        + data
        + struct.pack(">I", binascii.crc32(tag + data) & 0xFFFFFFFF)
    )


def write_png(path, width, height, fmt, raw):
    if fmt == 24:
        rows = [
            b"\x00" + raw[y * width * 3 : (y + 1) * width * 3]
            for y in range(height)
        ]
        color_type = 2
    elif fmt == 32:
        rows = [
            b"\x00" + raw[y * width * 4 : (y + 1) * width * 4]
            for y in range(height)
        ]
        color_type = 6
    else:
        raise ValueError(f"unsupported kitty pixel format {fmt}")
    with open(path, "wb") as out:
        out.write(b"\x89PNG\r\n\x1a\n")
        out.write(
            png_chunk(
                b"IHDR",
                struct.pack(">IIBBBBB", width, height, 8, color_type, 0, 0, 0),
            )
        )
        out.write(png_chunk(b"IDAT", zlib.compress(b"".join(rows), 6)))
        out.write(png_chunk(b"IEND", b""))


def strip_ansi(data):
    return ANSI_RE.sub("", data.decode("utf-8", "replace"))


def extract_fences(path):
    text = open(path, encoding="utf-8").read()
    return [match.group(1) for match in FENCE_RE.finditer(text)]


def run_viewer(bin_path, source, cols, rows, kitty, theme="dark"):
    with tempfile.TemporaryDirectory(prefix="skink-mermaid-") as tmp:
        doc_path = os.path.join(tmp, "diagram.md")
        with open(doc_path, "w", encoding="utf-8") as out:
            out.write("# Diagram\n\n```mermaid\n")
            out.write(source)
            out.write("\n```\n")
        child = Child(bin_path, [doc_path], cols, rows, kitty, theme)
        try:
            if not child.wait_painted():
                raise AssertionError("viewer did not paint a frame")
            child.pump(0.35)
            return bytes(child.buf)
        finally:
            child.close()


def check_plain(bin_path, fixture, fences):
    result = subprocess.run(
        [bin_path, "--plain", fixture],
        check=True,
        capture_output=True,
        text=True,
    )
    for source in fences:
        for line in source.splitlines():
            line = line.strip()
            if not line or line == "---":
                continue
            if line not in result.stdout:
                raise AssertionError(f"plain output missed {line!r}")
    print(f"plain fallback: ok ({len(fences)} fences)")


def run_kitty(bin_path, fixture, out_dir, cols, rows, theme="dark"):
    fences = extract_fences(fixture)
    if not fences:
        raise AssertionError("fixture has no mermaid fences")
    os.makedirs(out_dir, exist_ok=True)
    valid = 0
    fallback = 0
    for index, source in enumerate(fences, 1):
        is_fallback = "this is not a diagram" in source
        data = run_viewer(bin_path, source, cols, rows, kitty=True, theme=theme)
        images = collect_images(data)
        if is_fallback:
            if images:
                raise AssertionError("invalid mermaid fence produced an image")
            if "this is not a diagram" not in strip_ansi(data):
                raise AssertionError("invalid mermaid fence is not readable")
            fallback += 1
            print(f"{index:02d} fallback: ok")
            continue
        if not images:
            raise AssertionError(f"diagram {index} produced no kitty image")
        image_id, image = max(
            images.items(), key=lambda pair: len(pair[1]["bytes"])
        )
        first_word = source.strip().splitlines()[0].split()[0].strip(":")
        name = f"{index:02d}-{first_word}-{cols}x{rows}.png"
        path = os.path.join(out_dir, name)
        write_png(
            path,
            image["width"],
            image["height"],
            image["format"],
            image["bytes"],
        )
        valid += 1
        print(
            f"{index:02d} {first_word}: {image['width']}x{image['height']} -> {path}"
        )
    print(f"kitty viewer: {valid} diagrams, {fallback} fallback")


def run_half(bin_path, fixture):
    fences = extract_fences(fixture)
    checked = 0
    for index, source in enumerate(fences, 1):
        if "this is not a diagram" in source:
            continue
        data = run_viewer(bin_path, source, 100, 40, kitty=False)
        if collect_images(data):
            raise AssertionError("half-block mode transmitted a kitty image")
        if "▀".encode() not in data:
            raise AssertionError(f"diagram {index} drew no half-block cells")
        checked += 1
    print(f"half-block viewer: {checked} diagrams")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", default="zig-out/bin/skink")
    parser.add_argument("--fixture", default="examples/mermaid-acceptance.md")
    parser.add_argument(
        "--out",
        default="/tmp/skink-mermaid-acceptance",
        help="directory for kitty PNG captures",
    )
    parser.add_argument("--cols", type=int, default=140)
    parser.add_argument("--rows", type=int, default=70)
    parser.add_argument("--mode", choices=("kitty", "half", "plain", "all"), default="kitty")
    parser.add_argument("--theme", choices=("dark", "light"), default="dark")
    args = parser.parse_args()

    if args.mode in ("plain", "all"):
        check_plain(args.bin, args.fixture, extract_fences(args.fixture))
    if args.mode in ("kitty", "all"):
        run_kitty(args.bin, args.fixture, args.out, args.cols, args.rows, args.theme)
    if args.mode in ("half", "all"):
        run_half(args.bin, args.fixture)


if __name__ == "__main__":
    main()
