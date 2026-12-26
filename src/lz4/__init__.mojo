"""`lz4` — LZ4 in pure Mojo: the block format and the frame format, both ways.

- **Block format** (`LZ4_RAW` in Parquet): a bare compressed blob with no
  size prefix — the uncompressed length must be supplied out of band (that's
  exactly what a Parquet page header carries). Legacy Parquet's `LZ4`
  compression carries the same blocks but wrapped in a Hadoop framing of
  `[BE u32 uncompressed_len][BE u32 compressed_len]` pairs.
- **Frame format** (`LZ4F`): a self-describing container with a magic
  number, optional content-size field, and (optionally) checksums. This is
  the *only* LZ4 Apache Iceberg allows in Puffin files, which is why
  `compress_frame` sets the content-size field by default.

No C library and no foreign calls. The decoders take untrusted input: a
corrupt or truncated one raises, and never reads or writes out of bounds.
"""

from ._block import (
    MAX_INPUT,
    SLACK,
    compress_bound,
    decode_block,
    encode_fast,
)
from ._frame import FrameHeader, MAGIC, decode_frame, encode_frame
from ._hc import encode_hc
from ._mem import r32


# ===----------------------------------------------------------------------===#
# Block format (LZ4_RAW) — no size carried in the stream.
# ===----------------------------------------------------------------------===#


def _output_for(data: Span[UInt8, _]) raises -> List[UInt8]:
    """A buffer any encoding of `data` as one block fits in."""
    if len(data) > MAX_INPUT:
        raise Error("lz4: a block holds at most 2113929216 bytes")
    var out = List[UInt8]()
    out.resize(unsafe_uninit_length=compress_bound(len(data)) + SLACK)
    return out^


def compress_block(
    data: Span[UInt8, _], acceleration: Int = 1
) raises -> List[UInt8]:
    """Compress to a raw LZ4 block (`LZ4_RAW`) — no size prefix. The caller
    (e.g. a Parquet page writer) must record the uncompressed length out of
    band; `decompress_block` needs it back to decode.

    Args:
        data: Bytes to compress. Empty input compresses to nothing.
        acceleration: >=1; higher trades compression ratio for speed
            (1 matches `LZ4_compress_default`).
    """
    if len(data) == 0:
        return List[UInt8]()
    var out = _output_for(data)
    var written = encode_fast(data, out.unsafe_ptr(), acceleration)
    out.resize(unsafe_uninit_length=written)
    return out^


def compress_block_hc(
    data: Span[UInt8, _], level: Int = 9
) raises -> List[UInt8]:
    """Compress to a raw LZ4 block using the high-compression (HC) encoder.
    Same wire format as `compress_block` — slower, smaller output.

    Args:
        data: Bytes to compress. Empty input compresses to nothing.
        level: 1..12; higher is slower and smaller.
    """
    if len(data) == 0:
        return List[UInt8]()
    var out = _output_for(data)
    var written = encode_hc(data, out.unsafe_ptr(), level)
    out.resize(unsafe_uninit_length=written)
    return out^


def decompress_block_into(
    data: Span[UInt8, _], dst: Span[mut=True, UInt8, _]
) raises -> Int:
    """Decompress a raw LZ4 block into a caller-supplied buffer. `dst` must
    be at least as large as the true uncompressed size — LZ4 blocks carry no
    size of their own, so this can't grow the buffer for you.

    Returns the number of bytes written. When `dst` is larger than that, some
    of the bytes after them may have been overwritten.
    """
    return decode_block(data, dst, 0, 0)


def decompress_block(
    data: Span[UInt8, _], uncompressed_size: Int
) raises -> List[UInt8]:
    """Decompress a raw LZ4 block. `uncompressed_size` must be exact —
    Parquet page headers carry it, since LZ4 blocks carry no size prefix.
    """
    if uncompressed_size < 0:
        raise Error("lz4.decompress_block: negative size")
    var out = List[UInt8]()
    out.resize(unsafe_uninit_length=uncompressed_size)
    var written = decode_block(data, Span(out), 0, 0)
    out.resize(unsafe_uninit_length=written)
    return out^


# ===----------------------------------------------------------------------===#
# Frame format (LZ4F) — the only LZ4 Apache Iceberg allows in Puffin files.
# ===----------------------------------------------------------------------===#


