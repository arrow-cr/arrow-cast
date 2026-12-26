require "./spec_helper"

private alias DT = Arrow::DataType
private alias K = Arrow::Kernels
private alias Unit = Arrow::TimeUnit

private def text(values : Array(String?), pool) : Arrow::ColumnArray
  Arrow::Utf8ViewArray.from_nullable(values, pool: pool)
end

private def column(values : Array(String?), type : DT, pool) : Arrow::ColumnArray
  source = text(values, pool)
  K.cast(source, type, pool)
ensure
  source.try(&.release)
end

private def shown(array : Arrow::ColumnArray, pool) : Array(String?)
  shown = K.cast(array, DT.utf8, pool)
  (0...shown.length).map { |i| shown.null?(i) ? nil : shown.as(Arrow::Utf8ViewArray)[i] }
ensure
  shown.try(&.release)
end

# Parses *values* as *from*, casts them to *to* and gives the text of the results.
private def cast(values : Array(String?), from : DT, to : DT, pool, **options) : Array(String?)
  source = column(values, from, pool)
  result = K.cast(source, to, pool, **options)
  result.data_type.should eq(to)
  result.validate!(values: true)
  shown(result, pool)
ensure
  source.try(&.release)
  result.try(&.release)
end

private def lost(values : Array(String?), from : DT, to : DT, pool)
  expect_raises(Arrow::CastError) { cast(values, from, to, pool) }
end

private DECIMALS = [DT.decimal32(9, 2), DT.decimal64(18, 2), DT.decimal128(38, 2), DT.decimal256(76, 2)]
private LISTS    = [DT.list(DT.int32), DT.list_view(DT.int32)]

