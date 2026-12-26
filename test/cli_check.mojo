"""Driver for test/cli_test.sh, which checks lz4.mojo against the `lz4`
command-line tool (the reference implementation) in both directions.

    cli-check gen DIR          inputs in DIR/raw, our frames of them in
                               DIR/ours, and DIR/ours.txt listing
                               "frame raw" pairs
    cli-check check LIST       every "frame raw" pair of LIST decodes to raw
    cli-check blocks RAW...    raw blocks of each file round-trip at every
                               level, into a buffer of the exact size with
                               guard bytes on both sides
    cli-check corrupt FRAME... every cut of each frame raises, and a frame
                               with a flipped bit raises or decodes to the
                               same bytes
    cli-check fuzz RAW...      damaged raw blocks raise or decode, and never
                               write outside the output

It exits non-zero on the first mismatch, naming it.
"""

from std.os import makedirs
from std.sys import argv
from lz4 import (
    compress_block,
    compress_block_hc,
    compress_frame,
    decompress_block_into,
    decompress_frame,
    frame_content_size,
)

comptime GUARD = 64
comptime GUARD_BYTE: UInt8 = 0xA5


def _load(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _save(path: String, data: Span[UInt8, _]) raises:
    with open(path, "w") as f:
        f.write_bytes(data)


def _same(a: Span[UInt8, _], b: Span[UInt8, _]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct _Lcg(Movable):
    var s: UInt64

    def __init__(out self, seed: UInt64):
        self.s = seed

    def next(mut self, below: Int) -> Int:
        self.s = self.s * 6364136223846793005 + 1442695040888963407
        return Int(self.s >> 33) % below


# ── inputs ───────────────────────────────────────────────────────────────────


def _words(n: Int, seed: UInt64) -> List[UInt8]:
    """Text-like: words from a small vocabulary, with a few numbers."""
    var rng = _Lcg(seed)
    var vocabulary = List[List[UInt8]]()
    for _ in range(400):
        var word = List[UInt8]()
        for _ in range(2 + rng.next(9)):
            word.append(UInt8(97 + rng.next(26)))
        vocabulary.append(word^)
    var out = List[UInt8](capacity=n + 16)
    while len(out) < n:
        if rng.next(12) == 0:
            for _ in range(1 + rng.next(6)):
                out.append(UInt8(48 + rng.next(10)))
        else:
            # The product favours the first words, as real text does.
            var k = rng.next(400) * rng.next(400) // 400
            out.extend(Span(vocabulary[k]))
        out.append(32)
    out.resize(n, 0)
    return out^


def _noise(n: Int, seed: UInt64) -> List[UInt8]:
    var rng = _Lcg(seed)
    var out = List[UInt8](capacity=n)
    for _ in range(n):
        out.append(UInt8(rng.next(256)))
    return out^


def _periods(n: Int, seed: UInt64) -> List[UInt8]:
    """Runs of every period from 1 to 40, so every overlapping copy, at
    lengths either side of each vector width, with noise between."""
    var rng = _Lcg(seed)
    var out = List[UInt8](capacity=n + 700)
    while len(out) < n:
        var period = 1 + rng.next(40)
        for _ in range(period):
            out.append(UInt8(rng.next(256)))
        for _ in range(rng.next(600)):
            out.append(out[len(out) - period])
        for _ in range(rng.next(40)):
            out.append(UInt8(rng.next(256)))
    out.resize(n, 0)
    return out^


def _far(n: Int, seed: UInt64) -> List[UInt8]:
    """Repeats about 65535 bytes back, on both sides of the offset limit."""
    var rng = _Lcg(seed)
    var out = _noise(min(n, 66000), seed + 1)
    while len(out) < n:
        var back = 65500 + rng.next(80)
        for _ in range(5 + rng.next(300)):
            out.append(out[len(out) - back])
    out.resize(n, 0)
    return out^


def _gen(dir: String) raises:
    makedirs(dir + "/raw", exist_ok=True)
    makedirs(dir + "/ours", exist_ok=True)
    var names = List[String]()
    var inputs = List[List[UInt8]]()
    for n in [0, 1, 4, 5, 11, 12, 13, 14, 20, 64, 255, 270, 300, 4096]:
        names.append(String("words-", n))
        inputs.append(_words(n, 7))
        names.append(String("zeros-", n))
        inputs.append(List[UInt8](length=n, fill=0))
    for n in [65535, 65536, 65537, 262144, 1048577, 5000000]:
        names.append(String("words-", n))
        inputs.append(_words(n, UInt64(n)))
        names.append(String("periods-", n))
        inputs.append(_periods(n, UInt64(n)))
    names.append("noise-300000")
    inputs.append(_noise(300000, 3))
    names.append("far-1000000")
    inputs.append(_far(1000000, 4))
    names.append("zeros-9000000")
    inputs.append(List[UInt8](length=9000000, fill=0))
    var listing = String("")
    for i in range(len(names)):
        var raw = dir + "/raw/" + names[i] + ".raw"
        _save(raw, inputs[i])
        var top = 12 if len(inputs[i]) < 1100000 else 10
        for level in range(-3, top + 1):
            var sized = level % 2 == 0
            var frame = compress_frame(inputs[i], level, content_size=sized)
            var path = String(dir, "/ours/", names[i], ".", level, ".lz4")
            _save(path, frame)
            listing += path + " " + raw + "\n"
    _save(dir + "/ours.txt", listing.as_bytes())


# ── checks ───────────────────────────────────────────────────────────────────


def _check(list_path: String) raises:
    var n = 0
    var text = String(from_utf8_lossy=_load(list_path))
    for line in text.splitlines():
        var parts = line.split(" ")
        var frame = _load(String(parts[0]))
        var raw = _load(String(parts[1]))
        if not _same(decompress_frame(frame), raw):
            raise Error("differs: ", parts[0])
        var size = frame_content_size(frame)
        if size and size.value() != len(raw):
            raise Error("wrong content size: ", parts[0])
        n += 1
    print("cli-check:", n, "frames decoded")


def _guarded(
    block: Span[UInt8, _], size: Int, mut out: List[UInt8]
) raises -> Int:
    """Decode into `out`, `size` bytes between two guards, and check them.
    Returns the bytes written, or -1 if the block was refused."""
    out.clear()
    out.resize(size + 2 * GUARD, GUARD_BYTE)
    var written: Int
    try:
        written = decompress_block_into(
            block, Span(out)[GUARD : GUARD + size]
        )
    except:
        written = -1
    for k in range(GUARD):
        if out[k] != GUARD_BYTE or out[GUARD + size + k] != GUARD_BYTE:
            raise Error("wrote outside the output")
    if written > size:
        raise Error("claims more than the output holds")
    return written


def _blocks(path: String) raises:
    var raw = _load(path)
    var out = List[UInt8]()
    for level in range(0, 14):
        var block: List[UInt8]
        if level == 0:
            block = compress_block(raw)
        elif level == 13:
            block = compress_block(raw, acceleration=50)
        else:
            block = compress_block_hc(raw, level)
        var written = _guarded(block, len(raw), out)
        if written != len(raw) or not _same(
            Span(out)[GUARD : GUARD + len(raw)], raw
        ):
            raise Error("block round trip differs: ", path, " level ", level)
        if len(raw) > 0:
            # One byte short must be refused, not overrun.
            if _guarded(block, len(raw) - 1, out) != -1:
                raise Error("fits in too small an output: ", path)


def _corrupt(path: String) raises:
    var frame = _load(path)
    var raw = decompress_frame(frame)
    for cut in range(len(frame)):
        var refused = False
        try:
            _ = decompress_frame(Span(frame)[:cut])
        except:
            refused = True
        if not refused:
            raise Error("cut at ", cut, " decodes: ", path)
    for i in range(len(frame)):
        for bit in range(8):
            frame[i] ^= UInt8(1 << bit)
            try:
                if not _same(decompress_frame(frame), raw):
                    raise Error("flip")
            except e:
                if String(e) == "flip":
                    raise Error("byte ", i, " bit ", bit, " undetected: ", path)
            frame[i] ^= UInt8(1 << bit)


def _fuzz(path: String) raises:
    var raw = _load(path)
    var rng = _Lcg(UInt64(len(raw)))
    var out = List[UInt8]()
    var refused = 0
    var rounds = 20000
    for r in range(rounds):
        var at = rng.next(max(1, len(raw) - 600))
        var piece = Span(raw)[at : min(len(raw), at + 1 + rng.next(600))]
        var block = compress_block(piece)
        for _ in range(1 + rng.next(4)):
            var i = rng.next(len(block))
            match rng.next(3):
                case 0:
                    block[i] = UInt8(rng.next(256))
                case 1:
                    block[i] = 255
                case _:
                    block[i] ^= UInt8(1 << rng.next(8))
        if r % 3 == 0:
            block.resize(rng.next(len(block)) + 1, 0)
        # An exactly sized heap copy, so that a sanitizer sees any overread.
        var tight = List[UInt8](capacity=len(block))
        tight.extend(Span(block))
        if _guarded(tight, len(piece), out) < 0:
            refused += 1
    print("cli-check:", rounds, "damaged blocks,", refused, "refused:", path)


def main() raises:
    var args = argv()
    var mode = String(args[1])
    if mode == "gen":
        _gen(String(args[2]))
    elif mode == "check":
        _check(String(args[2]))
    else:
        for i in range(2, len(args)):
            var path = String(args[i])
            if mode == "blocks":
                _blocks(path)
            elif mode == "corrupt":
                _corrupt(path)
            elif mode == "fuzz":
                _fuzz(path)
            else:
                raise Error("unknown mode ", mode)
