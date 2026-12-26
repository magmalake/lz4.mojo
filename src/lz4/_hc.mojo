"""The high-compression encoder: the same block format, searched harder.

Every position is linked to the previous one with the same hash, so a search
walks back through all the candidates in the 64 KB window and keeps the
longest. Levels 1 to 9 then parse lazily, dropping a match when one of the
next two positions has a longer one. Levels 10 to 12 find the longest match at every
position and choose the cheapest way through them.
"""

from ._block import (
    LAST_LITERALS,
    MAX_OFFSET,
    MF_LIMIT,
    MIN_MATCH,
    put_last_literals,
    put_sequence,
)
from ._mem import count, r32

comptime _HASH_BITS = 15
comptime _WINDOW = 65536
comptime _PIECES = 32
"""How many pieces of a match to compare the history of."""
comptime _SEGMENT = 128 * 1024
"""How much input the optimal parser plans at once."""


@always_inline
def _hash(p: ImmPointer[UInt8, _], i: Int) -> Int:
    return Int((r32(p, i) * 2654435761) >> UInt32(32 - _HASH_BITS))


struct _Chains(Movable):
    """The most recent position of each hash, and for each position in the
    window how far back the previous one with its hash is."""

    var head: List[UInt32]  # position + 1; 0 is empty
    var back: List[UInt16]  # by position modulo the window; 0 is the end
    var next: Int
    """The first position not inserted yet."""

    def __init__(out self):
        self.head = List[UInt32](length=1 << _HASH_BITS, fill=0)
        self.back = List[UInt16](length=_WINDOW, fill=0)
        self.next = 0

    @always_inline
    def insert_to(mut self, src: ImmPointer[UInt8, _], end: Int):
        """Insert every position before `end`. Each needs 4 readable bytes."""
        var head = self.head.unsafe_ptr()
        var back = self.back.unsafe_ptr()
        var i = self.next
        while i < end:
            var h = _hash(src, i)
            var previous = Int(head.unsafe_load(h)) - 1
            var delta = i - previous
            if previous < 0 or delta > MAX_OFFSET:
                delta = 0
            back.unsafe_store(i & (_WINDOW - 1), UInt16(delta))
            head.unsafe_store(h, UInt32(i + 1))
            i += 1
        self.next = max(self.next, end)

    def longest(
        mut self,
        src: ImmPointer[UInt8, _],
        ip: Int,
        limit: Int,
        attempts: Int,
        enough: Int,
        beat: Int,
    ) -> Tuple[Int, Int]:
        """The longest match at `ip` that ends by `limit` and is longer than
        `beat`, as (length, offset); (0, 0) if there is none. Stops early at
        a length of `enough`.

        A match longer than the best so far repeats each 4-byte piece inside
        it. The walk may follow the history of any of those pieces, so it
        follows the rarest: the one whose last occurrence is furthest back.
        """
        var best = max(beat, MIN_MATCH - 1)
        if ip + best >= limit:
            return (0, 0)
        var pieces = min(best - MIN_MATCH + 2, _PIECES)
        self.insert_to(src, ip + pieces)
        var back = self.back.unsafe_ptr()
        var follow = 0
        var step = 0
        for k in range(pieces):
            var s = Int(back.unsafe_load((ip + k) & (_WINDOW - 1)))
            if s == 0:
                return (0, 0)  # this piece is new, so no match contains it
            if s > step:
                step = s
                follow = k

        var best_offset = 0
        var word = r32(src, ip)
        var at = ip
        # Links older than this have been overwritten.
        var oldest = max(0, self.next - _WINDOW)
        for _ in range(attempts):
            at -= step
            if at < oldest or ip - at > MAX_OFFSET:
                break
            if (
                src.unsafe_load(at + best) == src.unsafe_load(ip + best)
                and r32(src, at) == word
            ):
                var length = MIN_MATCH + count(
                    src, ip + MIN_MATCH, at + MIN_MATCH, limit
                )
                if length > best:
                    best = length
                    best_offset = ip - at
                    if best >= enough or ip + best >= limit:
                        break
                    # Every piece of the new best is also at `at`: choose
                    # again among them.
                    step = 0
                    for k in range(min(best - MIN_MATCH + 1, _PIECES)):
                        if at + k >= self.next:
                            break
                        var s = Int(back.unsafe_load((at + k) & (_WINDOW - 1)))
                        if s == 0:
                            return (best, best_offset)
                        if s > step:
                            step = s
                            follow = k
                    continue
            step = Int(back.unsafe_load((at + follow) & (_WINDOW - 1)))
            if step == 0:
                break
        if best_offset == 0:
            return (0, 0)
        return (best, best_offset)


