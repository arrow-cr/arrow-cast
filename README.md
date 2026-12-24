# arrow-cast

Strict and non-strict vectorized Apache Arrow numeric cast kernels (`Arrow::Kernels.cast_numeric`) for Crystal.

## Features

- **All Numeric Primitive Combinations:** Casts between any signed integer (`Int8`, `Int16`, `Int32`, `Int64`), unsigned integer (`UInt8`, `UInt16`, `UInt32`, `UInt64`), and floating-point (`Float32`, `Float64`) `Arrow::PrimitiveArray`.
- **Auto-Vectorized Widening Fast Path:** Non-overflowing widening casts use tight unrolled loops and retain the input `ValidityBitmap` zero-copy.
- **Strict Mode (`strict: true`, default):** Validates range boundaries branchlessly (including exact IEEE-754 `Float64 -> Float32` overflow and float-to-integer truncation bounds) and raises `Arrow::CastError` if any valid row overflows.
- **Non-Strict / Try-Cast Mode (`strict: false`):** Packs per-row validity into 64-bit bitmap words so out-of-range values become `NULL` instead of raising, automatically omitting the validity bitmap when all rows succeed.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  arrow-cast:
    github: arrow-cr/arrow-cast
    version: ~> 1.0.0
```

## Quick Example

```crystal
require "arrow-cast"

pool = Arrow::MemoryPool.new
ints = Arrow::Int64Array.from_nullable([10_i64, 500_i64, nil], pool: pool)

# Widening cast (strict)
floats = Arrow::Kernels.cast_numeric(ints, Float64, pool: pool)
puts floats.to_a # => [10.0, 500.0, nil]

# Narrowing non-strict cast: out-of-range values become NULL
bytes = Arrow::Kernels.cast_numeric(ints, UInt8, pool: pool, strict: false)
puts bytes.to_a # => [10_u8, nil, nil]

bytes.release
floats.release
ints.release
pool.trim_cache
```

## Testing

```bash
crystal tool format --check src spec
crystal spec
crystal spec -Dexecution_context
```

## License

MIT
