require "./spec_helper"

class Time::Location
  # Names in the table of the standard library, which it changes without a lock.
  def self.loaded_names_for_spec : Array(String)
    @@location_cache.keys
  end
end

private alias DT = Arrow::DataType
private alias K = Arrow::Kernels

private def text(values : Array(String?), pool) : Arrow::ColumnArray
  Arrow::Utf8ViewArray.from_nullable(values, pool: pool)
end

private def int64(values : Array(Int64?), type : DT, pool) : Arrow::ColumnArray
  raw = Arrow::Int64Array.from_nullable(values, pool: pool)
  Arrow::Int64Array.new(raw.values, raw.length, raw.validity, type)
end

# Casts and gives back the values as text; releases *array*.
private def cast_text(array : Arrow::ColumnArray, to : DT, pool, **options) : Array(String?)
  result = K.cast(array, to, pool, **options)
  result.data_type.should eq(to)
  shown = K.cast(result, DT.utf8, pool)
  shown.as(Arrow::Utf8ViewArray).to_a
ensure
  shown.try(&.release)
  result.try(&.release)
  array.release
end

private def refuses(array : Arrow::ColumnArray, to : DT, pool, message = /Cannot cast/, **options)
  expect_raises(Arrow::CastError, message) { K.cast(array, to, pool, **options) }
  array.release
end

private S  = Arrow::TimeUnit::Second
private MS = Arrow::TimeUnit::Millisecond
private NS = Arrow::TimeUnit::Nanosecond

