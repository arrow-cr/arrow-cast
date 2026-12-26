require "./spec_helper"
require "arrow-buffer/arrow/eager_gc"

# A column that nothing else refers to may be collected while it is cast, together with
# its memory. Only optimised builds do so (`crystal spec --release`).

private module Temporary
  # Not inlined, or the caller may still have the address of the result on its stack.
  @[NoInline]
  def self.batch(pool : Arrow::MemoryPool) : Arrow::RecordBatch
    numbers = Arrow::Int64Array.from_nullable(Array(Int64?).new(300) { |i| i % 5 == 0 ? nil : i.to_i64 }, pool: pool)
    floats = Arrow::Float64Array.from_nullable(Array(Float64?).new(300) { |i| i % 7 == 0 ? nil : i / 4 }, pool: pool)
    decimals = Arrow::Decimal128Array.from_nullable(Array(Int128?).new(300) { |i| i % 5 == 0 ? nil : i.to_i128 }, 20, 2, pool: pool)
    flags = Arrow::BooleanArray.from_nullable(Array(Bool?).new(300) { |i| i % 5 == 0 ? nil : i % 3 == 0 }, pool: pool)
    texts = Arrow::Utf8ViewArray.from_nullable(Array(String?).new(300) { |i| i % 7 == 0 ? nil : "a value of some length #{i % 90}" }, pool: pool)
    columns = [numbers, floats, decimals, flags, texts] of Arrow::ColumnArray
    Arrow::RecordBatch.new(Arrow::Schema.new(columns.map_with_index { |column, i| Arrow::Field.new("c#{i}", column.data_type) }), columns)
  end

  @[NoInline]
  def self.cast(pool : Arrow::MemoryPool, column : Int32, type : Arrow::DataType) : Arrow::ColumnArray
    Arrow::Kernels.cast(batch(pool).columns[column], type, strict: false, pool: pool)
  end
end

describe "Arrow::Kernels.cast with temporary arrays" do
  5.times do |column|
    it "casts column #{column}" do
      pool = Arrow::MemoryPool.new
      types = [Arrow::DataType.int32, Arrow::DataType.float32, Arrow::DataType.decimal128(30, 4), Arrow::DataType.utf8_view, Arrow::DataType.boolean]
      types.each do |type|
        expected = begin
          Temporary.cast(pool, column, type)
        rescue Arrow::Error
          next # no such cast
        end
        Arrow::EagerGC.run { Temporary.cast(pool, column, type).value_equal?(expected).should be_true }
      end
    end
  end
end
