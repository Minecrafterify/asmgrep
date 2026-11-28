# asmgrep Engine

The core x86-64 NASM implementation of asmgrep.

## Source files

- `src/api.asm` — public native API implementation
- `src/search_scalar.asm` — scalar search implementation
- `src/search_sse2.asm` — SSE2-accelerated search implementation
- `src/lines.asm` — line scanning and search support
- `src/file.asm` — file handling
- `src/mmap.asm` — memory mapping
- `src/utils.asm` — internal utilities
- `include/internal.inc` — internal assembly definitions

See the repository's `docs/` directory for architecture and API documentation.