describe "Arrow::Kernels.cast" do
  it "parses numbers strictly and names the row that fails" do
    with_checked_pool do |pool|
      values = ["12", "-7", "0xFF", "+1", " 1", "1.5", "128", "", nil] of String?
      cast_text(text(values, pool), DT.int8, pool, strict: false).should eq(["12", "-7", "-1", nil, nil, nil, nil, nil, nil])
      refuses(text(["1", nil, "300"], pool), DT.uint8, pool, /"300" of type Utf8View to UInt8 at row 2/)

      floats = ["1.5", "-.5", "1e3", "inf", "-Infinity", "NaN", "1e400", "1e-400", "0.1", "9007199254740993", ".", "1e", "1_0"] of String?
      cast_text(text(floats, pool), DT.float64, pool, strict: false).should eq(
        ["1.5", "-0.5", "1000", "inf", "-inf", "nan", "inf", "0", "0.1", "9.007199254740992e+15", nil, nil, nil])
      cast_text(text(["true", "FALSE", "1", "0", "t", "2"] of String?, pool), DT.boolean, pool, strict: false).should eq(
        ["true", "false", "true", "false", nil, nil])
    end
  end

  it "writes the shortest text that reads back as the same number" do
    with_checked_pool do |pool|
      values = [0.1, 1.0, -0.0, 1e-6, 1e-7, 123456789.0, 1e10, 1.5e300, 5e-324, Float64::NAN, -Float64::INFINITY]
      shown = ["0.1", "1", "-0", "0.000001", "1e-7", "123456789", "1e+10", "1.5e+300", "5e-324", "nan", "-inf"]
      cast_text(Arrow::Float64Array.from_values(values, pool: pool), DT.utf8, pool).should eq(shown)
      cast_text(Arrow::Float32Array.from_values([0.1_f32, 16777216_f32], pool: pool), DT.utf8, pool).should eq(["0.1", "16777216"])
    end
  end

  it "converts between numbers without losing anything unless told to truncate" do
    with_checked_pool do |pool|
      floats = -> { Arrow::Float64Array.from_values([1.0, -1.5, 300.0, Float64::NAN], pool: pool) }
      cast_text(floats.call, DT.int8, pool, strict: false).should eq(["1", nil, nil, nil])
      cast_text(floats.call, DT.int8, pool, strict: false, truncate: true).should eq(["1", "-1", nil, nil])
      ints = -> { Arrow::Int64Array.from_values([2_i64**53, 2_i64**53 + 1, 2_i64**60, Int64::MAX], pool: pool) }
      cast_text(ints.call, DT.float64, pool, strict: false).should eq(["9.007199254740992e+15", nil, "1.152921504606847e+18", nil])
      ints.call.tap { |array| K.cast(array, DT.float64, pool, truncate: true).release }.release
      cast_text(floats.call, DT.boolean, pool).should eq(["true"] * 4)
      cast_text(Arrow::BooleanArray.from_nullable([true, false, nil], pool: pool), DT.decimal128(3, 1), pool).should eq(["1.0", "0.0", nil])
    end
  end

  it "rescales decimals exactly and rounds floats half to even" do
    with_checked_pool do |pool|
      decimals = -> { Arrow::Decimal128Array.from_nullable([155_i128, -150_i128, 99_999_i128, nil], 5, 2, pool: pool) }
      cast_text(decimals.call, DT.decimal128(4, 1), pool, strict: false).should eq([nil, "-1.5", nil, nil])
      cast_text(decimals.call, DT.decimal128(4, 1), pool, truncate: true).should eq(["1.5", "-1.5", "999.9", nil])
      cast_text(decimals.call, DT.decimal128(5, 4), pool, strict: false).should eq(["1.5500", "-1.5000", nil, nil])
      cast_text(decimals.call, DT.int16, pool, truncate: true).should eq(["1", "-1", "999", nil])
      cast_text(decimals.call, DT.float64, pool).should eq(["1.55", "-1.5", "999.99", nil])

      # 1.005 and 2.675 are a little smaller in binary, 0.125 is a tie.
      floats = Arrow::Float64Array.from_values([1.005, 2.675, 0.125, -0.375, 1e30, Float64::INFINITY], pool: pool)
      cast_text(floats, DT.decimal128(10, 2), pool, strict: false).should eq(["1.00", "2.67", "0.12", "-0.38", nil, nil])
      large = Arrow::Float64Array.from_values([1e30, 1.5e15], pool: pool)
      cast_text(large, DT.decimal128(20, -15), pool).should eq(["1" + "0" * 30, "2" + "0" * 15])
      cast_text(text(["1e2", "-1.230", "0.001", "1000", "1.2.3"], pool), DT.decimal128(5, 2), pool, strict: false).should eq(["100.00", "-1.23", nil, nil, nil])
    end
  end

  it "converts units of time exactly or not at all" do
    with_checked_pool do |pool|
      millis = -> { int64([1500_i64, -1500_i64, 2000_i64, nil], DT.timestamp(MS), pool) }
      cast_text(millis.call, DT.timestamp(S), pool, strict: false).should eq([nil, nil, "1970-01-01 00:00:02", nil])
      cast_text(millis.call, DT.timestamp(S), pool, truncate: true).should eq(["1970-01-01 00:00:01", "1969-12-31 23:59:59", "1970-01-01 00:00:02", nil])
      refuses(int64([Int64::MAX // 1000], DT.timestamp(S), pool), DT.timestamp(NS), pool)
      cast_text(int64([-1_i64, 86_400_i64], DT.timestamp(S), pool), DT.date32, pool).should eq(["1969-12-31", "1970-01-02"])
      cast_text(int64([3_i64], DT.duration(S), pool), DT.duration(MS), pool).should eq(["3000"])
      array = int64([3_i64], DT.duration(S), pool)
      expect_raises(Arrow::TypeError) { K.cast(array, DT.timestamp(S), pool, strict: false) }
      array.release
    end
  end

  {% if flag?(:execution_context) %}
    it "finds the offsets of a time zone in contexts that run in parallel" do
      zone = DT.timestamp(S, "America/New_York")
      # Summer time, winter time, and the years before the zone had one.
      instants = {1_625_000_000_i64, 1_610_000_000_i64, 0_i64}
      days = {"2021-06-29 16:53:20-0400", "2021-01-07 01:13:20-0500", "1969-12-31 19:00:00-0500"}
      # Reads the file of the zone, which all of them share from then on.
      cast_text(int64([0_i64], zone, Arrow::MemoryPool.default), DT.utf8, Arrow::MemoryPool.default).should eq([days[2]])
      context = Fiber::ExecutionContext::Parallel.new("zones", maximum: 3)
      wrong = Channel(Int32).new(3)
      3.times do |k|
        context.spawn do
          input = Array(Int64?).new(200_000, instants[k])
          array = int64(input, zone, Arrow::MemoryPool.default)
          result = K.cast(array, DT.utf8).as(Arrow::Utf8ViewArray)
          wrong.send(result.to_a.count { |shown| shown != days[k] })
          {result, array}.each(&.release)
        end
      end
      Array.new(3) { wrong.receive }.should eq([0, 0, 0])
    end
  {% end %}

  it "leaves the unguarded table of time zones of the standard library alone" do
    with_checked_pool do |pool|
      zone = DT.timestamp(S, "Asia/Kathmandu")
      cast_text(int64([1_600_000_000_i64], zone, pool), DT.utf8, pool).should eq(["2020-09-13 18:11:40+0545"])
      Time::Location.loaded_names_for_spec.should_not contain("Asia/Kathmandu")
    end
  end

  it "uses the time zone for text and dates" do
    with_checked_pool do |pool|
      ny = DT.timestamp(S, "America/New_York")
      # Before and after the change to summer time on 2021-03-14.
      instants = [1_615_705_199_i64, 1_615_705_200_i64, 0_i64] of Int64?
      shown = ["2021-03-14 01:59:59-0500", "2021-03-14 03:00:00-0400", "1969-12-31 19:00:00-0500"]
      cast_text(int64(instants, ny, pool), DT.utf8, pool).should eq(shown)
      cast_text(int64(instants, ny, pool), DT.date32, pool).should eq(["2021-03-14", "2021-03-14", "1969-12-31"])
      cast_text(int64([0_i64], DT.timestamp(MS, "UTC"), pool), DT.utf8, pool).should eq(["1970-01-01 00:00:00.000Z"])
      cast_text(int64([0_i64], DT.timestamp(S, "+05:30"), pool), DT.utf8, pool).should eq(["1970-01-01 05:30:00+0530"])
      # The label changes, the instant does not.
      cast_text(int64([0_i64], DT.timestamp(S), pool), ny, pool).should eq(["1969-12-31 19:00:00-0500"])

      back = K.cast(array = text(shown.map(&.as(String?)), pool), ny, pool).as(Arrow::Int64Array)
      back.to_a.should eq(instants)
      back.release
      array.release
      refuses(text(["2021-01-01 00:00:00"], pool), ny, pool)
      refuses(text(["2021-01-01 00:00:00Z"], pool), DT.timestamp(S), pool)
      refuses(int64([0_i64], DT.timestamp(S, "Mars/Phobos"), pool), DT.utf8, pool, /time zone/)
      refuses(int64([0_i64], DT.timestamp(S, "../../etc/passwd"), pool), DT.utf8, pool, /time zone/)
      # The far ends of the range.
      cast_text(int64([Int64::MIN, Int64::MAX], ny, pool), DT.utf8, pool)[1].should eq("292277026596-12-04 10:30:07-0500")
    end
  end

  it "accepts ISO dates and times only" do
    with_checked_pool do |pool|
      dates = ["2020-02-29", "2021-02-29", "2021-2-03", "2021-13-01", "0001-01-01", "-0001-12-31", "12021-01-01", "2021-01-01 "] of String?
      cast_text(text(dates, pool), DT.date32, pool, strict: false).should eq(["2020-02-29", nil, nil, nil, "0001-01-01", "-0001-12-31", "12021-01-01", nil])
      times = ["2021-01-02", "2021-01-02T03", "2021-01-02 03:04", "2021-01-02 03:04:05.5", "2021-01-02 03:04:05.1234", "2021-01-02 24:00:00", "2021-01-02 23:59:60", "2021-01-02T"] of String?
      cast_text(text(times, pool), DT.timestamp(MS), pool, strict: false).should eq(
        ["2021-01-02 00:00:00.000", "2021-01-02 03:00:00.000", "2021-01-02 03:04:00.000", "2021-01-02 03:04:05.500", nil, nil, nil, nil])
    end
  end

  it "reads and writes intervals as ISO 8601 durations" do
    with_checked_pool do |pool|
      type = DT.interval(Arrow::IntervalUnit::MonthDayNano)
      values = ["P1Y2M3DT4H5M6.7S", "P-1M2DT-0.000000001S", "PT0S", "-P1W", "P1D2M", "P", "PT", "1D"] of String?
      cast_text(text(values, pool), type, pool, strict: false).should eq(["P1Y2M3DT4H5M6.7S", "P-1M2DT-0.000000001S", "PT0S", "P-7D", nil, nil, nil, nil])
      days = K.cast(array = text(["P2DT1.5S", "P1M"], pool), DT.interval(Arrow::IntervalUnit::DayTime), pool, strict: false)
      days.as(Arrow::IntervalArray).day_time_at(0).should eq(Arrow::IntervalDayTime.new(2, 1500))
      days.null?(1).should be_true
      days.release
      array.release
    end
  end

  it "validates UTF-8 and shares the bytes of strings" do
    with_checked_pool do |pool|
      bytes = -> { Arrow::BinaryViewArray.from_nullable([Bytes[0xC3, 0xA9], Bytes[0xC3], nil, "a long value that is not inline".to_slice], pool: pool) }
      cast_text(bytes.call, DT.utf8, pool, strict: false).should eq(["é", nil, nil, "a long value that is not inline"])
      refuses(bytes.call, DT.utf8, pool, /at row 1/)
      cast_text(text(["42", "x"], pool), DT.binary_view, pool).should eq(["42", "x"])
      cast_text(Arrow::BinaryViewArray.from_values(["42".to_slice], pool: pool), DT.int32, pool).should eq(["42"])
    end
  end

  it "encodes, decodes and converts dictionaries" do
    with_checked_pool do |pool|
      type = DT.dictionary(DT.int32, DT.int64)
      encoded = K.cast(array = text(["7", "x", nil, "7", "8"], pool), type, pool, strict: false).as(Arrow::DictionaryArray)
      encoded.values.length.should eq(2)
      encoded.null_count.should eq(2)
      array.release
      cast_text(encoded.retain, DT.utf8, pool).should eq(["7", nil, nil, "7", "8"])
      cast_text(encoded, DT.dictionary(DT.int32, DT.float64), pool).should eq(["7", nil, nil, "7", "8"])

      # A value that no row uses does not fail the cast.
      words = Arrow::DictionaryArray.new(Arrow::Int32Array.from_values([0, 0], pool: pool), text(["1", "x"], pool))
      cast_text(words, DT.int32, pool).should eq(["1", "1"])
      many = text(Array(String?).new(129, &.to_s), pool)
      refuses(many, DT.dictionary(DT.int8, DT.utf8), pool, /index type/, strict: false)
    end
  end

  it "converts nested values, by field name for structs" do
    with_checked_pool do |pool|
      json = %({"a":1,"b":[1.5,null],"m":{"k":"v"}})
      type = DT.struct_type([{"a", DT.int8}, {"b", DT.list(DT.float64)}, {"m", DT.map(DT.utf8, DT.utf8)}])
      rows = K.cast(array = text([json, nil, "null"], pool), type, pool, strict: false)
      array.release
      rows.null_count.should eq(2)
      other = DT.struct_type([{"b", DT.list(DT.utf8)}, {"new", DT.date32}, {"a", DT.decimal128(3, 1)}])
      cast_text(rows.retain, other, pool).should eq([%({"b":["1.5",null],"new":null,"a":1.0}), nil, nil])
      cast_text(rows, DT.utf8, pool).should eq([json, nil, nil])

      lists = -> { K.cast(array = text(["[1,300]", "[2]"], pool), DT.list(DT.int32), pool).tap { array.release } }
      cast_text(lists.call, DT.list(DT.uint8), pool, strict: false).should eq(["[1,null]", "[2]"])
      refuses(lists.call, DT.list(DT.uint8), pool, /at row 0/)
      # Lists of pairs and maps are the same thing.
      map = K.cast(array = text([%({"x":1})], pool), DT.map(DT.utf8, DT.int32), pool)
      array.release
      cast_text(map, DT.list(DT.struct_type([{"key", DT.utf8}, {"value", DT.int64}])), pool).should eq([%([{"key":"x","value":1}])])
    end
  end

  it "rejects malformed JSON for nested types" do
    with_checked_pool do |pool|
      bad = ["[", "[1", "[1,", "[1,]", "[1]]", "[1] 2", "{", "1", "", "[1:2]", "[}", "[" * 10_000, "[\"\\", "[nul"] of String?
      cast_text(text(bad, pool), DT.list(DT.int32), pool, strict: false).should eq([nil] * bad.size)
      type = DT.struct_type([{"a", DT.int32}])
      rows = ["{", %({"a"), %({"a":}), %({"a":1,"a":2}), %({"a":1,"b":2}), %({"a":"x"}), %({"a":[]}), "{}"] of String?
      cast_text(text(rows, pool), type, pool, strict: false).should eq([nil, nil, nil, nil, nil, nil, nil, %({"a":null})])
      cast_text(text([%({"a":1,"b":2})], pool), type, pool, truncate: true).should eq([%({"a":1})])
    end
  end

  it "keeps constant and all-null columns cheap" do
    with_checked_pool do |pool|
      constant = Arrow::ConstantArray.new(text(["5"], pool), 1_000_000)
      result = K.cast(constant, DT.int32, pool)
      result.should be_a(Arrow::ConstantArray)
      result.length.should eq(1_000_000)
      result.release
      constant.release
      [DT.int32, DT.float32, DT.date32, DT.timestamp(Arrow::TimeUnit::Second, "UTC"), DT.decimal128(9, 2), DT.utf8, DT.binary_view, DT.interval(Arrow::IntervalUnit::DayTime), DT.boolean, DT.list(DT.utf8), DT.struct_type([{"a", DT.int8}]), DT.dictionary(DT.int32, DT.utf8)].each do |type|
        nulls = K.cast(Arrow::NullColumnArray.new(3), type, pool)
        nulls.data_type.should eq(type)
        nulls.release
        cast_text(Arrow::NullColumnArray.new(3), type, pool).should eq([nil, nil, nil])
      end
      refuses(text(["x", nil], pool), DT.null, pool)
    end
  end
end

describe "Arrow::Kernels.cast without enough memory" do
  it "releases a dictionary whose bitmaps cannot be combined" do
    pool = Arrow::MemoryPool.new(limit_bytes: 8192_i64)
    keys = Arrow::Int32Array.from_nullable((0...600).map { |i| i % 3 == 0 ? nil : i % 2 }, pool: pool)
    column = Arrow::DictionaryArray.new(keys, Arrow::Int64Array.from_values([5_i64, 7_i64], pool: pool))
    used = pool.used_bytes
    with_checked_pool do |target|
      # Leaves no room for the combined bitmap, which goes to the pool of the keys.
      pool.reserve(8192_i64 - used)
      expect_raises(Arrow::MemoryLimitError) { K.cast(column, DT.dictionary(DT.int32, DT.utf8), target) }
      pool.unreserve(8192_i64 - used)
      target.used_bytes.should eq(0)
    end
    column.release
    pool.used_bytes.should eq(0)
  end
end
