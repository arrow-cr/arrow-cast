# arrow-cast

Strict and non-strict Apache Arrow cast kernels between all types (`Arrow::Kernels.cast`), with vectorized numeric casts (`Arrow::Kernels.cast_numeric`), for Crystal.

## Features

- **Any Column to Any Type (`Kernels.cast`):** Every Arrow type: numbers (`Float16` included), booleans, decimals of 32 to 256 bits, dates, times, timestamps, durations, intervals, text, binary, fixed-size binary, dictionaries, all list layouts, maps, structs, unions and run-end encoded columns. See [Conversions](#conversions).
- **Vectorized Numeric Casts (`Kernels.cast_numeric`):** Casts between any signed integer (`Int8`, `Int16`, `Int32`, `Int64`), unsigned integer (`UInt8`, `UInt16`, `UInt32`, `UInt64`), and floating-point (`Float16`, `Float32`, `Float64`) `Arrow::PrimitiveArray`. Decimal columns are cast by value, that is with their scale.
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

# Any type, chosen at runtime
text = Arrow::Utf8ViewArray.from_values(["2024-02-29", "2023-02-29"], pool: pool)
dates = Arrow::Kernels.cast(text, Arrow::DataType.date32, pool: pool, strict: false)
puts dates.null?(1) # => true
dates.release
text.release

bytes.release
floats.release
ints.release
pool.trim_cache
```

## Conversions

`Kernels.cast(array, to, pool, strict: true, truncate: false)`:

- A value without a counterpart raises `Arrow::CastError` naming the value and row, or becomes null with `strict: false`.
- Losing part of a value counts as a failure: the fraction of a number, digits beyond a decimal's scale or a time unit, integers a float cannot hold. With `truncate: true` those parts are cut off toward zero.
- Pairs without a conversion raise `Arrow::TypeError` in both modes.

| From | To |
| --- | --- |
| integers, floats, decimals | each other; boolean (zero is false) |
| boolean | integers, floats, decimals |
| integers | dates (days; milliseconds for `Date64`), times, timestamps and durations (ticks), and back |
| date, timestamp | each other; a timestamp with a time zone gives the date on its wall clock |
| timestamp | time of day, on the wall clock of its time zone |
| time, timestamp, duration | another unit; for timestamps another time zone of the same instant |
| intervals | another interval unit, if it can hold the value |
| any type | text and binary, and back (except unions, whose text is that of the member) |
| fixed-size binary | binary, and back for values of the same width |
| any type | dictionary or run-end encoding of any value type, and back |
| list, list view, fixed-size list | each other, with another element type; a fixed-size list needs rows of its size |
| map, struct | the same kind with other field types; map and any list of key/value structs |
| union | a union with the same type ids, in either layout; any type that all of its members can be cast to |
| null | any type |

Certain values never have a counterpart: a time of day outside `00:00` to `24:00`, a `Date64` that is not a whole day (with `truncate: true` it is floored to one), a decimal beyond the range of a float, an infinite float as a decimal. A map whose key fails becomes null as a whole, as maps have no null keys.

Text forms, read and written:

| Type | Text |
| --- | --- |
| integers | decimal; `0x` hexadecimal is read too |
| floats | shortest text that reads back the same in that type, `nan`, `inf`, `-inf` |
| boolean | `true` and `false`; `1` and `0` are read too |
| decimal | plain digits; exponents are read too |
| date | `2024-02-29` |
| time | `12:30:00.123`, with the digits of its unit; the seconds may be missing |
| timestamp | `2024-02-29 12:30:00.123456`, with a time zone in its local time and with an offset or `Z` |
| duration | number of ticks |
| interval | ISO 8601, such as `P1Y2M` or `P3DT0.5S` |
| binary, fixed-size binary | the bytes as they are; they must be valid UTF-8 to become text |
| lists, map, struct | JSON, binary inside it as Base64 |

## Testing

```bash
crystal tool format --check src spec
crystal spec
crystal spec -Dexecution_context
crystal spec --release -Darrow_gc_stress # finds buffers used after they were garbage-collected
```

## License

MIT
