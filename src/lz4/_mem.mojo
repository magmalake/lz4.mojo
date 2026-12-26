"""Unaligned loads and the byte copies both directions of the codec share.

Everything here takes raw pointers and trusts its caller: the bounds are
checked where they are known, in `_block.mojo`.
"""

from std.bit import count_trailing_zeros


@always_inline
def r16(p: ImmPointer[UInt8, _], i: Int) -> UInt16:
    return (
        p.unsafe_offset(i).unsafe_bitcast[UInt16]().unsafe_load[alignment=1]()
    )


@always_inline
def r32(p: ImmPointer[UInt8, _], i: Int) -> UInt32:
    return (
        p.unsafe_offset(i).unsafe_bitcast[UInt32]().unsafe_load[alignment=1]()
    )


@always_inline
def r64(p: ImmPointer[UInt8, _], i: Int) -> UInt64:
    return (
        p.unsafe_offset(i).unsafe_bitcast[UInt64]().unsafe_load[alignment=1]()
    )


@always_inline
def count(p: ImmPointer[UInt8, _], a: Int, b: Int, limit: Int) -> Int:
    """How many bytes `p[a:limit]` and `p[b:]` have in common (`b < a`)."""
    var i = a
    var m = b
    while i + 8 <= limit:
        var x = r64(p, i) ^ r64(p, m)
        if x != 0:
            return i + Int(count_trailing_zeros(x) >> 3) - a
        i += 8
        m += 8
    while i < limit and p.unsafe_load(i) == p.unsafe_load(m):
        i += 1
        m += 1
    return i - a


@always_inline
def copy_wild(
    dst: MutPointer[UInt8, _], d: Int, src: ImmPointer[UInt8, _], s: Int, n: Int
):
    """Copy `n` bytes 32 at a time. Reads and writes up to 31 bytes past the
    end, which the caller has checked are inside both buffers."""
    var k = 0
    while True:
        dst.unsafe_store[width=32](d + k, src.unsafe_load[width=32](s + k))
        k += 32
        if k >= n:
            break


@always_inline
def copy_exact(
    dst: MutPointer[UInt8, _], d: Int, src: ImmPointer[UInt8, _], s: Int, n: Int
):
    """Copy exactly `n` bytes."""
    var k = 0
    while k + 32 <= n:
        dst.unsafe_store[width=32](d + k, src.unsafe_load[width=32](s + k))
        k += 32
    while k < n:
        dst.unsafe_store(d + k, src.unsafe_load(s + k))
        k += 1
