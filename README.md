# lz4.mojo

[![Mojo Forge](https://img.shields.io/badge/Mojo_Forge-lz4-0ea5e9)](https://prefix.dev/channels/mojo-forge/packages/lz4) [![Used by](https://mojourney.dev/badge/magmalake/lz4.mojo/used-by.svg)](https://mojourney.dev/repos/magmalake/lz4.mojo#used-by) [![Mojo version](https://mojourney.dev/badge/magmalake/lz4.mojo/mojo.svg)](https://mojourney.dev/repos/magmalake/lz4.mojo)

LZ4 in pure Mojo: the block format and the frame format, compress and
decompress. No C library, no foreign calls, nothing to link or load.

Part of [**magmalake**](https://magmalake.org) — data lake building blocks in Mojo.

## Install

`lz4` is on [Mojo Forge](https://forge.mojolang.org), prebuilt for macOS (Apple silicon) and Linux (x86-64). It needs exactly Mojo 1.3.0:

```sh
pixi init app -c conda-forge -c https://conda.modular.com/max -c https://forge.mojolang.org && cd app
pixi add "mojo-compiler==1.3.0" "https://forge.mojolang.org::lz4"
```

Keep the `https://forge.mojolang.org::` part: conda-forge has a different package called `lz4`.

[mojoshelf](https://mojoshelf.org) has `lz4-mojo` 0.2.6, which `pixi shelf add lz4-mojo`
builds from source. Newer versions are only on Mojo Forge. Use one or the other in a project: they install
the same files.

## Why lz4.mojo

LZ4 shows up twice in the data lake formats magmalake targets, as two
*different* wire formats:

- **Parquet page compression.** `LZ4_RAW` is a bare compressed block with no
  size prefix — the page header carries the uncompressed length instead.
  Legacy Parquet's `LZ4` compression (superseded by `LZ4_RAW`, see
  [PARQUET-1974](https://issues.apache.org/jira/browse/PARQUET-1974)) wraps
  the same blocks in Hadoop framing:
  `[BE u32 uncompressed_len][BE u32 compressed_len][block…]` repeated.
- **Apache Iceberg Puffin footers.** The
  [Puffin spec](https://iceberg.apache.org/puffin-spec/) allows exactly one
  compression codec for a blob: `lz4`, meaning the self-describing **LZ4
  frame format** (`LZ4F`) — magic number, and, by default here, a
  content-size field so a reader can size its output buffer before
  decompressing.

One library, three consumers: `compress_block`/`decompress_block` for
Parquet pages, `compress_frame`/`decompress_frame` for Puffin footers, and
`decompress_hadoop` to read old Parquet files still using the legacy framing.

## Prerequisites

- [pixi](https://pixi.sh) — manages the Mojo toolchain.
- macOS (`osx-arm64`) or Linux (`linux-64`, `linux-aarch64`).

The tests also use the reference `lz4` command-line tool, which `pixi install`
brings from conda-forge. The package itself doesn't depend on it.

## Use

```mojo
from lz4 import compress_block, decompress_block, compress_frame, decompress_frame

# Parquet LZ4_RAW page: no size prefix, caller tracks the uncompressed length.
var block = compress_block(page_bytes)
var page = decompress_block(block, uncompressed_size)

# Iceberg Puffin blob: self-describing frame, content size on by default.
var frame = compress_frame(blob_bytes)
var blob = decompress_frame(frame)
```

To build against a checkout, put its `src` on the import path:

```sh
mojo build your.mojo -I ../lz4.mojo/src -o your-bin
```

## API

Block format (`LZ4_RAW` — no size carried in the stream):

```mojo
def compress_block(data: Span[UInt8], acceleration: Int = 1) raises -> List[UInt8]
def compress_block_hc(data: Span[UInt8], level: Int = 9) raises -> List[UInt8]
def decompress_block(data: Span[UInt8], uncompressed_size: Int) raises -> List[UInt8]
def decompress_block_into(data: Span[UInt8], dst: Span[UInt8]) raises -> Int
```

Frame format (`LZ4F` — self-describing, the Puffin codec):

```mojo
def compress_frame(data: Span[UInt8], level: Int = 0, content_size: Bool = True) raises -> List[UInt8]
def decompress_frame(data: Span[UInt8]) raises -> List[UInt8]
def frame_content_size(data: Span[UInt8]) raises -> Optional[Int]
def is_lz4_frame(data: Span[UInt8]) -> Bool
```

Legacy Hadoop-framed Parquet `LZ4` (read-only; new writers use `LZ4_RAW`):

```mojo
def decompress_hadoop(data: Span[UInt8], uncompressed_size: Int) raises -> List[UInt8]
```

All functions raise with a descriptive message on corrupt or truncated
input, and never read or write outside their buffers.
`decompress_block_into` may overwrite bytes of `dst` past the count it
returns.

## Test

```sh
pixi run test     # Mojo 1.3.0
```

Covers block and frame round trips at 0 B, 1 B, 1 KiB, 1 MiB (compressible)
and 1 MiB (random); known-vector cross-checks against bytes produced by
CPython's `lz4` package (`lz4.block.compress(..., store_size=False)` and
`lz4.frame.compress(..., content_checksum=True, store_size=True)`, baked in
as constants — no Python dependency at test run time); corrupt-input error
paths; and a self-built Hadoop-framed chunk stream.

`test/cli_test.sh` then checks against the reference `lz4` tool, both ways:
682 of our frames (0 B to 9 MB, levels -3 to 12) decode with the tool, and 473
of its frames decode with ours, over every block size, linked and independent
blocks, and each checksum on and off. It also cuts a frame at every byte, flips
every bit, and decodes 40,000 damaged blocks between guard bytes. The same
script passes under AddressSanitizer on Linux.

## Perf

```sh
pixi run -e bench bench
pixi run -e bench bench -- --json       # every repetition, for tracking
pixi run -e bench bench -- --only bench_decompress_block
```

Against liblz4 1.11.1 through this package's earlier binding (0.2.6), on an
x86-64 Linux machine, one core, in 1 MiB blocks. Rates are MB/s of
**uncompressed** data in both directions, best of several passes.

| Input | Operation | lz4.mojo | liblz4 | Compressed size |
|---|---|---:|---:|---:|
| Mojo source, 3.0 MB | `compress_block` | 558 | 547 | +2.0% |
| | `decompress_block_into` | 3073 | 3644 | |
| Lock files | `compress_block` | 1025 | 1099 | +0.8% |
| | `decompress_block_into` | 5667 | 6682 | |
| An executable, 14.6 MB | `compress_block` | 628 | 575 | +0.2% |
| | `decompress_block_into` | 3522 | 4372 | |
| Increasing `Int64`s, 8 MB | `compress_block` | 714 | 754 | 0.0% |
| | `decompress_block_into` | 1225 | 956 | |

- In 64 KiB blocks the output is up to 4.4% larger than liblz4's (the
  executable), and compression 12 to 24% faster.
- `compress_block_hc` comes within 1% of liblz4's size at levels 4, 9 and 12.
  At levels 4 and 9 it runs at 0.7 to 1.3 times liblz4's speed. Level 12 is
  much slower on repetitive text: 3 MB/s against 34 on the lock files.

`pixi run -e bench bench` measures a repeating phrase, which is LZ4's best
case, and word-like text. Every push to `main` re-runs it on a GitHub runner
and appends to a history published at
[magmalake.github.io/lz4.mojo/benchmarks](https://magmalake.github.io/lz4.mojo/benchmarks/).

## Status / scope

- A block holds at most 2,113,929,216 bytes, liblz4's own limit.
- `frame_content_size` returns `None` both when a frame omits the content-size
  field and when it records 0, which writers use for "not given".
- `decompress_frame` checks the content size and the header, block and content
  checksums. `compress_frame` writes independent blocks and no checksums
  beyond the header's.
- Dictionaries aren't supported: a frame that needs one raises.
- Frames are read and written whole; there is no streaming API.

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