def compress_frame(
    data: Span[UInt8, _], level: Int = 0, content_size: Bool = True
) raises -> List[UInt8]:
    """Compress to a single LZ4 frame (`LZ4F`) — the format Apache Iceberg
    requires in Puffin files. `content_size=True` (the default, and the
    Puffin requirement) writes the uncompressed length into the frame header
    so a reader can size its output buffer up front.

    Args:
        data: Bytes to compress.
        level: 0 = fast mode (LZ4 default); >=1 selects the HC encoder
            (1..12, higher is slower and smaller).
        content_size: Whether to record the uncompressed length in the
            frame header.
    """
    return encode_frame(data, level, content_size)


def frame_content_size(data: Span[UInt8, _]) raises -> Optional[Int]:
    """Read the uncompressed content size from an LZ4 frame header without
    decompressing, if the frame carries one.

    Returns `None` if the frame doesn't carry a content size, or carries 0,
    which writers use for "not given"; raises if `data` isn't a valid frame
    header.
    """
    var size = FrameHeader(data).content_size.or_else(0)
    if size == 0:
        return None
    if size > UInt64(Int.max):
        raise Error("lz4.frame_content_size: not a valid LZ4 frame header")
    return Int(size)


def is_lz4_frame(data: Span[UInt8, _]) -> Bool:
    """Whether `data` starts with the LZ4 frame magic number (`0x184D2204`,
    little-endian) — the standard way to tell an LZ4F frame apart from a
    bare LZ4 block, which has no magic at all."""
    return len(data) >= 4 and r32(data.unsafe_ptr(), 0) == MAGIC


def decompress_frame(data: Span[UInt8, _]) raises -> List[UInt8]:
    """Decompress a single LZ4 frame, checking the content size and every
    checksum it carries. Bytes after the frame are ignored."""
    return decode_frame(data)


# ===----------------------------------------------------------------------===#
# Legacy Hadoop-framed Parquet `LZ4` (not `LZ4_RAW`): a sequence of
# [BE u32 uncompressed_len][BE u32 compressed_len][block…] chunks, each
# block itself an ordinary LZ4_RAW block. Superseded by `LZ4_RAW`; kept
# here only to read old files.
# ===----------------------------------------------------------------------===#


def _read_be_u32(data: Span[UInt8, _], offset: Int) raises -> Int:
    if offset + 4 > len(data):
        raise Error("lz4.decompress_hadoop: truncated chunk header")
    return (
        (Int(data[offset]) << 24)
        | (Int(data[offset + 1]) << 16)
        | (Int(data[offset + 2]) << 8)
        | Int(data[offset + 3])
    )


def decompress_hadoop(
    data: Span[UInt8, _], uncompressed_size: Int
) raises -> List[UInt8]:
    """Decompress legacy Parquet `LZ4` (Hadoop-framed): a sequence of
    `[BE u32 uncompressed_len][BE u32 compressed_len][block…]` chunks, each
    block an ordinary `LZ4_RAW` block. This is the format `parquet-mr`
    historically wrote for codec `LZ4`; new writers should use `LZ4_RAW`
    (`compress_block`/`decompress_block`) instead — see PARQUET-1974.
    """
    if uncompressed_size < 0:
        raise Error("lz4.decompress_hadoop: negative size")
    var out = List[UInt8]()
    out.resize(unsafe_uninit_length=uncompressed_size)
    var offset = 0
    var done = 0
    while done < uncompressed_size:
        var chunk_uncompressed_len = _read_be_u32(data, offset)
        var chunk_compressed_len = _read_be_u32(data, offset + 4)
        offset += 8
        if offset + chunk_compressed_len > len(data):
            raise Error("lz4.decompress_hadoop: truncated block")
        var end = done + chunk_uncompressed_len
        if end > uncompressed_size:
            raise Error(
                "lz4.decompress_hadoop: total size mismatch (a chunk ends at ",
                end,
                ", expected ",
                uncompressed_size,
                ")",
            )
        var written = decode_block(
            data[offset : offset + chunk_compressed_len],
            Span(out)[:end],
            done,
            done,
        )
        if written != end:
            raise Error(
                "lz4.decompress_hadoop: block size mismatch (got ",
                written - done,
                ", expected ",
                chunk_uncompressed_len,
                ")",
            )
        done = end
        offset += chunk_compressed_len
    return out^