describe "Arrow::Kernels.cast of logical types" do
  it "keeps the value of decimals of every width" do
    with_checked_pool do |pool|
      DECIMALS.each do |from|
        cast(["1.50", "-2.00", nil], from, DT.float64, pool).should eq(["1.5", "-2", nil])
        cast(["1.50", "-2.00", nil], from, DT.float16, pool).should eq(["1.5", "-2", nil])
        cast(["1.50", "-2.00", nil], from, DT.int8, pool, strict: false).should eq([nil, "-2", nil])
        cast(["1.50", "-2.00", nil], from, DT.int8, pool, truncate: true).should eq(["1", "-2", nil])
        cast(["0.00", "0.01"] of String?, from, DT.boolean, pool).should eq(["false", "true"])
        lost(["1.50"] of String?, from, DT.int64, pool)
        DECIMALS.each { |to| cast(["1.50", "-1234567.89", nil], from, to, pool).should eq(["1.50", "-1234567.89", nil]) }
        cast(["2", "-7"] of String?, DT.int16, from, pool).should eq(["2.00", "-7.00"])
        cast(["2.125", "-0.5"] of String?, DT.float16, from, pool).should eq(["2.12", "-0.50"])
      end
    end
  end

  it "rescales across every scale a decimal can have" do
    with_checked_pool do |pool|
      cast(["1" + "0" * 100] of String?, DT.decimal256(1, -100), DT.decimal256(76, -30), pool).should eq(["1" + "0" * 100])
      cast(["1e-120"] of String?, DT.decimal256(9, 127), DT.decimal128(38, 125), pool).should eq(["0." + "0" * 119 + "100000"])
      cast(["3e-120"] of String?, DT.decimal256(9, 127), DT.float64, pool).should eq(["3e-120"])
      cast(["3e-120"] of String?, DT.float64, DT.decimal256(9, 127), pool).should eq(["0." + "0" * 119 + "30000000"])
      cast(["3e120"] of String?, DT.float64, DT.decimal32(3, -119), pool).should eq(["3" + "0" * 120])
      # Digits that do not fit in the new type are lost.
      lost(["1" + "0" * 100] of String?, DT.decimal256(1, -100), DT.decimal256(76, -20), pool)
      cast(["12345"] of String?, DT.decimal128(5, 0), DT.decimal32(3, -2), pool, truncate: true).should eq(["12300"])
      lost(["12345"] of String?, DT.decimal128(5, 0), DT.decimal32(3, -2), pool)
    end
  end

  it "does not turn a decimal that a float cannot hold into zero or infinity" do
    with_checked_pool do |pool|
      large = "9" * 60 + ".5"
      lost([large] of String?, DT.decimal256(61, 1), DT.float32, pool)
      lost([large] of String?, DT.decimal256(61, 1), DT.float16, pool)
      cast([large] of String?, DT.decimal256(61, 1), DT.float64, pool).should eq(["1e+60"])
      cast(["-1e-53"] of String?, DT.decimal256(48, 53), DT.float32, pool).should eq(["-0"])
    end
  end

  it "notices unsigned integers that a float has to round" do
    with_checked_pool do |pool|
      values = ["18446744073709551615", "18446744073709551614", "16777216", "9007199254740993"] of String?
      cast(values, DT.uint64, DT.float32, pool, strict: false).should eq([nil, nil, "16777216", nil])
      cast(values, DT.uint64, DT.float64, pool, strict: false).should eq([nil, nil, "16777216", nil])
    end
  end

  it "reads long digit strings as floats" do
    with_checked_pool do |pool|
      column(["1" + "0" * 45, "-" + "9" * 39, "0" * 50 + "7"] of String?, DT.float32, pool).tap do |floats|
        shown(floats, pool).should eq(["inf", "-inf", "7"])
      end.release
    end
  end

  it "rounds to Float16 once and writes its shortest text" do
    with_checked_pool do |pool|
      column(["0.1", "65504", "65520", "-inf", "nan", "2.98e-8", "2049", "2051", "1.00048828125000001"] of String?, DT.float16, pool).tap do |halves|
        shown(halves, pool).should eq(["0.1", "65500", "inf", "-inf", "nan", "0", "2048", "2052", "1.001"])
      end.release
      cast(["0.5", "0.1", "70000", "nan"] of String?, DT.float64, DT.float16, pool, truncate: true, strict: false).should eq(["0.5", "0.1", nil, "nan"])
      cast(["2.5", "-1"] of String?, DT.float16, DT.int32, pool, strict: false).should eq([nil, "-1"])
      cast(["2049", "2048"] of String?, DT.int32, DT.float16, pool, strict: false).should eq([nil, "2048"])
    end
  end

  it "reads, writes and rescales times of day" do
    with_checked_pool do |pool|
      column(["23:59:59.999", "00:00", "7:5", "12:00:60", "24:00:00", "12:30:15.5"] of String?, DT.utf8, pool).tap do |source|
        times = K.cast(source, DT.time32(Unit::Millisecond), pool, strict: false)
        shown(times, pool).should eq(["23:59:59.999", "00:00:00.000", nil, nil, nil, "12:30:15.500"])
        times.release
      end.release
      cast(["12:30:15.5"] of String?, DT.time32(Unit::Millisecond), DT.time64(Unit::Nanosecond), pool).should eq(["12:30:15.500000000"])
      cast(["12:30:15.5"] of String?, DT.time64(Unit::Microsecond), DT.time32(Unit::Second), pool, truncate: true).should eq(["12:30:15"])
      lost(["12:30:15.5"] of String?, DT.time64(Unit::Microsecond), DT.time32(Unit::Second), pool)
      cast(["86399", "86400", "-1"] of String?, DT.int32, DT.time32(Unit::Second), pool, strict: false).should eq(["23:59:59", nil, nil])
      cast(["00:01:00"] of String?, DT.time32(Unit::Second), DT.int64, pool).should eq(["60"])
    end
  end

  it "takes dates and times from timestamps before and after 1970" do
    with_checked_pool do |pool|
      stamps = ["1969-12-31 23:59:59.5", "2024-02-29 01:02:03", nil]
      from = DT.timestamp(Unit::Millisecond)
      cast(stamps, from, DT.date32, pool).should eq(["1969-12-31", "2024-02-29", nil])
      cast(stamps, from, DT.date64, pool).should eq(["1969-12-31", "2024-02-29", nil])
      cast(stamps, from, DT.time64(Unit::Microsecond), pool).should eq(["23:59:59.500000", "01:02:03.000000", nil])
      cast(stamps, from, DT.time32(Unit::Second), pool, strict: false).should eq([nil, "01:02:03", nil])
      cast(["2024-02-29", "1969-12-31"] of String?, DT.date64, DT.int64, pool).should eq(["1709164800000", "-86400000"])
      cast(["2024-02-29"] of String?, DT.date32, DT.date64, pool).should eq(["2024-02-29"])
      cast(["86400000", "1"] of String?, DT.int64, DT.date64, pool, strict: false).should eq(["1970-01-02", nil])
      cast(["-1"] of String?, DT.int64, DT.date64, pool, truncate: true).should eq(["1969-12-31"])
      # Far beyond the dates that 32 bits can hold, and beyond 2^53 seconds.
      cast(["9223372036854775807", "-9223372036854775808", "0"] of String?, DT.int64, DT.timestamp(Unit::Second), pool).size.should eq(3)
      source = Arrow::Int64Array.from_values([Int64::MAX, Int64::MIN, -1_i64], pool: pool)
      seconds = K.cast(source, DT.timestamp(Unit::Second), pool)
      days = K.cast(seconds, DT.date32, pool, strict: false)
      shown(days, pool).should eq([nil, nil, "1969-12-31"])
      {days, seconds, source}.each(&.release)
    end
  end

  it "shifts to the wall clock of a zone" do
    with_checked_pool do |pool|
      source = column(["2024-02-29 23:30:00"] of String?, DT.timestamp(Unit::Second), pool)
      raw = source.as(Arrow::Int64Array)
      zoned = Arrow::Int64Array.new(raw.values.retain, 1, nil, DT.timestamp(Unit::Second, "+02:00"))
      {DT.date32 => "2024-03-01", DT.date64 => "2024-03-01", DT.time32(Unit::Second) => "01:30:00"}.each do |to, expected|
        result = K.cast(zoned, to, pool)
        shown(result, pool).should eq([expected])
        result.release
      end
      {zoned, source}.each(&.release)
    end
  end

  it "converts between fixed-size binary, binary and text" do
    with_checked_pool do |pool|
      cast(["abc", "xyz", nil], DT.fixed_size_binary(3), DT.binary_view, pool).should eq(["abc", "xyz", nil])
      cast(["abc", "ab", nil], DT.binary_view, DT.fixed_size_binary(3), pool, strict: false).should eq(["abc", nil, nil])
      lost(["abc"] of String?, DT.fixed_size_binary(3), DT.fixed_size_binary(2), pool)
    end
  end

  it "keeps text apart from bytes that are not UTF-8, inline or not" do
    with_checked_pool do |pool|
      good = "é" * 20
      cells = Array(Bytes).new(1500) { |i| (i % 7 == 3 ? good : "row #{i}").to_slice }
      cells[1200] = Bytes[0x61, 0xFF]
      cells[1300] = Bytes.new(40, 0x80_u8)
      source = Arrow::BinaryViewArray.from_values(cells, pool: pool)
      result = K.cast(source, DT.utf8, pool, strict: false).as(Arrow::Utf8ViewArray)
      (0...1500).select { |i| result.null?(i) }.should eq([1200, 1300])
      result[3].should eq(good)
      result[1499].should eq("row 1499")
      {result, source}.each(&.release)
    end
  end

  it "casts among list layouts" do
    with_checked_pool do |pool|
      LISTS.each do |from|
        cast(["[1,2]", "[]", "[null]", nil], from, DT.list_view(DT.utf8), pool).should eq([%(["1","2"]), "[]", "[null]", nil])
        cast(["[1,2]", "[]", "[3,4]", nil], from, DT.fixed_size_list(DT.int64, 2), pool, strict: false).should eq(["[1,2]", nil, "[3,4]", nil])
        lost(["[1,2,3]"] of String?, from, DT.fixed_size_list(DT.int32, 2), pool)
        cast(["[1,2]", nil, "[3,4]"], DT.fixed_size_list(DT.int32, 2), from, pool).should eq(["[1,2]", nil, "[3,4]"])
      end
      pairs = DT.list_view(DT.struct_type([Arrow::Field.new("a", DT.utf8), Arrow::Field.new("b", DT.int32)]))
      cast([%([{"a":"x","b":1}]), nil], pairs, DT.map(DT.utf8, DT.int64), pool).should eq([%({"x":1}), nil])
    end
  end

  it "makes a map null when a key has no counterpart" do
    with_checked_pool do |pool|
      maps = [%({"1":10,"x":20}), %({"2":30}), nil, %({})]
      cast(maps, DT.map(DT.utf8, DT.int32), DT.map(DT.int8, DT.int32), pool, strict: false).should eq([nil, %({"2":30}), nil, "{}"])
      lost(maps, DT.map(DT.utf8, DT.int32), DT.map(DT.int8, DT.int32), pool)
      # A key under a null map does not matter.
      source = column([%({"x":20}), %({"2":30})] of String?, DT.map(DT.utf8, DT.int32), pool).as(Arrow::MapArray)
      hidden = Arrow::MapArray.new(source.offsets.retain, source.entries.retain, 2,
        Arrow::ValidityBitmap.from_bools([false, true], pool: pool), source.offset, source.data_type)
      result = K.cast(hidden, DT.map(DT.int8, DT.int32), pool)
      result.validate!(values: true)
      shown(result, pool).should eq([nil, %({"2":30})])
      {result, hidden, source}.each(&.release)
    end
  end

  it "casts the members of unions" do
    with_checked_pool do |pool|
      ints = Arrow::Int32Array.from_nullable([1, nil, 300], pool: pool)
      words = text(["5", "x", nil], pool)
      type = DT.union([Arrow::Field.new("i", DT.int32), Arrow::Field.new("s", DT.utf8)], Arrow::UnionMode::Dense, [4_i8, 9_i8])
      ids = Arrow::AlignedBuffer.from_bytes(Slice[4_i8, 9_i8, 4_i8, 9_i8, 4_i8, 9_i8].to_unsafe_bytes, pool: pool)
      offsets = Arrow::AlignedBuffer.from_bytes(Slice[0, 0, 1, 1, 2, 2].to_unsafe_bytes, pool: pool)
      union = Arrow::UnionArray.new(ids, [ints, words] of Arrow::ColumnArray, 6, type, offsets)
      shown(union, pool).should eq(["1", "5", nil, "x", "300", nil])

      plain = K.cast(union, DT.int16, pool, strict: false)
      shown(plain, pool).should eq(["1", "5", nil, nil, "300", nil])
      expect_raises(Arrow::CastError, /row 3/) { K.cast(union, DT.int16, pool) }

      # Members belong together by type id, in any order and either layout.
      sparse = DT.union([Arrow::Field.new("s", DT.utf8), Arrow::Field.new("i", DT.decimal128(9, 1))], Arrow::UnionMode::Sparse, [9_i8, 4_i8])
      other = K.cast(union, sparse, pool)
      other.data_type.should eq(sparse)
      other.validate!(values: true)
      shown(other, pool).should eq(["1.0", "5", nil, "x", "300.0", nil])
      back = K.cast(other, type, pool)
      shown(back, pool).should eq(["1", "5", nil, "x", "300", nil])
      {back, other, plain, union}.each(&.release)
    end
  end

  it "encodes and decodes runs" do
    with_checked_pool do |pool|
      values = ["1", "1", nil, nil, "2", "1"]
      {DT.int16, DT.int32, DT.int64}.each do |ends|
        type = DT.run_end_encoded(DT.int64, ends)
        source = column(values, DT.int32, pool)
        runs = K.cast(source, type, pool).as(Arrow::RunEndEncodedArray)
        runs.data_type.should eq(type)
        runs.values.length.should eq(4)
        shown(runs, pool).should eq(values)
        part = runs.slice(1, 3)
        plain = K.cast(part, DT.decimal64(5, 1), pool)
        shown(plain, pool).should eq(["1.0", nil, nil])
        {plain, part, runs, source}.each(&.release)
      end
    end
  end

  it "casts decimals and Float16 in cast_numeric by value" do
    with_checked_pool do |pool|
      decimals = column(["1.50", "-200.00", nil], DT.decimal64(18, 2), pool).as(Arrow::Int64Array)
      floats = K.cast_numeric(decimals, Float64, pool)
      floats.to_a.should eq([1.5, -200.0, nil])
      bytes = K.cast_numeric(decimals, Int8, pool, strict: false)
      bytes.null?(1).should be_true
      halves = K.cast_numeric(floats, Arrow::Float16, pool)
      halves.to_a.should eq([Arrow::Float16.new(1.5), Arrow::Float16.new(-200), nil])
      {halves, bytes, floats, decimals}.each(&.release)
    end
  end

  it "reads decimals of every length" do
    with_checked_pool do |pool|
      {DT.decimal128(38, 0) => 38, DT.decimal256(76, 0) => 76}.each do |type, precision|
        digits = Array(String?).new(precision) { |i| (("1234567890" * 8)[0, i + 1]) }
        cast(digits, DT.utf8, type, pool).should eq(digits)
        negative = digits.map { |digit| "-#{digit}".as(String?) }
        cast(negative, DT.utf8, type, pool).should eq(negative)
        # The exponent adds the zeros that fill the precision.
        padded = digits.map_with_index { |digit, i| "#{digit}e#{precision - i - 1}".as(String?) }
        cast(padded, DT.utf8, type, pool).should eq(digits.map { |digit| digit.not_nil!.ljust(precision, '0').as(String?) })
        # One digit more than fits.
        cast(["1" * (precision + 1), "1e#{precision}", "0e#{precision}"] of String?, DT.utf8, type, pool, strict: false).should eq([nil, nil, "0"])
      end
    end
  end

  it "takes the metadata of children from the target type" do
    with_checked_pool do |pool|
      field = Arrow::Field.new("item", DT.utf8, metadata: {"ARROW:extension:name" => "label"})
      {
        DT.list(DT.utf8)                => DT.list(field),
        DT.dictionary(DT.int8, DT.utf8) => DT.dictionary(DT.int8, field),
        DT.run_end_encoded(DT.utf8)     => DT.run_end_encoded(field.with_name("values")),
      }.each do |plain, labelled|
        source = column([%(["a","b"]), nil, "[]"], plain, pool)
        {source, text([%(["a","b"]), nil, "[]"], pool)}.each do |from|
          result = K.cast(from, labelled, pool)
          result.data_type.equals_with_metadata?(labelled).should be_true
          result.release
          back = K.cast(from, plain, pool)
          back.data_type.equals_with_metadata?(plain).should be_true
          back.release
          from.release
        end
      end
    end
  end
end
