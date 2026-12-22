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
end
