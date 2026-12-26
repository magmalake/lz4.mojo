"""The xxHash32 function, seed 0: every checksum in the LZ4 frame format."""

from ._mem import r32

comptime _P1: UInt32 = 2654435761
comptime _P2: UInt32 = 2246822519
comptime _P3: UInt32 = 3266489917
comptime _P4: UInt32 = 668265263
comptime _P5: UInt32 = 374761393


@always_inline
def _rol(x: UInt32, r: UInt32) -> UInt32:
    return (x << r) | (x >> (32 - r))


@always_inline
def _round(acc: UInt32, v: UInt32) -> UInt32:
    return _rol(acc + v * _P2, 13) * _P1


def xxh32(data: Span[UInt8, _]) -> UInt32:
    """Hash `data` as `XXH32(data, len, 0)` does."""
    var p = data.unsafe_ptr()
    var n = len(data)
    var i = 0
    var h: UInt32
    if n >= 16:
        var a = _P1 + _P2
        var b = _P2
        var c = UInt32(0)
        var d = UInt32(0) - _P1
        while i + 16 <= n:
            a = _round(a, r32(p, i))
            b = _round(b, r32(p, i + 4))
            c = _round(c, r32(p, i + 8))
            d = _round(d, r32(p, i + 12))
            i += 16
        h = _rol(a, 1) + _rol(b, 7) + _rol(c, 12) + _rol(d, 18)
    else:
        h = _P5
    h += UInt32(n)
    while i + 4 <= n:
        h = _rol(h + r32(p, i) * _P3, 17) * _P4
        i += 4
    while i < n:
        h = _rol(h + UInt32(p.unsafe_load(i)) * _P5, 11) * _P1
        i += 1
    h = (h ^ (h >> 15)) * _P2
    h = (h ^ (h >> 13)) * _P3
    return h ^ (h >> 16)
