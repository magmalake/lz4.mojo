"""The LZ4 block format: the decoder, and the fast (greedy) encoder.

A block is a run of sequences: a token byte (literal count in the high
nibble, match length minus 4 in the low one, 15 meaning more length bytes
follow), the literals, a 2-byte little-endian offset, then any extra match
length. The last sequence stops after its literals. See
https://github.com/lz4/lz4/blob/dev/doc/lz4_Block_format.md.

The encoder follows liblz4's `LZ4_compress_generic`: one hash table of recent
positions, a search step that grows while nothing matches, and a second match
taken straight after the first when there is one.
"""

from ._mem import copy_exact, copy_wild, count, r16, r32, r64

comptime MIN_MATCH = 4
comptime MAX_OFFSET = 65535
comptime LAST_LITERALS = 5
"""The format's rule for the end of a block: the last 5 bytes are literals."""
comptime MF_LIMIT = 12
"""The format's other end rule: no match starts in the last 12 bytes."""
comptime MAX_INPUT = 0x7E000000
"""The largest block liblz4 accepts, about 2 GB."""
comptime SLACK = 32
"""Room `copy_wild` needs past the last byte it is asked for."""


def compress_bound(n: Int) -> Int:
    """The most bytes `n` input bytes can compress to."""
    return n + n // 255 + 16


# ── decoder ──────────────────────────────────────────────────────────────────


def _truncated() -> Error:
    return Error("lz4: corrupt block: it ends in the middle of a sequence")


def _too_small() -> Error:
    return Error("lz4: corrupt block, or destination too small")


@always_inline
def _more_length(
    src: ImmPointer[UInt8, _], n: Int, mut ip: Int, mut length: Int
) raises:
    """Add the extra length bytes at `ip`: each 255 says another follows."""
    while True:
        if ip >= n:
            raise _truncated()
        var b = src.unsafe_load(ip)
        ip += 1
        length += Int(b)
        if b != 255:
            break


@always_inline
def _copy_match(
    dst: MutPointer[UInt8, _], op: Int, offset: Int, length: Int, cap: Int
):
    """Copy `length` bytes from `offset` back, where the two may overlap.
    `op + length <= cap` and `offset <= op` hold already."""
    # Whole vectors as long as they stay inside `cap`, single bytes after.
    var fast = min(length, cap - SLACK - op)
    if fast > 0:
        var m = op - offset
        if offset >= 32:
            var k = 0
            while k < fast:
                dst.unsafe_store[width=32](
                    op + k, dst.unsafe_load[width=32](m + k)
                )
                k += 32
        else:
            # The bytes from `m` repeat every `offset`. Double the stretch
            # already written until it is a vector long, then copy from that
            # multiple of the period back.
            var have = offset
            while have < 16:
                dst.unsafe_store[width=16](
                    m + have, dst.unsafe_load[width=16](m)
                )
                have *= 2
            var p = m + have
            var end = op + fast
            while p < end:
                dst.unsafe_store[width=16](
                    p, dst.unsafe_load[width=16](p - have)
                )
                p += 16
    else:
        fast = 0
    for k in range(op + fast, op + length):
        dst.unsafe_store(k, dst.unsafe_load(k - offset))


def decode_block(
    data: Span[UInt8, _], dst: Span[mut=True, UInt8, _], start: Int, low: Int
) raises -> Int:
    """Decode one block into `dst` from index `start`, and return the index
    after its last byte. Matches may reach back to index `low`: `start` for a
    block that stands alone, less for one that continues earlier output.

    Nothing outside `data` is read and nothing outside `dst[start:]` written,
    whatever the input, but bytes of `dst` after the returned index may be.
    """
    var n = len(data)
    var cap = len(dst)
    if n == 0:
        return start
    var src = data.unsafe_ptr()
    var out = dst.unsafe_ptr()
    var ip = 0
    var op = start
    while True:
        if ip >= n:
            raise _truncated()
        var token = Int(src.unsafe_load(ip))
        ip += 1

        var literals = token >> 4
        var length = token & 15
        var offset: Int
        # Most sequences are short and far from both ends: one check covers
        # the whole of one, and both copies have a fixed size.
        if literals < 15 and ip <= n - 32 and op <= cap - 64:
            out.unsafe_store[width=16](op, src.unsafe_load[width=16](ip))
            ip += literals
            op += literals
            offset = Int(r16(src, ip))
            ip += 2
            if length < 15 and offset >= 16 and offset <= op - low:
                var m = op - offset
                out.unsafe_store[width=16](op, out.unsafe_load[width=16](m))
                out.unsafe_store[width=2](
                    op + 16, out.unsafe_load[width=2](m + 16)
                )
                op += length + MIN_MATCH
                continue
        else:
            if literals == 15:
                _more_length(src, n, ip, literals)
            if literals > n - ip:
                raise _truncated()
            if literals > cap - op:
                raise _too_small()
            if ip + literals + SLACK <= n and op + literals + SLACK <= cap:
                copy_wild(out, op, src, ip, literals)
            else:
                copy_exact(out, op, src, ip, literals)
            ip += literals
            op += literals
            if ip == n:
                return op
            if ip + 2 > n:
                raise _truncated()
            offset = Int(r16(src, ip))
            ip += 2

        if offset == 0 or offset > op - low:
            raise Error("lz4: corrupt block: a match starts before the output")
        if length == 15:
            _more_length(src, n, ip, length)
        length += MIN_MATCH
        if length > cap - op:
            raise _too_small()
        _copy_match(out, op, offset, length, cap)
        op += length


# ── writing sequences ────────────────────────────────────────────────────────


