require "./spec_helper"

private alias K = Arrow::Kernels

describe "Arrow Numeric Cast Kernels" do
  it "supports strict and non-strict numeric casts without leaking on error" do
    with_checked_pool do |pool|
      src = Arrow::Int64Array.from_nullable([1_i64, 200_i64, nil, -5_i64], pool: pool)

      same = K.cast_numeric(src, Int64, pool: pool)
      same.to_a.should eq([1_i64, 200_i64, nil, -5_i64])
      same.release

      widened = K.cast_numeric(src, Float64, pool: pool)
      widened.to_a.should eq([1.0, 200.0, nil, -5.0])
      widened.release

      expect_raises(Arrow::CastError) do
        K.cast_numeric(src, Int8, pool: pool, strict: true)
      end

      non_strict = K.cast_numeric(src, Int8, pool: pool, strict: false)
      non_strict.to_a.should eq([1_i8, nil, nil, -5_i8])
      non_strict.release

      flts = Arrow::Float64Array.from_nullable([1.5, Float64::NAN, Float64::INFINITY, -10.0, nil], pool: pool)
      expect_raises(Arrow::CastError) { K.cast_numeric(flts, Int32, pool: pool, strict: true) }
      flts_ns = K.cast_numeric(flts, Int32, pool: pool, strict: false)
      flts_ns.to_a.should eq([1_i32, nil, nil, -10_i32, nil])
      flts_ns.release
      flts.release

      src.release
    end
  end

  it "enforces exact float-to-integer bounds for Int64/UInt64 and truncation for narrower ints" do
    with_checked_pool do |pool|
      # 2^63 rounds up from Int64::MAX.to_f64 -> must NOT raise uncaught OverflowError!
      f64_i64 = Arrow::Float64Array.from_values([
        -9223372036854775808.0, # Int64::MIN (valid!)
        9223372036854775808.0,  # 2^63 (overflow!)
        9223372036854774784.0,  # largest Float64 < 2^63 (valid!)
      ], pool: pool)
      expect_raises(Arrow::CastError) { K.cast_numeric(f64_i64, Int64, pool: pool, strict: true) }
      ns_i64 = K.cast_numeric(f64_i64, Int64, pool: pool, strict: false)
      ns_i64.to_a.should eq([Int64::MIN, nil, 9223372036854774784_i64])
      ns_i64.release
      f64_i64.release

      # 2^64 rounds up from UInt64::MAX.to_f64
      f64_u64 = Arrow::Float64Array.from_values([
        0.0,
        18446744073709551616.0, # 2^64 (overflow!)
        18446744073709549568.0, # largest Float64 < 2^64 (valid!)
        -1.0,                   # negative (overflow!)
      ], pool: pool)
      expect_raises(Arrow::CastError) { K.cast_numeric(f64_u64, UInt64, pool: pool, strict: true) }
      ns_u64 = K.cast_numeric(f64_u64, UInt64, pool: pool, strict: false)
      ns_u64.to_a.should eq([0_u64, nil, 18446744073709549568_u64, nil])
      ns_u64.release
      f64_u64.release

      # Float32 exact upper bounds for Int64 / UInt64
      f32_edge = Arrow::Float32Array.from_values([9223372036854775808.0_f32, 18446744073709551616.0_f32], pool: pool)
      ns_f32_i64 = K.cast_numeric(f32_edge, Int64, pool: pool, strict: false)
      ns_f32_i64.to_a.should eq([nil, nil])
      ns_f32_i64.release
      ns_f32_u64 = K.cast_numeric(f32_edge, UInt64, pool: pool, strict: false)
      ns_f32_u64.to_a.should eq([9223372036854775808_u64, nil])
      ns_f32_u64.release
      f32_edge.release

      # Narrower int truncation: 127.9 -> 127, -128.9 -> -128, 128.0 -> nil, -129.0 -> nil
      f64_i8 = Arrow::Float64Array.from_values([127.9, -128.9, 128.0, -129.0], pool: pool)
      ns_i8 = K.cast_numeric(f64_i8, Int8, pool: pool, strict: false)
      ns_i8.to_a.should eq([127_i8, -128_i8, nil, nil])
      ns_i8.release
      f64_i8.release
    end
  end

  it "detects Float64 -> Float32 finite-to-Inf overflow and supports all widening and signed/unsigned paths" do
    with_checked_pool do |pool|
      f64 = Arrow::Float64Array.from_nullable([1.5, 1e300, Float64::INFINITY, -Float64::INFINITY, Float64::NAN, nil], pool: pool)
      expect_raises(Arrow::CastError) { K.cast_numeric(f64, Float32, pool: pool, strict: true) }
      ns_f32 = K.cast_numeric(f64, Float32, pool: pool, strict: false)
      ns_f32[0].should eq(1.5_f32)
      ns_f32[1].should be_nil
      ns_f32[2].should eq(Float32::INFINITY)
      ns_f32[3].should eq(-Float32::INFINITY)
      ns_f32[4].not_nil!.nan?.should be_true
      ns_f32[5].should be_nil
      ns_f32.release
      f64.release

      # Lossless widening fast paths
      u8 = Arrow::UInt8Array.from_values([0_u8, 255_u8], pool: pool)
      i16 = K.cast_numeric(u8, Int16, pool: pool)
      i16.to_a.should eq([0_i16, 255_i16])
      i16.release
      u16 = K.cast_numeric(u8, UInt16, pool: pool)
      u16.to_a.should eq([0_u16, 255_u16])
      u16.release
      u32 = K.cast_numeric(u8, UInt32, pool: pool)
      u32.to_a.should eq([0_u32, 255_u32])
      u32.release
      u8.release

      i64 = Arrow::Int64Array.from_values([-42_i64, 1_000_000_i64], pool: pool)
      f32_w = K.cast_numeric(i64, Float32, pool: pool)
      f32_w.to_a.should eq([-42.0_f32, 1_000_000.0_f32])
      f32_w.release

      # Signed -> Unsigned & Unsigned -> Signed direct range checks
      expect_raises(Arrow::CastError) { K.cast_numeric(i64, UInt64, pool: pool, strict: true) }
      u64_ns = K.cast_numeric(i64, UInt64, pool: pool, strict: false)
      u64_ns.to_a.should eq([nil, 1_000_000_u64])
      u64_ns.release
      i64.release

      # Strict non-null narrowing keeps validity == nil
      ok_i64 = Arrow::Int64Array.from_values([1_i64, -128_i64, 127_i64], pool: pool)
      ok_i8 = K.cast_numeric(ok_i64, Int8, pool: pool, strict: true)
      ok_i8.validity.should be_nil
      ok_i8.to_a.should eq([1_i8, -128_i8, 127_i8])
      ok_i8.release
      ok_i64.release
    end
  end

  it "handles multi-word strict/non-strict casts and exact Float64 -> Float32 IEEE overflow boundary" do
    with_checked_pool do |pool|
      # Exact IEEE-754 round-to-nearest-even boundary for Float64 -> Float32
      max_finite = 0x47EF_FFFF_EFFF_FFFF_u64.unsafe_as(Float64)
      min_overflow = 0x47EF_FFFF_F000_0000_u64.unsafe_as(Float64)
      boundary = Arrow::Float64Array.from_values([max_finite, -max_finite, min_overflow, -min_overflow, Float64::INFINITY, -Float64::INFINITY, Float64::NAN], pool: pool)
      expect_raises(Arrow::CastError) { K.cast_numeric(boundary, Float32, pool: pool, strict: true) }
      ns = K.cast_numeric(boundary, Float32, pool: pool, strict: false)
      ns[0].should eq(Float32::MAX)
      ns[1].should eq(-Float32::MAX)
      ns[2].should be_nil
      ns[3].should be_nil
      ns[4].should eq(Float32::INFINITY)
      ns[5].should eq(-Float32::INFINITY)
      ns[6].not_nil!.nan?.should be_true
      ns.release
      boundary.release

      # Multi-word (> 64) nullable Float64 -> Int64 strict & non-strict
      n = 200
      f_vals = Array(Float64?).new(n) { |i| i % 8 == 0 ? nil : (i.to_f64 * 1.5 - 50.0) }
      f_arr = Arrow::Float64Array.from_nullable(f_vals, pool: pool)
      strict_i = K.cast_numeric(f_arr, Int64, pool: pool, strict: true)
      nonstrict_i = K.cast_numeric(f_arr, Int64, pool: pool, strict: false)
      n.times do |i|
        exp = f_vals[i].try(&.to_i64)
        strict_i[i].should eq(exp)
        nonstrict_i[i].should eq(exp)
      end
      nonstrict_i.release
      strict_i.release
      f_arr.release
    end
  end
end