def _encode_lazy(
    data: Span[UInt8, _], dst: MutPointer[UInt8, _], attempts: Int
) -> Int:
    comptime ENOUGH = 4096
    var n = len(data)
    var src = data.unsafe_ptr()
    var chains = _Chains()
    var last_start = n - MF_LIMIT  # the last position a match may start at
    var limit = n - LAST_LITERALS
    var op = 0
    var anchor = 0
    var ip = 0
    while ip <= last_start:
        var found = chains.longest(src, ip, limit, attempts, ENOUGH, 0)
        if found[0] == 0:
            ip += 1
            continue
        var length = found[0]
        var offset = found[1]
        while length < ENOUGH:
            var ahead = 1
            var later = (0, 0)
            while ahead <= 2 and ip + ahead <= last_start:
                # Each byte skipped is a literal more to pay for.
                later = chains.longest(
                    src, ip + ahead, limit, attempts, ENOUGH, length + ahead - 1
                )
                if later[0] != 0:
                    break
                ahead += 1
            if later[0] == 0:
                break
            ip += ahead
            length = later[0]
            offset = later[1]
        while (
            ip > anchor
            and ip - offset > 0
            and src.unsafe_load(ip - 1) == src.unsafe_load(ip - offset - 1)
        ):
            ip -= 1
            length += 1
        put_sequence(dst, op, src, n, anchor, ip - anchor, offset, length)
        ip += length
        anchor = ip
    put_last_literals(dst, op, src, anchor, n)
    return op


@always_inline
def _match_cost(length: Int) -> Int:
    """Token, offset and extra length bytes of a match."""
    var extra = length - MIN_MATCH - 15
    return 3 if extra < 0 else 4 + extra // 255


def _encode_optimal(
    data: Span[UInt8, _], dst: MutPointer[UInt8, _], attempts: Int, enough: Int
) -> Int:
    # Every offset costs the same two bytes, so only the longest match at a
    # position matters: any shorter length is available at the same offset.
    # Beyond this length a shorter match is only worth taking whole.
    comptime TRIED = MIN_MATCH + 15 + 255
    var n = len(data)
    var src = data.unsafe_ptr()
    var chains = _Chains()
    var last_start = n - MF_LIMIT
    var op = 0
    var anchor = 0
    var size = min(_SEGMENT, n)
    var length_storage = List[Int32](length=size + 1, fill=0)
    var offset_storage = List[UInt16](length=size + 1, fill=0)
    var cost_storage = List[Int32](length=size + 1, fill=0)
    var run_storage = List[Int32](length=size + 1, fill=0)
    var lengths = length_storage.unsafe_ptr()
    var offsets = offset_storage.unsafe_ptr()
    var costs = cost_storage.unsafe_ptr()
    var runs = run_storage.unsafe_ptr()

    var base = 0
    while base <= last_start:
        var end = min(base + _SEGMENT, n - LAST_LITERALS)
        var count_here = end - base
        # The longest match at each position.
        var length = 0
        var offset = 0
        for i in range(count_here):
            if length > enough:
                # One byte into a long match there is still a long match.
                length -= 1
            else:
                # What is left of the last match is the one to improve on.
                length = max(length - 1, 0)
                if length < MIN_MATCH:
                    length = 0
                if base + i <= last_start:
                    var found = chains.longest(
                        src, base + i, end, attempts, enough, length
                    )
                    if found[0] != 0:
                        length = found[0]
                        offset = found[1]
            lengths.unsafe_store(i, Int32(length))
            offsets.unsafe_store(i, UInt16(offset))
        # The cheapest encoding of everything from each position on, from the
        # end back. `lengths` becomes the match to take there, or 0.
        costs.unsafe_store(count_here, 0)
        runs.unsafe_store(count_here, 0)
        for i in reversed(range(count_here)):
            var run = Int(runs.unsafe_load(i + 1)) + 1
            var best = Int(costs.unsafe_load(i + 1)) + 1
            if run >= 15 and (run - 15) % 255 == 0:
                best += 1
            var take = 0
            var longest = Int(lengths.unsafe_load(i))
            if base + i > last_start:
                longest = 0
            if longest >= MIN_MATCH:
                var cost = _match_cost(longest) + Int(
                    costs.unsafe_load(i + longest)
                )
                if cost <= best:
                    best = cost
                    take = longest
                if longest < enough:
                    for shorter in range(MIN_MATCH, min(longest, TRIED)):
                        cost = _match_cost(shorter) + Int(
                            costs.unsafe_load(i + shorter)
                        )
                        if cost < best:
                            best = cost
                            take = shorter
            costs.unsafe_store(i, Int32(best))
            lengths.unsafe_store(i, Int32(take))
            runs.unsafe_store(i, Int32(0 if take else run))
        var i = 0
        while i < count_here:
            var take = Int(lengths.unsafe_load(i))
            if take == 0:
                i += 1
                continue
            put_sequence(
                dst,
                op,
                src,
                n,
                anchor,
                base + i - anchor,
                Int(offsets.unsafe_load(i)),
                take,
            )
            i += take
            anchor = base + i
        base = end
    put_last_literals(dst, op, src, anchor, n)
    return op


def encode_hc(
    data: Span[UInt8, _], dst: MutPointer[UInt8, _], level: Int
) -> Int:
    """Compress `data` as one block, as `encode_fast` does. As in liblz4, a
    level below 1 means 9 and one above 12 means 12."""
    var n = len(data)
    if n <= MF_LIMIT:
        var op = 0
        put_last_literals(dst, op, data.unsafe_ptr(), 0, n)
        return op
    var lv = 9 if level < 1 else min(level, 12)
    if lv <= 9:
        return _encode_lazy(data, dst, 1 << (lv - 1))
    if lv == 10:
        return _encode_optimal(data, dst, 96, 64)
    if lv == 11:
        return _encode_optimal(data, dst, 512, 128)
    return _encode_optimal(data, dst, 4096, 1024)