@always_inline
def _put_length(dst: MutPointer[UInt8, _], mut op: Int, extra: Int):
    """The bytes that follow a nibble of 15, for a length `extra` past it."""
    var rest = extra
    while rest >= 255:
        dst.unsafe_store(op, UInt8(255))
        op += 1
        rest -= 255
    dst.unsafe_store(op, UInt8(rest))
    op += 1


@always_inline
def put_sequence(
    dst: MutPointer[UInt8, _],
    mut op: Int,
    src: ImmPointer[UInt8, _],
    n: Int,
    anchor: Int,
    literals: Int,
    offset: Int,
    length: Int,
):
    """Write `literals` bytes from `src[anchor:]`, then a match. `dst` has
    `compress_bound(n) + SLACK` bytes."""
    var token = op
    op += 1
    var high = literals
    if literals >= 15:
        high = 15
        _put_length(dst, op, literals - 15)
    if anchor + literals + SLACK <= n:
        copy_wild(dst, op, src, anchor, literals)
    else:
        copy_exact(dst, op, src, anchor, literals)
    op += literals
    dst.unsafe_store(op, UInt8(offset & 0xFF))
    dst.unsafe_store(op + 1, UInt8(offset >> 8))
    op += 2
    var low = length - MIN_MATCH
    if low >= 15:
        _put_length(dst, op, low - 15)
        low = 15
    dst.unsafe_store(token, UInt8((high << 4) | low))


def put_last_literals(
    dst: MutPointer[UInt8, _],
    mut op: Int,
    src: ImmPointer[UInt8, _],
    anchor: Int,
    n: Int,
):
    """The closing sequence: `src[anchor:n]`, with no match."""
    var literals = n - anchor
    if literals >= 15:
        dst.unsafe_store(op, UInt8(15 << 4))
        op += 1
        _put_length(dst, op, literals - 15)
    else:
        dst.unsafe_store(op, UInt8(literals << 4))
        op += 1
    copy_exact(dst, op, src, anchor, literals)
    op += literals


# ── fast encoder ─────────────────────────────────────────────────────────────


@always_inline
def _hash[small: Bool](p: ImmPointer[UInt8, _], i: Int) -> Int:
    comptime if small:
        return Int((r32(p, i) * 2654435761) >> 19)  # 13 bits
    else:
        return Int(((r64(p, i) << 24) * 889523592379) >> 52)  # 12 bits


def _encode[
    small: Bool, dtype: DType
](data: Span[UInt8, _], dst: MutPointer[UInt8, _], acceleration: Int) -> Int:
    """Compress all of `data`, at least 13 bytes. `small` inputs have every
    position in reach of a 2-byte offset, so their table is twice as long and
    half as wide."""
    comptime BITS = 13 if small else 12
    var n = len(data)
    var src = data.unsafe_ptr()
    var table_storage = List[Scalar[dtype]](length=1 << BITS, fill=0)
    var table = table_storage.unsafe_ptr()
    var last_start = n - MF_LIMIT + 1
    var match_limit = n - LAST_LITERALS

    var op = 0
    var anchor = 0
    var ip = 1  # entry 0 of the table already stands for position 0
    var next_hash = _hash[small](src, ip)
    var done = False
    while not done:
        # Look for a match, in steps that grow every 64 misses.
        var match_at: Int
        var ahead = ip
        var step = 1
        var misses = acceleration << 6
        while True:
            var h = next_hash
            ip = ahead
            ahead += step
            step = misses >> 6
            misses += 1
            if ahead > last_start:
                done = True
                match_at = 0
                break
            match_at = Int(table.unsafe_load(h))
            next_hash = _hash[small](src, ahead)
            table.unsafe_store(h, Scalar[dtype](ip))
            comptime if not small:
                if match_at + MAX_OFFSET < ip:
                    continue
            if r32(src, match_at) == r32(src, ip):
                break
        if done:
            break

        # It may have started earlier than where the search landed.
        while (
            ip > anchor
            and match_at > 0
            and src.unsafe_load(ip - 1) == src.unsafe_load(match_at - 1)
        ):
            ip -= 1
            match_at -= 1

        while True:
            var length = MIN_MATCH + count(
                src, ip + MIN_MATCH, match_at + MIN_MATCH, match_limit
            )
            put_sequence(
                dst, op, src, n, anchor, ip - anchor, ip - match_at, length
            )
            ip += length
            anchor = ip
            if ip >= last_start:
                done = True
                break
            table.unsafe_store(_hash[small](src, ip - 2), Scalar[dtype](ip - 2))
            # Another match right here needs no literals.
            var h = _hash[small](src, ip)
            match_at = Int(table.unsafe_load(h))
            table.unsafe_store(h, Scalar[dtype](ip))
            var in_reach = True
            comptime if not small:
                in_reach = match_at + MAX_OFFSET >= ip
            if not in_reach or r32(src, match_at) != r32(src, ip):
                break
        if not done:
            ip += 1
            next_hash = _hash[small](src, ip)

    put_last_literals(dst, op, src, anchor, n)
    return op


def encode_fast(
    data: Span[UInt8, _], dst: MutPointer[UInt8, _], acceleration: Int
) -> Int:
    """Compress `data` as one block into `dst`, which has room for
    `compress_bound(len(data)) + SLACK` bytes. Returns the size written."""
    var n = len(data)
    var accel = max(1, min(acceleration, 65537))
    if n <= MF_LIMIT:
        var op = 0
        put_last_literals(dst, op, data.unsafe_ptr(), 0, n)
        return op
    if n <= MAX_OFFSET:
        return _encode[True, DType.uint16](data, dst, accel)
    return _encode[False, DType.uint32](data, dst, accel)
