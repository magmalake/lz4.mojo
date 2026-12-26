"""The LZ4 frame format: a header, blocks with their sizes, an end mark.

See https://github.com/lz4/lz4/blob/dev/doc/lz4_Frame_format.md. The writer
makes independent blocks with no block or content checksum. The reader takes
everything the format allows except dictionaries, and checks every checksum.
"""

from ._block import (
    SLACK,
    compress_bound,
    decode_block,
    encode_fast,
)
from ._hc import encode_hc
from ._mem import copy_exact, r32, r64
from ._xxh32 import xxh32

comptime MAGIC: UInt32 = 0x184D2204
comptime _SKIPPABLE: UInt32 = 0x184D2A50
"""The first of the 16 magic numbers of a frame that carries no data."""
comptime _STORED: UInt32 = 0x80000000
"""The bit of a block's size that says it isn't compressed."""


def _truncated() -> Error:
    return Error("lz4.decompress_frame failed: truncated input")


@always_inline
def _u32(data: Span[UInt8, _], at: Int) raises -> UInt32:
    if at + 4 > len(data):
        raise _truncated()
    return r32(data.unsafe_ptr(), at)


struct FrameHeader(ImplicitlyCopyable, Movable):
    """What a frame says about itself before its first block."""

    var size: Int
    """Bytes the header takes, magic number included."""
    var independent: Bool
    """Whether no block's matches reach into the blocks before it."""
    var block_checksum: Bool
    var content_checksum: Bool
    var content_size: Optional[UInt64]
    var max_block: Int

    def __init__(out self, data: Span[UInt8, _]) raises:
        """Parse and check the header at the start of `data`."""
        if len(data) < 7 or _u32(data, 0) != MAGIC:
            raise Error("lz4: not a valid LZ4 frame header")
        var flags = Int(data[4])
        var descriptor = Int(data[5])
        if flags >> 6 != 1:
            raise Error("lz4: unsupported LZ4 frame version")
        if flags & 0x02 != 0 or descriptor & 0x8F != 0:
            raise Error("lz4: not a valid LZ4 frame header: reserved bits set")
        var block_code = descriptor >> 4
        if block_code < 4:
            raise Error("lz4: not a valid LZ4 frame header: block size")
        self.independent = flags & 0x20 != 0
        self.block_checksum = flags & 0x10 != 0
        self.content_checksum = flags & 0x04 != 0
        self.max_block = 1 << (8 + 2 * block_code)
        var has_size = flags & 0x08 != 0
        var has_dictionary = flags & 0x01 != 0
        self.size = 7 + (8 if has_size else 0) + (4 if has_dictionary else 0)
        if len(data) < self.size:
            raise Error("lz4: not a valid LZ4 frame header: truncated")
        self.content_size = None
        if has_size:
            self.content_size = r64(data.unsafe_ptr(), 6)
        var sum = UInt8((xxh32(data[4 : self.size - 1]) >> 8) & 0xFF)
        if data[self.size - 1] != sum:
            raise Error("lz4: not a valid LZ4 frame header: checksum mismatch")
        if has_dictionary:
            raise Error("lz4: the frame needs a dictionary")


def decode_frame(data: Span[UInt8, _]) raises -> List[UInt8]:
    """Decode the one frame at the start of `data`."""
    if len(data) >= 8 and (_u32(data, 0) & 0xFFFFFFF0) == _SKIPPABLE:
        if Int(_u32(data, 4)) > len(data) - 8:
            raise _truncated()
        return List[UInt8]()
    var header = FrameHeader(data)
    var ip = header.size
    var known = Bool(header.content_size)
    var expected = 0
    if known:
        # A byte of LZ4 stands for at most 255 bytes of output, so a header
        # that claims more is corrupt. Check before allocating what it says.
        var claimed = header.content_size.value()
        if claimed > UInt64(len(data)) * 255:
            raise Error(
                "lz4.decompress_frame failed: the content size can't be right"
            )
        expected = Int(claimed)

    var out = List[UInt8]()
    if known:
        out.resize(unsafe_uninit_length=expected)
    var op = 0
    while True:
        var word = _u32(data, ip)
        ip += 4
        if word == 0:
            break
        var size = Int(word & ~_STORED)
        if size > header.max_block:
            raise Error("lz4.decompress_frame failed: block too large")
        if size > len(data) - ip:
            raise _truncated()
        var block = data[ip : ip + size]
        ip += size
        if header.block_checksum:
            if _u32(data, ip) != xxh32(block):
                raise Error("lz4.decompress_frame failed: block checksum")
            ip += 4
        if not known and len(out) < op + header.max_block:
            out.resize(unsafe_uninit_length=max(op + header.max_block, 2 * op))
        var limit = min(len(out), op + header.max_block)
        if word & _STORED != 0:
            if size > limit - op:
                raise Error("lz4.decompress_frame failed: content size")
            copy_exact(out.unsafe_ptr(), op, block.unsafe_ptr(), 0, size)
            op += size
        else:
            op = decode_block(
                block,
                Span(out)[:limit],
                op,
                op if header.independent else 0,
            )
    if known and op != expected:
        raise Error("lz4.decompress_frame failed: content size mismatch")
    out.resize(unsafe_uninit_length=op)
    if header.content_checksum:
        if _u32(data, ip) != xxh32(Span(out)):
            raise Error("lz4.decompress_frame failed: content checksum")
    return out^


def _put32(mut out: List[UInt8], v: UInt32):
    for k in range(4):
        out.append(UInt8((v >> UInt32(8 * k)) & 0xFF))


def encode_frame(
    data: Span[UInt8, _], level: Int, content_size: Bool
) raises -> List[UInt8]:
    """Compress `data` into one frame."""
    var n = len(data)
    # The smallest of the four block sizes that holds everything, or 4 MB.
    var block_code = 4
    while block_code < 7 and (1 << (8 + 2 * block_code)) < n:
        block_code += 1
    var max_block = 1 << (8 + 2 * block_code)

    var out = List[UInt8](
        capacity=19 + compress_bound(n) + 4 * (n // max_block + 2) + SLACK
    )
    _put32(out, MAGIC)
    # liblz4 takes a content size of 0 to mean "not given"; so do we.
    var with_size = content_size and n > 0
    out.append(UInt8(0x60 | (0x08 if with_size else 0)))
    out.append(UInt8(block_code << 4))
    if with_size:
        for k in range(8):
            out.append(UInt8((UInt64(n) >> UInt64(8 * k)) & 0xFF))
    out.append(UInt8((xxh32(Span(out)[4:]) >> 8) & 0xFF))

    var at = 0
    while at < n:
        var block = data[at : min(at + max_block, n)]
        var size = len(block)
        var mark = len(out)
        out.resize(
            unsafe_uninit_length=mark + 4 + compress_bound(size) + SLACK
        )
        var dst = out.unsafe_ptr().unsafe_offset(mark + 4)
        var written = (
            encode_hc(block, dst, level) if level
            >= 1 else encode_fast(block, dst, 1 - level)
        )
        var word = UInt32(written)
        if written >= size:
            copy_exact(dst, 0, block.unsafe_ptr(), 0, size)
            written = size
            word = UInt32(size) | _STORED
        for k in range(4):
            out[mark + k] = UInt8((word >> UInt32(8 * k)) & 0xFF)
        out.resize(unsafe_uninit_length=mark + 4 + written)
        at += size
    _put32(out, 0)
    return out^
