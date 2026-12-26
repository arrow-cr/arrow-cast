require "json"
require "base64"
require "arrow-select"
require "./text"
require "./decimal_math"

module Arrow
  # Converts whole columns. Values that cannot be converted become null and are noted
  # in `failed?`; `Kernels.cast` turns them into an error in strict mode.
  # :nodoc:
  class Caster
    # Whether any value, used or not, could not be converted.
    getter? failed = false

    def initialize(@pool : MemoryPool, @truncate : Bool)
      @zones = {} of String => CastText::Zone
    end

    def convert(array : ColumnArray, to : DataType) : ColumnArray
      from = array.data_type
      if from == to
        # Equal types may still differ in the metadata of their children.
        return from.equals_with_metadata?(to) ? array.retain : array.with_data_type(to)
      end
      return convert_runs(array, to) if to.run_end_encoded?
      case array
      when ConstantArray
        return using(convert(array.value, to)) { |value| ConstantArray.new(value.retain, array.length) }
      when NullColumnArray
        return nulls(to, array.length)
      when DictionaryArray
        return to.dictionary? ? convert_dictionary(array, to) : decode_dictionary(array, to)
      when RunEndEncodedArray
        return decode_runs(array, to)
      when UnionArray
        return to.union? ? convert_union(array, to) : pick_members(array, to)
      end
      unsupported(from, to) if to.union?
      return drop_values(array) if to.null?
      return encode_dictionary(array, to) if to.dictionary?

      case array
      when Utf8ViewArray
        from_text(array, to, json: false)
      when BinaryViewArray
        return binary_to_text(array) if to.string?
        to.fixed_size_binary? ? binary_to_fixed_size(array, to) : via(array, DataType.utf8, to)
      when FixedSizeBinaryArray
        case to
        when .binary? then fixed_size_to_binary(array)
        when .string? then via(array, DataType.binary_view, to)
        else               via(array, DataType.utf8, to)
        end
      when ListArray, ListViewArray, FixedSizeListArray, MapArray, StructArray
        return via(array, DataType.utf8, to) if to.binary?
        to.string? ? nested_to_text(array) : convert_nested(array, to)
      else
        return to_text(array) if to.string?
        return via(array, DataType.utf8, to) if to.binary?
        convert_scalar(array, to)
      end
    end

    private def via(array : ColumnArray, middle : DataType, to : DataType) : ColumnArray
      using(convert(array, middle)) { |converted| convert(converted, to) }
    end

    private def unsupported(from : DataType, to : DataType) : NoReturn
      raise TypeError.new("Cannot cast #{from} to #{to}")
    end

    # Yields an array and releases it.
    private def using(array : A, & : A -> _) forall A
      yield array
    ensure
      array.release
    end

    # --- Building columns -----------------------------------------------------

    # Allocates values of type `T` and fills them with the block, for every row that is
    # not null in *source*. A `nil` marks a failed conversion.
    private def fill(type : T.class, source : ColumnArray, & : Int32 -> T?) : {AlignedBuffer, ValidityBitmap?} forall T
      length = source.length
      validity = source.validity
      validity = nil if validity && validity.null_count == 0
      buffer = AlignedBuffer.allocate(length.to_i64 * sizeof(T), pool: @pool, zero: false)
      begin
        target = buffer.as_ptr(T)
        failures = [] of Int32
        i = 0
        while i < length
          value = validity && validity.null?(i) ? T.zero : yield i
          if value.nil?
            failures << i
            value = T.zero
          end
          target[i] = value
          i &+= 1
        end
        {buffer, without_rows(source.validity, length, failures)}
      rescue ex
        buffer.release
        raise ex
      end
    ensure
      Arrow.keep_alive(buffer)
    end

    private def fill_primitive(type : T.class, source : ColumnArray, to : DataType, & : Int32 -> T?) : ColumnArray forall T
      buffer, validity = fill(T, source) { |i| yield i }
      PrimitiveArray(T).new(buffer, source.length, validity, to)
    end

    # Like `fill_primitive` for storage of type `T`, `Int128` included.
    private def fill_decimal(type : T.class, source : ColumnArray, to : DataType, & : Int32 -> T?) : ColumnArray forall T
      buffer, validity = fill(T, source) { |i| yield i }
      {% if T == Int128 %}
        Decimal128Array.new(buffer, source.length, validity, to)
      {% else %}
        PrimitiveArray(T).new(buffer, source.length, validity, to)
      {% end %}
    end

    private def fill_boolean(source : ColumnArray, & : Int32 -> Bool?) : ColumnArray
      values = ValidityBitmap.new_filled(source.length, false, @pool)
      begin
        words = values.buffer.as_ptr(UInt64)
        failures = [] of Int32
        source.length.times do |i|
          next if source.null?(i)
          value = yield i
          failures << i if value.nil?
          words[i >> 6] |= 1_u64 << (i & 63) if value
        end
        validity = without_rows(source.validity, source.length, failures)
        # The cached count of the bitmap is from before the bits were set.
        BooleanArray.new(ValidityBitmap.new(values.buffer, 0, source.length), validity, source.length)
      rescue ex
        values.release
        raise ex
      end
    ensure
      Arrow.keep_alive(values)
    end

    # *validity* (retained) with more rows null.
    private def without_rows(validity : ValidityBitmap?, length : Int32, rows : Array(Int32)) : ValidityBitmap?
      return validity.try(&.retain) if rows.empty?
      @failed = true
      keep = ValidityBitmap.new_filled(length, true, @pool)
      begin
        words = keep.buffer.as_ptr(UInt64)
        rows.each { |row| words[row >> 6] &= ~(1_u64 << (row & 63)) }
        fresh = ValidityBitmap.new(keep.buffer.retain, 0, length)
        return fresh unless validity
        begin
          fresh.bitwise_and(validity, @pool)
        ensure
          fresh.release
        end
      ensure
        keep.release
      end
    end

    # A column of *length* nulls.
    private def nulls(to : DataType, length : Int32) : ColumnArray
      return NullColumnArray.new(length) if to.null?
      using(Arrow.empty_array(to, @pool)) do |empty|
        {% begin %}
        case empty
        when BooleanArray
          none = ValidityBitmap.new_filled(length, false, @pool)
          BooleanArray.new(none.retain, none, length)
        when Utf8ViewArray
          blank(length, sizeof(StringView)) { |zeros, none| Utf8ViewArray.new(zeros, [] of AlignedBuffer, length, none) }
        when BinaryViewArray
          blank(length, sizeof(StringView)) { |zeros, none| BinaryViewArray.new(zeros, [] of AlignedBuffer, length, none) }
        when Decimal128Array
          blank(length, sizeof(Int128)) { |zeros, none| Decimal128Array.new(zeros, length, none, to) }
        {% for t in [Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Int256, Float16, Float32, Float64] %}
          when PrimitiveArray({{t}})
            blank(length, sizeof({{t}})) { |zeros, none| PrimitiveArray({{t}}).new(zeros, length, none, to) }
        {% end %}
        else
          Kernels.take_nullable(empty, Array(Int32).new(length, -1), @pool)
        end
        {% end %}
      end
    end

    # Yields *length* zeroed values of *width* bytes, and as many zero bits.
    private def blank(length : Int32, width : Int32, & : AlignedBuffer, ValidityBitmap -> ColumnArray) : ColumnArray
      zeros = AlignedBuffer.allocate(length.to_i64 * width, pool: @pool, zero: true)
      begin
        none = ValidityBitmap.new_filled(length, false, @pool)
        begin
          yield zeros, none
        rescue ex
          none.release
          raise ex
        end
      rescue ex
        zeros.release
        raise ex
      end
    end

    private def drop_values(array : ColumnArray) : ColumnArray
      @failed = true if array.null_count < array.length
      NullColumnArray.new(array.length)
    end

    # The same buffers under another type with the same layout.
    private def relabel(array : PrimitiveArray(T), to : DataType) : ColumnArray forall T
      PrimitiveArray(T).new(array.values.retain, array.length, array.validity.try(&.retain), to)
    end

    # --- Dictionaries ---------------------------------------------------------

    private def decode_dictionary(array : DictionaryArray, to : DataType) : ColumnArray
      keys = array.keys.values_ptr
      size = array.values.length
      rows = Array(Int32).new(array.length) do |i|
        next -1 if array.null?(i)
        key = keys[i]
        raise IndexOutOfBoundsError.new("Dictionary key #{key} at row #{i} out of bounds for dictionary size #{size}") unless 0 <= key < size
        key
      end
      using(convert(array.values, to)) { |values| Kernels.take_nullable(values, rows, @pool) }
    ensure
      Arrow.keep_alive(array)
    end

    private def convert_dictionary(array : DictionaryArray, to : DataType) : ColumnArray
      check_index_type(array.values.length, to)
      Handles.collect do |handles|
        values = handles.add(convert(array.values, to.dict_value_type))
        DictionaryArray.new(handles.add(array.keys.retain), values, handles.add(array.validity.try(&.retain)), to)
      end
    end

    private def encode_dictionary(array : ColumnArray, to : DataType) : ColumnArray
      using(convert(array, to.dict_value_type)) do |values|
        length = values.length
        sequence = Int32Array.from_values((0...length).to_a, pool: @pool)
        unifier = DictionaryUnifier.new
        translation = using(sequence) { |rows| unifier.add(values, rows, values.validity) }
        merged = unifier.finish(@pool)
        begin
          check_index_type(merged.length, to)
          keys = AlignedBuffer.allocate(length.to_i64 * sizeof(Int32), pool: @pool, zero: true)
          if translation
            target = keys.as_ptr(Int32)
            length.times { |i| target[i] = Math.max(translation[i], 0) }
          end
          DictionaryArray.new(Int32Array.new(keys, length, nil), merged, values.validity.try(&.retain), to)
        rescue ex
          merged.release
          raise ex
        end
      end
    end

    private def check_index_type(size : Int32, to : DataType) : Nil
      largest = case to.dict_index_type.kind
                when .int8?   then Int8::MAX
                when .uint8?  then UInt8::MAX
                when .int16?  then Int16::MAX
                when .uint16? then UInt16::MAX
                else               Int32::MAX
                end
      return if size.to_i64 - 1 <= largest
      raise CastError.new("A dictionary of #{size} values does not fit index type #{to.dict_index_type}")
    end

    # --- Numbers, booleans, decimals, dates and intervals ---------------------

    private def convert_scalar(array : ColumnArray, to : DataType) : ColumnArray
      from = array.data_type
      case array
      when BooleanArray
        unsupported(from, to) unless to.numeric?
        using(fill_primitive(Int8, array, DataType.int8) { |i| array.raw_value(i) ? 1_i8 : 0_i8 }) { |bits| convert(bits, to) }
      when Decimal128Array, Int256Array
        convert_decimal(array, to)
      when IntervalArray
        to.interval? ? convert_interval(array, to) : unsupported(from, to)
      when Float16Array
        # Every half float is a Float32.
        using(fill_primitive(Float32, array, DataType.float32) { |i| array.raw_value(i).to_f32 }) { |floats| convert(floats, to) }
      else
        return convert_temporal(array, to) if from.temporal? || to.temporal?
        if from.decimal?
          return convert_decimal(array, to) if array.is_a?(Int32Array)
          return convert_decimal(array, to) if array.is_a?(Int64Array)
        end
        {% begin %}
          case array
          {% for t in [Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Float32, Float64] %}
            when PrimitiveArray({{t}}) then convert_number(array, to)
          {% end %}
          else
            unsupported(from, to)
          end
        {% end %}
      end
    end

    private def convert_number(array : PrimitiveArray(S), to : DataType) : ColumnArray forall S
      values = array.values_ptr
      {% begin %}
        case to.kind
        {% for t in [Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Float32, Float64] %}
          when .{{t.stringify.downcase.id}}? then number_to_number(array, {{t}})
        {% end %}
        when .float16?
          fill_primitive(Float16, array, to) { |i| number_to_half(values[i]) }
        when .boolean?
          fill_boolean(array) { |i| values[i] != 0 }
        {% for storage, width in {Int32 => 32, Int64 => 64, Int128 => 128, Int256 => 256} %}
          when .decimal{{width}}? then number_to_decimal(array, {{storage}}, to)
        {% end %}
        else
          unsupported(array.data_type, to)
        end
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    private def number_to_half(value : S) : Float16? forall S
      half = Float16.new(value)
      {% if S == Float32 || S == Float64 %}
        value.finite? && half.infinite? ? nil : half
      {% else %}
        !half.infinite? && (@truncate || half.to_f32 == value) ? half : nil
      {% end %}
    end

    private def number_to_decimal(array : PrimitiveArray(S), storage : N.class, to : DataType) : ColumnArray forall S, N
      values = array.values_ptr
      scale = to.decimal_scale.to_i32
      precision = to.decimal_precision.to_i32
      {% if S == Float32 || S == Float64 %}
        fill_decimal(N, array, to) do |i|
          {% if N == Int256 %}
            CastDecimal.from_float(values[i].to_f64, scale, precision, Int256)
          {% else %}
            CastDecimal.from_float(values[i].to_f64, scale, precision, Int128).try { |value| N.new!(value) }
          {% end %}
        end
      {% elsif N == Int256 %}
        limit = Int256.pow10(precision)
        fill_decimal(N, array, to) { |i| CastDecimal.rescale(Int256.new(values[i]), 0, scale, limit, @truncate) }
      {% else %}
        limit = Decimal128Array::POW10_U128[precision]
        fill_decimal(N, array, to) do |i|
          CastDecimal.rescale(values[i].to_i128, 0, scale, limit, @truncate).try { |value| N.new!(value) }
        end
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    private def number_to_number(array : PrimitiveArray(S), type : T.class) : ColumnArray forall S, T
      result = Kernels.cast_numeric(array, T, @pool, strict: false)
      @failed = true if result.null_count > array.null_count
      # Integers fit or not; the others may have been rounded.
      {% if (S == Float32 || S == Float64) != (T == Float32 || T == Float64) %}
        return result if @truncate
        source = array.values_ptr
        target = result.values_ptr
        exact = true
        i = 0
        while i < array.length
          exact &= surely_same?(source[i], target[i])
          i &+= 1
        end
        return result if exact
        # Null rows of the source, and rows out of range, may look inexact as well.
        using(result) do
          fill_primitive(T, result, result.data_type) { |i| same_number?(source[i], target[i]) ? target[i] : nil }
        end
      {% else %}
        result
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    # `same_number?` without branches; may be `false` for large integers that are equal.
    @[AlwaysInline]
    private def surely_same?(a : S, b : T) : Bool forall S, T
      {% if S == Int64 || S == UInt64 || (T == Float32 && (S == Int32 || S == UInt32)) %}
        # Every integer up to this size has an exact counterpart.
        limit = 1_u64 << {{T == Float32 ? 24 : 53}}
        {% if S == UInt64 || S == UInt32 %} a <= limit {% else %} a.to_u64! &+ limit <= limit &* 2 {% end %}
      {% else %}
        same_number?(a, b)
      {% end %}
    end

    # Compares an integer and a floating point number by value.
    @[AlwaysInline]
    private def same_number?(a : S, b : T) : Bool forall S, T
      {% if S == Float32 || S == Float64 %}
        # Truncation gives an integer that the floating point type holds exactly.
        a == S.new(b)
      {% elsif T == Float64 && sizeof(S) < 8 %}
        true
      {% elsif sizeof(S) < 4 %}
        true
      {% else %}
        b.to_i128! == a.to_i128!
      {% end %}
    end

    private def convert_decimal(array : Int32Array | Int64Array | Decimal128Array | Int256Array, to : DataType) : ColumnArray
      scale = array.data_type.decimal_scale.to_i32
      {% begin %}
        case to.kind
        {% for t in [Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64] %}
          when .{{t.stringify.downcase.id}}? then decimal_to_integer(array, scale, {{t}}, to)
        {% end %}
        when .float16?
          fill_primitive(Float16, array, to) { |i| decimal_to_half(wide(array.raw_value(i)), scale) }
        when .float32?
          fill_primitive(Float32, array, to) { |i| finite?(Decimal.to_float(wide(array.raw_value(i)), scale, Float32)) }
        when .float64?
          fill_primitive(Float64, array, to) { |i| finite?(Decimal.to_float(wide(array.raw_value(i)), scale, Float64)) }
        when .boolean?
          fill_boolean(array) { |i| array.raw_value(i) != 0 }
        {% for storage, width in {Int32 => 32, Int64 => 64, Int128 => 128, Int256 => 256} %}
          when .decimal{{width}}? then rescale_decimal(array, scale, {{storage}}, to)
        {% end %}
        else
          unsupported(array.data_type, to)
        end
      {% end %}
    end

    @[AlwaysInline]
    private def wide(value : T) : Int128 | Int256 forall T
      {% if T == Int256 %} value {% else %} value.to_i128 {% end %}
    end

    @[AlwaysInline]
    private def finite?(value : T) : T? forall T
      value.infinite? ? nil : value
    end

    private def decimal_to_integer(array : A, scale : Int32, type : T.class, to : DataType) : ColumnArray forall A, T
      values = array.values_ptr
      {% if A == Int256Array %}
        fill_primitive(T, array, to) do |i|
          whole = CastDecimal.rescale(values[i], scale, 0, Int256.pow10(76), @truncate)
          next nil unless whole
          low = whole.to_i128!
          whole == low && T::MIN <= low <= T::MAX ? T.new!(low) : nil
        end
      {% else %}
        limit = Decimal128Array::POW10_U128[38]
        fill_primitive(T, array, to) do |i|
          whole = CastDecimal.rescale(values[i].to_i128, scale, 0, limit, @truncate)
          whole && T::MIN <= whole <= T::MAX ? T.new!(whole) : nil
        end
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    private def decimal_to_half(value : Int128 | Int256, scale : Int32) : Float16?
      double = Decimal.to_float(value, scale, Float64)
      half = CastText.between_halves?(double) ? CastText.parse_half(Decimal.format(value, scale).to_slice) : Float16.new(double)
      half && half.infinite? ? nil : half
    end

    private def rescale_decimal(array : A, scale : Int32, storage : N.class, to : DataType) : ColumnArray forall A, N
      values = array.values_ptr
      target_scale = to.decimal_scale.to_i32
      {% if A == Int256Array || N == Int256 %}
        limit = Int256.pow10(to.decimal_precision)
        fill_decimal(N, array, to) do |i|
          value = values[i]
          value = Int256.new(value) unless value.is_a?(Int256)
          CastDecimal.rescale(value, scale, target_scale, limit, @truncate).try do |moved|
            {% if N == Int256 %} moved {% else %} N.new!(moved.to_i128!) {% end %}
          end
        end
      {% else %}
        limit = Decimal128Array::POW10_U128[to.decimal_precision]
        fill_decimal(N, array, to) do |i|
          CastDecimal.rescale(values[i].to_i128, scale, target_scale, limit, @truncate).try { |value| N.new!(value) }
        end
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    # Integers count days since 1970-01-01 (`Date32`), milliseconds since then (`Date64`),
    # or ticks of the unit.
    private def convert_temporal(array : ColumnArray, to : DataType) : ColumnArray
      from = array.data_type
      if !from.temporal?
        unsupported(from, to) if to.interval? || !from.integer?
        return using(convert(array, storage_type(to))) { |numbers| from_ticks(numbers, to) }
      elsif !to.temporal?
        unsupported(from, to) unless to.integer?
        return using(relabel_storage(array, storage_type(from))) { |numbers| convert(numbers, to) }
      end

      case array
      when Int32Array
        return date_to_instant(array, 1, to) if from.kind.date32? && (to.kind.timestamp? || to.kind.date64?)
        return convert_unit(array, to) if from.time? && to.time?
      when Int64Array
        return date_to_instant(array, DAY_IN_MILLISECONDS, to) if from.kind.date64? && (to.kind.timestamp? || to.kind.date32?)
        if from.kind.timestamp?
          return instant_to_date(array, to) if to.date?
          return timestamp_to_time(array, to) if to.time?
        end
        return convert_unit(array, to) if from.kind == to.kind || (from.time? && to.time?)
      end
      unsupported(from, to)
    end

    private DAY_IN_MILLISECONDS = 86_400_000_i64

    private def storage_type(type : DataType) : DataType
      type.kind.date32? || type.kind.time32? ? DataType.int32 : DataType.int64
    end

    private def relabel_storage(array : ColumnArray, to : DataType) : ColumnArray
      case array
      when Int32Array then relabel(array, to)
      when Int64Array then relabel(array, to)
      else                 unsupported(array.data_type, to)
      end
    end

    # Integers as ticks: times have to be within a day, `Date64` has to be a whole day.
    private def from_ticks(array : ColumnArray, to : DataType) : ColumnArray
      if to.time?
        per_day = CastText::SECONDS_PER_DAY * CastText::TICKS[digits_of(to)]
        case array
        when Int32Array
          ticks = array.values_ptr
          return fill_primitive(Int32, array, to) { |i| 0 <= ticks[i] < per_day ? ticks[i] : nil }
        when Int64Array
          wide_ticks = array.values_ptr
          return fill_primitive(Int64, array, to) { |i| 0 <= wide_ticks[i] < per_day ? wide_ticks[i] : nil }
        end
      elsif to.kind.date64? && array.is_a?(Int64Array)
        days = array.values_ptr
        return fill_primitive(Int64, array, to) do |i|
          rest = CastText.floor_divmod(days[i], DAY_IN_MILLISECONDS)[1]
          rest == 0 || (@truncate && days[i] >= Int64::MIN + rest) ? days[i] &- rest : nil
        end
      end
      relabel_storage(array, to)
    ensure
      Arrow.keep_alive(array)
    end

    # Digits after the decimal point of a second.
    private def digits_of(type : DataType) : Int32
      CastText.fraction_digits(type.time_unit || TimeUnit::Millisecond)
    end

    # Dates of *per_day* ticks to a timestamp or the other type of date.
    private def date_to_instant(array : PrimitiveArray(S), per_day : Int64, to : DataType) : ColumnArray forall S
      dates = array.values_ptr
      if to.kind.date32?
        return fill_primitive(Int32, array, to) { |i| day_number(CastText.floor_divmod(dates[i].to_i64, per_day)[0]) }
      end
      factor = CastText::SECONDS_PER_DAY * CastText::TICKS[digits_of(to)]
      fill_primitive(Int64, array, to) do |i|
        int64?(CastText.floor_divmod(dates[i].to_i64, per_day)[0].to_i128 * factor)
      end
    ensure
      Arrow.keep_alive(array)
    end

    private def day_number(days : Int64) : Int32?
      Int32::MIN <= days <= Int32::MAX ? days.to_i32! : nil
    end

    # The date on the wall clock of the time zone, if there is one.
    private def instant_to_date(array : Int64Array, to : DataType) : ColumnArray
      ticks = array.values_ptr
      digits = digits_of(array.data_type)
      zone = zone_of(array.data_type)
      zone = nil if zone && zone.utc?
      if zone.nil? && to.kind.date32?
        {% begin %}
          case digits
          {% for digits in [0, 3, 6, 9] %}
            when {{digits}} then return ticks_to_days(array, {{ digits == 0 ? 86_400_i64 : (digits == 3 ? 86_400_000_i64 : (digits == 6 ? 86_400_000_000_i64 : 86_400_000_000_000_i64)) }}, to)
          {% end %}
          end
        {% end %}
      end
      per_second = CastText::TICKS[digits]
      if to.kind.date32?
        fill_primitive(Int32, array, to) { |i| day_number(CastText.floor_divmod(local_seconds(ticks[i], per_second, zone), CastText::SECONDS_PER_DAY)[0]) }
      else
        fill_primitive(Int64, array, to) do |i|
          int64?(CastText.floor_divmod(local_seconds(ticks[i], per_second, zone), CastText::SECONDS_PER_DAY)[0].to_i128 * DAY_IN_MILLISECONDS)
        end
      end
    ensure
      Arrow.keep_alive(array)
    end

    # The seconds that the clock of the zone shows, kept within 64 bits: at the limits it
    # is the same day in every zone or the day is out of range anyway.
    @[AlwaysInline]
    private def local_seconds(ticks : Int64, per_second : Int64, zone : CastText::Zone?) : Int64
      seconds = CastText.floor_divmod(ticks, per_second)[0]
      return seconds unless zone
      local = seconds.to_i128 + zone.offset_at(seconds)
      local.clamp(Int64::MIN, Int64::MAX).to_i64
    end

    # Works on vectors of floating point numbers: the floor of a quotient of integers up
    # to 2^53 is exact. Rows beyond that, or outside of the range of dates, are left to
    # integers. Inlined for each constant *per_day*.
    @[AlwaysInline]
    private def ticks_to_days(array : Int64Array, per_day : Int64, to : DataType) : ColumnArray
      ticks = array.values_ptr
      length = array.length
      buffer = AlignedBuffer.allocate(length.to_i64 * sizeof(Int32), pool: @pool, zero: false)
      target = buffer.as_ptr(Int32)
      outside = false
      shift = per_day.trailing_zeros_count
      divisor = (per_day >> shift).to_f64
      i = 0
      while i < length
        reduced = ticks[i] >> shift
        outside |= reduced.abs > 1_i64 << 53
        days = (reduced.to_f64 / divisor).floor.to_i64!
        outside |= days != days.to_i32!
        target[i] = days.to_i32!
        i &+= 1
      end
      return Int32Array.new(buffer, length, array.validity.try(&.retain), to) unless outside
      buffer.release
      fill_primitive(Int32, array, to) { |row| day_number(CastText.floor_divmod(ticks[row], per_day)[0]) }
    ensure
      Arrow.keep_alive(array)
    end

    # The time on the wall clock of the time zone, if there is one.
    private def timestamp_to_time(array : Int64Array, to : DataType) : ColumnArray
      ticks = array.values_ptr
      from_digits = digits_of(array.data_type)
      to_digits = digits_of(to)
      zone = zone_of(array.data_type)
      zone = nil if zone && zone.utc?
      if to.kind.time32?
        fill_primitive(Int32, array, to) { |i| time_of_day(ticks[i], from_digits, to_digits, zone).try(&.to_i32) }
      else
        fill_primitive(Int64, array, to) { |i| time_of_day(ticks[i], from_digits, to_digits, zone) }
      end
    ensure
      Arrow.keep_alive(array)
    end

    private def time_of_day(ticks : Int64, from_digits : Int32, to_digits : Int32, zone : CastText::Zone?) : Int64?
      seconds, fraction = CastText.floor_divmod(ticks, CastText::TICKS[from_digits])
      second = CastText.floor_divmod(seconds, CastText::SECONDS_PER_DAY)[1]
      second = CastText.floor_divmod(second + zone.offset_at(seconds), CastText::SECONDS_PER_DAY)[1] if zone
      if to_digits < from_digits
        fraction, rest = fraction.divmod(CastText::TICKS[from_digits - to_digits])
        return nil unless rest == 0 || @truncate
      else
        fraction *= CastText::TICKS[to_digits - from_digits]
      end
      second * CastText::TICKS[to_digits] + fraction
    end

    # Another unit of the same instant, duration or time. Time zones only change the label.
    private def convert_unit(array : PrimitiveArray(S), to : DataType) : ColumnArray forall S
      if to.kind.time32?
        convert_unit(array, Int32, to)
      else
        convert_unit(array, Int64, to)
      end
    end

    private def convert_unit(array : PrimitiveArray(S), type : T.class, to : DataType) : ColumnArray forall S, T
      ticks = array.values_ptr
      digits = digits_of(to) - digits_of(array.data_type)
      {% if S == T %} return relabel(array, to) if digits == 0 {% end %}
      factor = CastText::TICKS[digits.abs]
      if digits >= 0
        fill_primitive(T, array, to) do |i|
          value = ticks[i].to_i64
          scaled = value &* factor
          # The factor is at most 10^9, so a wrapped product cannot divide back.
          scaled.tdiv(factor) == value ? tick?(scaled, T) : nil
        end
      else
        fill_primitive(T, array, to) do |i|
          value = ticks[i].to_i64
          whole = value.tdiv(factor)
          @truncate || whole &* factor == value ? tick?(whole, T) : nil
        end
      end
    ensure
      Arrow.keep_alive(array)
    end

    @[AlwaysInline]
    private def tick?(value : Int64, type : T.class) : T? forall T
      {% if T == Int64 %} value {% else %} T::MIN <= value <= T::MAX ? value.to_i32! : nil {% end %}
    end

    private def convert_interval(array : IntervalArray, to : DataType) : ColumnArray
      unit = to.interval_unit.not_nil!
      buffer, validity =
        case unit
        in .year_month?
          fill(Int32, array) do |i|
            value = interval_at(array, i)
            exact = value.days == 0 && value.nanoseconds == 0
            exact || @truncate ? value.months : nil
          end
        in .day_time?
          fill(Int64, array) do |i|
            value = interval_at(array, i)
            millis = value.nanoseconds.tdiv(1_000_000)
            exact = millis * 1_000_000 == value.nanoseconds
            next nil unless value.months == 0 && (exact || @truncate) && Int32::MIN <= millis <= Int32::MAX
            IntervalDayTime.new(value.days, millis.to_i32).to_i64
          end
        in .month_day_nano?
          fill_month_day_nano(array) { |i| interval_at(array, i) }
        end
      IntervalArray.new(buffer, array.length, validity, to)
    end

    private def interval_at(array : IntervalArray, i : Int32) : IntervalMonthDayNano
      case array.unit
      in .year_month?     then IntervalMonthDayNano.new(array.raw_year_month(i), 0, 0_i64)
      in .day_time?       then array.raw_day_time(i).to_month_day_nano
      in .month_day_nano? then array.raw_month_day_nano(i)
      end
    end

    private def fill_month_day_nano(source : ColumnArray, & : Int32 -> IntervalMonthDayNano?) : {AlignedBuffer, ValidityBitmap?}
      fill(UInt128, source) { |i| (yield i).try(&.unsafe_as(UInt128)) }
    end

    private def int64?(value : Int128) : Int64?
      Int64::MIN <= value <= Int64::MAX ? value.to_i64! : nil
    end

    private def zone_of(type : DataType) : CastText::Zone?
      name = type.timezone
      name ? (@zones[name] ||= CastText::Zone.new(name)) : nil
    end

    # --- Text -----------------------------------------------------------------

    private def build_text(source : ColumnArray, & : IO::Memory, Int32 -> _) : Utf8ViewArray
      builder = Utf8ViewArrayBuilder.new(source.length, pool: @pool)
      begin
        io = IO::Memory.new(64)
        source.length.times do |i|
          if source.null?(i)
            builder.append_null
          else
            io.clear
            begin
              yield io, i
            rescue IO::EOFError
              # The text of one value is limited to 2 GiB.
              @failed = true
              builder.append_null
            else
              builder.append_bytes(io.to_slice)
            end
          end
        end
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    # Texts of at most `CastText::MAX_TEXT` bytes. The block writes at a pointer and
    # returns the position after the text.
    @[AlwaysInline]
    private def build_short_text(source : ColumnArray, & : Pointer(UInt8), Int32 -> Pointer(UInt8)) : Utf8ViewArray
      builder = Utf8ViewArrayBuilder.new(source.length, pool: @pool)
      begin
        text = uninitialized UInt8[CastText::MAX_TEXT]
        validity = source.validity
        validity = nil if validity && validity.null_count == 0
        i = 0
        while i < source.length
          if validity && validity.null?(i)
            builder.append_null
          else
            stop = yield text.to_unsafe, i
            builder.append_bytes(Bytes.new(text.to_unsafe, (stop - text.to_unsafe).to_i32!))
          end
          i &+= 1
        end
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    end

    private def to_text(array : ColumnArray) : Utf8ViewArray
      type = array.data_type
      if type.decimal?
        case array
        when Int32Array, Int64Array, Decimal128Array, Int256Array then return decimal_to_text(array)
        end
      end
      case array
      when BooleanArray
        build_text(array) { |io, i| io << array.raw_value(i) }
      when IntervalArray
        build_text(array) { |io, i| CastText.write_interval(io, interval_at(array, i)) }
      when Int32Array, Int64Array
        ticks_to_text(array)
      else
        {% begin %}
          case array
          {% for t in [Int8, Int16, UInt8, UInt16, UInt32, UInt64, Float16, Float32, Float64] %}
            when PrimitiveArray({{t}}) then number_to_text(array)
          {% end %}
          else
            unsupported(type, DataType.utf8)
          end
        {% end %}
      end
    end

    private def decimal_to_text(array : A) : Utf8ViewArray forall A
      values = array.values_ptr
      scale = array.data_type.decimal_scale
      build_text(array) { |io, i| io << Decimal.format(values[i], scale) }
    ensure
      Arrow.keep_alive(array)
    end

    # Text of integers and everything stored as integers.
    private def ticks_to_text(array : PrimitiveArray(T)) : Utf8ViewArray forall T
      type = array.data_type
      values = array.values_ptr
      case type.kind
      when .date32?
        build_short_text(array) { |p, i| CastText.put_date(p, values[i].to_i64) }
      when .date64?
        build_short_text(array) { |p, i| CastText.put_date(p, CastText.floor_divmod(values[i].to_i64, DAY_IN_MILLISECONDS)[0]) }
      when .time32?, .time64?
        digits = digits_of(type)
        build_short_text(array) { |p, i| CastText.put_time(p, values[i].to_i64, digits) }
      when .timestamp?
        digits = digits_of(type)
        if zone = zone_of(type)
          build_short_text(array) { |p, i| CastText.put_timestamp(p, values[i].to_i64, digits, zone) }
        else
          build_short_text(array) { |p, i| CastText.put_timestamp(p, values[i].to_i64, digits, nil) }
        end
      else
        number_to_text(array)
      end
    ensure
      Arrow.keep_alive(array)
    end

    private def number_to_text(array : PrimitiveArray(T)) : Utf8ViewArray forall T
      values = array.values_ptr
      {% if T == Float16 || T == Float32 || T == Float64 %}
        scratch = IO::Memory.new(64)
        build_text(array) { |io, i| CastText.write_float(io, values[i], scratch) }
      {% else %}
        build_short_text(array) { |p, i| CastText.put_int(p, values[i]) }
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    private def fixed_size_to_binary(array : FixedSizeBinaryArray) : ColumnArray
      builder = BinaryViewArrayBuilder.new(array.length, pool: @pool)
      begin
        array.length.times { |i| array.null?(i) ? builder.append_null : builder.append_bytes(array.raw_bytes(i)) }
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    ensure
      Arrow.keep_alive(array)
    end

    # Values of another width have no counterpart.
    private def binary_to_fixed_size(array : BinaryViewArray, to : DataType) : ColumnArray
      width = to.fixed_byte_width
      values = AlignedBuffer.allocate(array.length.to_i64 * width, pool: @pool, zero: true)
      begin
        failures = [] of Int32
        array.length.times do |i|
          next if array.null?(i)
          bytes = array.raw_bytes(i)
          bytes.size == width ? bytes.copy_to(values.data_ptr + i.to_i64 * width, width) : (failures << i)
        end
        FixedSizeBinaryArray.new(values, array.length, without_rows(array.validity, array.length, failures), to)
      rescue ex
        values.release
        raise ex
      end
    ensure
      Arrow.keep_alive(array)
    end

    private def binary_to_text(array : BinaryViewArray) : ColumnArray
      invalid = [] of Int32
      validity = array.validity
      validity = nil if validity && validity.null_count == 0
      from = 0
      while from < array.length
        to = Math.min(from + 1024, array.length)
        unless inline_ascii?(array, from, to)
          (from...to).each do |i|
            invalid << i unless validity && validity.null?(i) || CastText.valid_utf8?(array.raw_bytes(i))
          end
        end
        from = to
      end
      validity = without_rows(array.validity, array.length, invalid)
      Utf8ViewArray.new(array.views.retain, array.data_buffers.map(&.retain), array.length, validity)
    ensure
      Arrow.keep_alive(array)
    end

    # Whether the views of these rows hold all of their bytes, and only ASCII. May be
    # `false` for others, such as null rows with arbitrary views.
    private def inline_ascii?(array : BinaryViewArray, from : Int32, to : Int32) : Bool
      words = array.views.as_ptr(UInt64) + from.to_i64 * 2
      seen = 0_u64
      ((to - from) * 2).times do |i|
        # The length is in the low half of the first word: 12 is the longest inline.
        word = words[i]
        seen |= i.even? ? (word & 0x80808080_00000000_u64) | ((word.to_u32!.to_u64 &+ 0x7FFF_FFF3) & 0x80000000_u64) | (word & 0x80000000_u64) : word & 0x80808080_80808080_u64
      end
      seen == 0
    ensure
      Arrow.keep_alive(array)
    end

    # Parses text. With *json*, the cells are elements of a JSON document: the text of
    # its strings, numbers and literals, or the source of nested values.
    private def from_text(array : Utf8ViewArray, to : DataType, json : Bool) : ColumnArray
      {% begin %}
        case to.kind
        {% for t in [Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64] %}
          when .{{t.stringify.downcase.id}}?
            fill_primitive({{t}}, array, to) { |i| CastText.parse_int(array.raw_bytes(i), {{t}}) }
        {% end %}
        when .float16?
          fill_primitive(Float16, array, to) { |i| CastText.parse_half(array.raw_bytes(i)) }
        when .float32?
          fill_primitive(Float32, array, to) { |i| CastText.parse_float(array.raw_bytes(i), Float32) }
        when .float64?
          fill_primitive(Float64, array, to) { |i| CastText.parse_float(array.raw_bytes(i), Float64) }
        when .boolean?
          fill_boolean(array) { |i| CastText.parse_bool(array.raw_bytes(i)) }
        when .decimal128?
          text_to_decimal(array, Int128, to)
        when .decimal32?
          text_to_decimal(array, Int32, to)
        when .decimal64?
          text_to_decimal(array, Int64, to)
        when .decimal256?
          text_to_decimal(array, Int256, to)
        when .date32?
          fill_primitive(Int32, array, to) do |i|
            days = CastText.parse_date(array.raw_bytes(i))
            days && day_number(days)
          end
        when .date64?
          fill_primitive(Int64, array, to) do |i|
            CastText.parse_date(array.raw_bytes(i)).try { |days| int64?(days.to_i128 * DAY_IN_MILLISECONDS) }
          end
        when .time32?
          unit = to.time_unit.not_nil!
          fill_primitive(Int32, array, to) { |i| CastText.parse_time(array.raw_bytes(i), unit).try(&.to_i32) }
        when .time64?
          unit = to.time_unit.not_nil!
          fill_primitive(Int64, array, to) { |i| CastText.parse_time(array.raw_bytes(i), unit) }
        when .timestamp?
          unit = to.time_unit.not_nil!
          zoned = !zone_of(to).nil?
          fill_primitive(Int64, array, to) { |i| CastText.parse_timestamp(array.raw_bytes(i), unit, zoned) }
        when .duration?
          fill_primitive(Int64, array, to) { |i| CastText.parse_int(array.raw_bytes(i), Int64) }
        when .interval?
          text_to_interval(array, to)
        when .utf8_view?
          array.retain
        when .binary_view?
          return decode_base64(array) if json
          BinaryViewArray.new(array.views.retain, array.data_buffers.map(&.retain), array.length, array.validity.try(&.retain))
        when .fixed_size_binary?
          using(from_text(array, DataType.binary_view, json)) { |bytes| binary_to_fixed_size(bytes.as(BinaryViewArray), to) }
        when .list?, .list_view?, .fixed_size_list?, .map?
          json_to_list(array, to)
        when .struct?
          json_to_struct(array, to)
        when .dictionary?
          # Only inside of nested types: `#convert` handles the top level.
          using(from_text(array, to.dict_value_type, json)) { |values| encode_dictionary(values, to) }
        when .run_end_encoded?
          using(from_text(array, to.run_value_type, json)) { |values| convert_runs(values, to) }
        when .null?
          drop_values(array)
        else
          unsupported(array.data_type, to)
        end
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    private def text_to_decimal(array : Utf8ViewArray, storage : N.class, to : DataType) : ColumnArray forall N
      precision = to.decimal_precision.to_i32
      scale = to.decimal_scale.to_i32
      fill_decimal(N, array, to) do |i|
        {% if N == Int256 %}
          CastText.parse_decimal(array.raw_bytes(i), precision, scale, @truncate, Int256)
        {% else %}
          CastText.parse_decimal(array.raw_bytes(i), precision, scale, @truncate, Int128).try { |value| N.new!(value) }
        {% end %}
      end
    ensure
      Arrow.keep_alive(array)
    end

    private def text_to_interval(array : Utf8ViewArray, to : DataType) : ColumnArray
      type = DataType.interval(IntervalUnit::MonthDayNano)
      buffer, validity = fill_month_day_nano(array) { |i| CastText.parse_interval(array.raw_bytes(i)) }
      using(IntervalArray.new(buffer, array.length, validity, type)) { |intervals| convert(intervals, to) }
    ensure
      Arrow.keep_alive(array)
    end

    # --- Nested types ---------------------------------------------------------

    private def convert_nested(array : ColumnArray, to : DataType) : ColumnArray
      from = array.data_type
      case array
      when StructArray
        to.struct? ? convert_struct(array, to) : unsupported(from, to)
      when ListViewArray, FixedSizeListArray
        # The same fields make the types equal unless they differ in more than the layout.
        using(as_list(array)) do |list|
          list.data_type.equals_with_metadata?(to) ? list.retain : convert_nested(list, to)
        end
      when ListArray, MapArray
        # A map is a list of its entries.
        source = array.is_a?(ListArray) ? array.values : array.entries
        element = list_like?(to) ? to.child_field.data_type : (to.map? ? entry_type(to) : unsupported(from, to))
        unless array.is_a?(ListArray) && list_like?(to) || source.data_type.struct?
          unsupported(from, to)
        end
        unsupported(from, to) if to.map? && source.data_type.struct_fields.size != 2
        # Entries correspond by position: their names carry no meaning.
        by_position = array.is_a?(MapArray) || to.map?
        with_visible_elements(array, source) do |elements, offsets|
          converted = by_position && elements.is_a?(StructArray) && element.struct? ? convert_struct(elements, element, by_position: true) : convert(elements, element)
          list_like(offsets, converted, array.length, array.validity, to)
        end
      else
        unsupported(from, to)
      end
    end

    private def list_like?(type : DataType) : Bool
      type.list? || type.list_view? || type.fixed_size_list?
    end

    # The rows of any list-like column but maps as a `ListArray`.
    private def as_list(array : ListArray | ListViewArray | FixedSizeListArray) : ListArray
      case array
      in ListArray
        array.retain
      in ListViewArray
        Handles.collect do |handles|
          offsets, elements = array.list_layout(@pool)
          handles.add(offsets)
          values = begin
            Kernels.take(array.values, elements, @pool)
          ensure
            elements.release
          end
          ListArray.new(offsets, handles.add(values), array.length, handles.add(array.validity.try(&.retain)), 0, DataType.list(array.data_type.child_field)).as(ListArray)
        end
      in FixedSizeListArray
        Handles.collect do |handles|
          offsets = handles.add(AlignedBuffer.allocate((array.length.to_i64 + 1) * sizeof(Int32), pool: @pool, zero: false))
          (0..array.length).each { |i| offsets.as_ptr(Int32)[i] = i * array.list_size }
          ListArray.new(offsets, handles.add(array.values.retain), array.length, handles.add(array.validity.try(&.retain)), 0, DataType.list(array.data_type.child_field)).as(ListArray)
        end
      end
    end

    private def entry_type(map : DataType) : DataType
      key, value = map.map_fields
      DataType.struct_type([key, value])
    end

    # Yields the elements that belong to the rows of a list or map, and their offsets.
    private def with_visible_elements(array : ListArray | MapArray, source : ColumnArray, & : ColumnArray, AlignedBuffer -> ColumnArray) : ColumnArray
      length = array.length
      old = array.offsets_ptr
      first = old[0]
      offsets = AlignedBuffer.allocate((length.to_i64 + 1) * sizeof(Int32), pool: @pool, zero: false)
      begin
        target = offsets.as_ptr(Int32)
        (0..length).each do |i|
          raise IndexOutOfBoundsError.new("Offsets of #{array.data_type} decrease at row #{i - 1}") if i > 0 && old[i] < old[i - 1]
          target[i] = old[i] - first
        end
        using(source.slice(first, old[length] - first)) { |elements| yield elements, offsets }
      ensure
        offsets.release
      end
    ensure
      Arrow.keep_alive(array)
    end

    # Takes over *elements*, but not *offsets* and *validity*.
    private def list_like(offsets : AlignedBuffer, elements : ColumnArray, length : Int32, validity : ValidityBitmap?, to : DataType) : ColumnArray
      if to.list?
        ListArray.new(offsets.retain, elements, length, validity.try(&.retain), 0, to)
      elsif to.list_view?
        list_view(offsets, elements, length, validity, to)
      elsif to.fixed_size_list?
        using(elements) { fixed_size_list(offsets, elements, length, validity, to) }
      elsif elements.is_a?(StructArray)
        using(elements) { map_rows(offsets, elements, length, validity, to) }
      else
        elements.release
        raise TypeError.new("Entries of #{to} must be structs, got #{elements.data_type}")
      end
    end

    # Maps have no null keys: a key that cannot be converted fails its row. The entries
    # of rows that are null are left out then, as they may have such keys, too.
    private def map_rows(offsets : AlignedBuffer, elements : StructArray, length : Int32, validity : ValidityBitmap?, to : DataType) : ColumnArray
      keys = elements.children[0]
      unless effective_nulls?(keys) || keys.is_a?(ConstantArray) || keys.is_a?(DictionaryArray) || keys.is_a?(RunEndEncodedArray)
        return MapArray.new(offsets.retain, elements.retain, length, validity.try(&.retain), 0, to)
      end
      starts = offsets.as_ptr(Int32)
      failures = [] of Int32
      kept = [] of Int32
      Handles.collect do |handles|
        ends = handles.add(AlignedBuffer.allocate((length.to_i64 + 1) * sizeof(Int32), pool: @pool, zero: false))
        ends.as_ptr(Int32)[0] = 0
        length.times do |i|
          if validity.nil? || validity.valid?(i)
            entries = starts[i]...starts[i + 1]
            if entries.any? { |entry| Caster.null_at?(keys, entry) }
              failures << i
            else
              kept.concat(entries)
            end
          end
          ends.as_ptr(Int32)[i + 1] = kept.size
        end
        entries = handles.add(kept.size == elements.length ? elements.retain : Kernels.take_nullable(elements, kept, @pool))
        MapArray.new(ends, entries.as(StructArray), length, handles.add(without_rows(validity, length, failures)), 0, to).as(ColumnArray)
      end
    ensure
      Arrow.keep_alive(offsets)
    end

    private def list_view(offsets : AlignedBuffer, elements : ColumnArray, length : Int32, validity : ValidityBitmap?, to : DataType) : ColumnArray
      Handles.collect do |handles|
        handles.add(elements)
        sizes = handles.add(AlignedBuffer.allocate(length.to_i64 * sizeof(Int32), pool: @pool, zero: false))
        starts = offsets.as_ptr(Int32)
        length.times { |i| sizes.as_ptr(Int32)[i] = starts[i + 1] - starts[i] }
        ListViewArray.new(handles.add(offsets.retain), sizes, elements, length, handles.add(validity.try(&.retain)), to).as(ColumnArray)
      end
    ensure
      Arrow.keep_alive(offsets)
    end

    # Lists of another size have no counterpart. Null rows get null elements.
    private def fixed_size_list(offsets : AlignedBuffer, elements : ColumnArray, length : Int32, validity : ValidityBitmap?, to : DataType) : ColumnArray
      size = to.fixed_list_size
      raise OverflowError.new("#{to} with #{length} rows exceeds Int32::MAX elements") if length.to_i64 * size > Int32::MAX
      starts = offsets.as_ptr(Int32)
      failures = [] of Int32
      dense = true
      length.times do |i|
        next dense &&= starts[i + 1] == (i + 1) * size if starts[i + 1] - starts[i] == size
        dense = false
        failures << i if validity.nil? || validity.valid?(i)
      end
      Handles.collect do |handles|
        valid = handles.add(without_rows(validity, length, failures))
        values = if dense
                   elements.slice(0, length * size)
                 else
                   positions = Array(Int32).new(length * size) do |k|
                     row, position = k.divmod(size)
                     starts[row + 1] - starts[row] == size ? starts[row] + position : -1
                   end
                   Kernels.take_nullable(elements, positions, @pool)
                 end
        FixedSizeListArray.new(handles.add(values.as(ColumnArray)), size, length, valid, to).as(ColumnArray)
      end
    ensure
      Arrow.keep_alive(offsets)
    end

    # Fields correspond by name, the n-th field of a name to the n-th of that name.
    # Fields that the source lacks are null.
    private def convert_struct(array : StructArray, to : DataType, by_position : Bool = false) : ColumnArray
      fields = to.struct_fields
      children = Array(ColumnArray).new(fields.size)
      begin
        Caster.field_sources(array.field_names, fields.map(&.[0]), by_position).each_with_index do |source, i|
          children << (source ? convert(array.children[source], fields[i][1]) : nulls(fields[i][1], array.length))
        end
        StructArray.new(fields.map(&.[0]), children, array.length, array.validity.try(&.retain), to)
      rescue ex
        children.each(&.release)
        raise ex
      end
    end

    # Index of the source field for each target field.
    def self.field_sources(from : Array(String), to : Array(String), by_position : Bool) : Array(Int32?)
      return Array(Int32?).new(to.size) { |i| i } if from == to || (by_position && from.size == to.size)
      seen = Hash(String, Int32).new(0)
      positions = Hash({String, Int32}, Int32).new
      from.each_with_index do |name, i|
        positions[{name, seen[name]}] = i
        seen[name] += 1
      end
      seen.clear
      to.map do |name|
        source = positions[{name, seen[name]}]?
        seen[name] += 1
        source
      end
    end

    # JSON text: lists as arrays, structs and maps as objects.
    private def nested_to_text(array : ColumnArray) : Utf8ViewArray
      case array
      when StructArray
        texts = [] of {Utf8ViewArray, Bool}
        begin
          array.children.each { |child| texts << json_cells(child) }
          names = array.field_names.map(&.to_json)
          build_text(array) do |io, i|
            io << '{'
            texts.each_with_index do |(text, quote), f|
              io << ',' if f > 0
              io << names[f] << ':'
              write_json(io, text, quote, i)
            end
            io << '}'
          end
        ensure
          texts.each(&.[0].release)
        end
      when ListViewArray, FixedSizeListArray
        using(as_list(array)) { |list| nested_to_text(list) }
      when ListArray
        first = array.offsets_ptr[0]
        using(array.values.slice(first, array.offsets_ptr[array.length] - first)) do |elements|
          text, quote = json_cells(elements)
          using(text) do
            build_text(array) do |io, i|
              from, to = array.value_range(i)
              io << '['
              (from...to).each do |e|
                io << ',' if e > from
                write_json(io, text, quote, e - first)
              end
              io << ']'
            end
          end
        end
      when MapArray
        using(json_cells(array.keys)[0]) do |keys|
          values, quote = json_cells(array.values)
          using(values) do
            build_text(array) do |io, i|
              from, to = array.entry_range(i)
              io << '{'
              (from...to).each do |e|
                io << ',' if e > from
                keys.null?(e) ? (io << %("null")) : write_json(io, keys, true, e)
                io << ':'
                write_json(io, values, quote, e)
              end
              io << '}'
            end
          end
        end
      else
        unsupported(array.data_type, DataType.utf8)
      end
    end

    # The text of each value, and whether JSON needs it in quotes.
    private def json_cells(array : ColumnArray) : {Utf8ViewArray, Bool}
      type = array.data_type
      while type.dictionary? || type.run_end_encoded?
        type = type.dictionary? ? type.dict_value_type : type.run_value_type
      end
      return union_cells(array, type) if type.union?
      quote = !(type.numeric? || type.boolean? || type.nested? || type.null?)
      if type.binary? || type.fixed_size_binary?
        using(convert(array, DataType.binary_view)) do |plain|
          using(dense(plain)) do |bytes|
            bytes = bytes.as(BinaryViewArray)
            return {build_text(bytes) { |io, i| Base64.strict_encode(bytes.raw_bytes(i), io) }, true}
          end
        end
      end
      using(convert(array, DataType.utf8)) { |text| {dense(text).as(Utf8ViewArray), quote} }
    end

    # Members differ in what needs quotes, so their cells are complete JSON already.
    private def union_cells(array : ColumnArray, type : DataType) : {Utf8ViewArray, Bool}
      using(dense(array)) do |rows|
        rows = using(rows.data_type.union? ? rows.retain : convert(rows, type)) { |plain| plain.retain }
        using(rows.as(UnionArray)) do |union|
          members = [] of {Utf8ViewArray, Bool}
          begin
            union.children.each { |child| members << json_cells(child) }
            text = build_text(union) do |io, i|
              cells, quote = members[union.child_index(i)]
              write_json(io, cells, quote, union.locate(i)[1])
            end
            return {text, false}
          ensure
            members.each(&.[0].release)
          end
        end
      end
    end

    # A column that is not constant (retained).
    private def dense(array : ColumnArray) : ColumnArray
      array.is_a?(ConstantArray) ? dense_constant(array) : array.retain
    end

    private def dense_constant(array : ConstantArray) : ColumnArray
      using(dense(array.value)) { |value| Kernels.take_nullable(value, Array(Int32).new(array.length, 0), @pool) }
    end

    private def write_json(io : IO::Memory, text : Utf8ViewArray, quote : Bool, i : Int32) : Nil
      return io << "null" if text.null?(i)
      bytes = text.raw_bytes(i)
      # JSON has no numbers for these.
      quote ||= !bytes.empty? && (bytes[-1] == 'n'.ord || bytes[-1] == 'f'.ord)
      return io.write(bytes) unless quote
      raise CastError.new("Cannot write text that is not valid UTF-8 as JSON") unless Unicode.valid?(bytes)
      String.new(bytes).to_json(io)
    ensure
      Arrow.keep_alive(text)
    end

    private def json_to_list(array : Utf8ViewArray, to : DataType) : ColumnArray
      length = array.length
      offsets = AlignedBuffer.allocate((length.to_i64 + 1) * sizeof(Int32), pool: @pool, zero: false)
      keys = to.map? ? [] of String? : nil
      cells = [] of String?
      failures = [] of Int32
      begin
        target = offsets.as_ptr(Int32)
        target[0] = 0
        length.times do |i|
          unless array.null?(i)
            before = cells.size
            unless parse_elements(array.raw_bytes(i), keys, cells)
              keys.try(&.truncate(0, before))
              cells.truncate(0, before)
              failures << i
            end
          end
          target[i + 1] = cells.size
        end

        element, bad = json_elements(keys, cells, to)
        begin
          # An element that cannot be converted fails its row.
          unless bad.empty?
            length.times { |i| failures << i if (target[i]...target[i + 1]).any? { |e| bad.includes?(e) } }
          end
          validity = without_rows(array.validity, length, failures)
          begin
            list_like(offsets, element.retain, length, validity, to)
          ensure
            validity.try(&.release)
          end
        ensure
          element.release
        end
      ensure
        offsets.release
      end
    ensure
      Arrow.keep_alive(array)
    end

    # Converts the elements of lists or the keys and values of maps, and tells which of
    # them failed.
    private def json_elements(keys : Array(String?)?, cells : Array(String?), to : DataType) : {ColumnArray, Set(Int32)}
      bad = Set(Int32).new
      return {json_column(cells, to.list_element_type, bad), bad} unless keys
      key_field, value_field = to.map_fields
      children = [] of ColumnArray
      begin
        children << json_column(keys, key_field[1], bad)
        children << json_column(cells, value_field[1], bad)
        {StructArray.new([key_field[0], value_field[0]], children, cells.size, nil, entry_type(to)), bad}
      rescue ex
        children.each(&.release)
        raise ex
      end
    end

    private def json_column(cells : Array(String?), to : DataType, bad : Set(Int32)) : ColumnArray
      using(Utf8ViewArray.from_nullable(cells, pool: @pool)) do |text|
        column = from_text(text, to, json: true)
        if effective_nulls?(column) && column.null_count != text.null_count || to.dictionary?
          cells.each_with_index { |cell, i| bad << i if cell && Caster.null_at?(column, i) }
        end
        column
      end
    end

    private def effective_nulls?(column : ColumnArray) : Bool
      !column.validity.nil? || column.is_a?(NullColumnArray)
    end

    private def json_to_struct(array : Utf8ViewArray, to : DataType) : ColumnArray
      fields = to.struct_fields
      columns = Array.new(fields.size) { Array(String?).new(array.length, nil) }
      positions = Hash(String, Array(Int32)).new
      fields.each_with_index { |(name, _), i| (positions[name] ||= [] of Int32) << i }
      failures = [] of Int32
      array.length.times do |i|
        next if array.null?(i)
        next if parse_fields(array.raw_bytes(i), positions, columns, i)
        columns.each { |cells| cells[i] = nil }
        failures << i
      end
      children = [] of ColumnArray
      begin
        bad = Set(Int32).new
        columns.each_with_index { |cells, f| children << json_column(cells, fields[f][1], bad) }
        failures.concat(bad)
        validity = without_rows(array.validity, array.length, failures)
        begin
          StructArray.new(fields.map(&.[0]), children, array.length, validity, to)
        rescue ex
          validity.try(&.release)
          raise ex
        end
      rescue ex
        children.each(&.release)
        raise ex
      end
    ensure
      Arrow.keep_alive(array)
    end

    # Appends the elements of a JSON array, or the entries of an object if *keys* are
    # wanted. Returns `false` for anything else.
    private def parse_elements(bytes : Bytes, keys : Array(String?)?, cells : Array(String?)) : Bool
      with_json(bytes) do |json|
        if keys
          return false unless json.kind.begin_object?
          json.read_object do |key|
            keys << key
            cells << read_cell(json)
          end
        else
          return false unless json.kind.begin_array?
          json.read_array { cells << read_cell(json) }
        end
        true
      end
    end

    # Fields that the type lacks, or repeated ones, are an error unless values may be
    # truncated.
    private def parse_fields(bytes : Bytes, positions : Hash(String, Array(Int32)), columns : Array(Array(String?)), row : Int32) : Bool
      with_json(bytes) do |json|
        return false unless json.kind.begin_object?
        known = true
        filled = [] of Int32
        json.read_object do |key|
          cell = read_cell(json)
          # A type may have several fields of one name; they are written in order.
          if position = positions[key]?.try(&.find { |i| !filled.includes?(i) })
            columns[position][row] = cell
            filled << position
          else
            known = false
          end
        end
        known || @truncate
      end
    end

    private def with_json(bytes : Bytes, & : JSON::PullParser -> Bool) : Bool
      return false unless Unicode.valid?(bytes)
      json = JSON::PullParser.new(String.new(bytes))
      (yield json) && json.kind.eof?
    rescue JSON::Error
      false
    end

    private def read_cell(json : JSON::PullParser) : String?
      case json.kind
      when .null?
        json.read_null
        nil
      when .string?
        json.read_string
      when .bool?
        json.read_bool.to_s
      when .begin_array?, .begin_object?
        json.read_raw
      when .int?, .float?
        text = json.raw_value
        json.read_next
        text
      else
        json.raise "Expected a value, not #{json.kind}"
      end
    end

    private def decode_base64(array : Utf8ViewArray) : ColumnArray
      builder = BinaryViewArrayBuilder.new(array.length, pool: @pool)
      begin
        array.length.times do |i|
          if array.null?(i)
            builder.append_null
          else
            begin
              builder.append_bytes(Base64.decode(String.new(array.raw_bytes(i))))
            rescue Base64::Error
              @failed = true
              builder.append_null
            end
          end
        end
        builder.finish
      rescue ex
        builder.release
        raise ex
      end
    ensure
      Arrow.keep_alive(array)
    end

    # --- Unions and runs --------------------------------------------------------

    # The value of every row in the type *to*, whatever its member.
    private def pick_members(array : UnionArray, to : DataType) : ColumnArray
      return NullColumnArray.new(0) if array.children.empty? && to.null?
      return Arrow.empty_array(to, @pool) if array.children.empty?
      members = [] of ColumnArray
      begin
        array.children.each { |child| members << convert(child, to) }
        rows = Array({Int32, Int32}).new(array.length) { |i| {array.child_index(i), array.locate(i)[1]} }
        Kernels.interleave(members, rows, @pool)
      ensure
        members.each(&.release)
      end
    end

    # Members correspond by type id.
    private def convert_union(array : UnionArray, to : DataType) : ColumnArray
      from = array.data_type
      ids = to.union_type_ids || [] of Int8
      types = to.child_types || [] of DataType
      unsupported(from, to) unless from.union_type_ids.try(&.sort) == ids.sort
      Handles.collect do |handles|
        members = ids.map_with_index { |id, i| handles.add(convert(array.child_of(id), types[i])).as(ColumnArray) }
        offsets : AlignedBuffer? = nil
        if to.union_mode.try(&.dense?)
          offsets = handles.add(array.offsets.try(&.retain) || row_numbers(array.length))
        elsif array.mode.dense?
          members = members.map_with_index { |member, i| handles.add(spread_member(array, ids[i], member)).as(ColumnArray) }
        end
        result = UnionArray.new(array.type_ids.retain, members.map(&.retain), array.length, to, offsets.try(&.retain))
        handles.release
        result.as(ColumnArray)
      end
    end

    private def row_numbers(length : Int32) : AlignedBuffer
      buffer = AlignedBuffer.allocate(length.to_i64 * sizeof(Int32), pool: @pool, zero: false)
      length.times { |i| buffer.as_ptr(Int32)[i] = i }
      buffer
    end

    # One element of *member* per row of a dense union: any for rows of other members.
    private def spread_member(array : UnionArray, id : Int8, member : ColumnArray) : ColumnArray
      other = member.length == 0 ? -1 : 0
      rows = Array(Int32).new(array.length) { |i| array.type_id(i) == id ? array.locate(i)[1] : other }
      Kernels.take_nullable(member, rows, @pool)
    end

    private def decode_runs(array : RunEndEncodedArray, to : DataType) : ColumnArray
      using(convert(array.values, to)) do |values|
        using(array.value_indices(@pool)) { |rows| Kernels.take(values, rows, @pool) }
      end
    end

    # Run-end encodes any column; equal neighbours, by their bytes, share a run.
    private def convert_runs(array : ColumnArray, to : DataType) : ColumnArray
      case array
      when RunEndEncodedArray
        ends = [] of Int32
        first = array.length == 0 ? 0 : array.physical_index(0)
        array.each_run { |row, count, _| ends << row + count }
        return using(array.values.slice(first, ends.size)) { |values| using(convert(values, to.run_value_type)) { |cells| run_array(ends, cells.retain, array.length, to) } }
      when ConstantArray
        ends = array.length == 0 ? [] of Int32 : [array.length]
        return using(convert(array.value, to.run_value_type)) { |value| run_array(ends, value.slice(0, ends.size), array.length, to) }
      end
      using(convert(array, to.run_value_type)) do |values|
        starts = run_starts(values)
        ends = starts.map_with_index { |_, i| starts[i + 1]?.try(&.to_i32) || values.length }
        rows = SelectionVector.from_indices(starts, pool: @pool)
        run_array(ends, using(rows) { Kernels.take(values, rows, @pool) }, values.length, to)
      end
    end

    # Takes over *values*.
    private def run_array(ends : Array(Int32), values : ColumnArray, length : Int32, to : DataType) : ColumnArray
      Handles.collect do |handles|
        handles.add(values)
        run_ends = case to.run_end_type.kind
                   when .int16?
                     raise CastError.new("#{length} rows do not fit the run ends of #{to}") if length > Int16::MAX
                     Int16Array.from_values(ends.map(&.to_i16), pool: @pool)
                   when .int32? then Int32Array.from_values(ends, pool: @pool)
                   else              Int64Array.from_values(ends.map(&.to_i64), pool: @pool)
                   end
        RunEndEncodedArray.new(handles.add(run_ends.as(ColumnArray)), values, length, 0, to).as(ColumnArray)
      end
    end

    # The rows that differ from the one before them.
    private def run_starts(array : ColumnArray) : Array(UInt32)
      {% begin %}
        case array
        when NullColumnArray then array.length == 0 ? [] of UInt32 : [0_u32]
        when BooleanArray    then run_starts(array) { |i, j| array.raw_value(i) == array.raw_value(j) }
        when Decimal128Array then run_starts(array, array.values_ptr)
        {% for t in [Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Int256] %}
          when PrimitiveArray({{t}}) then run_starts(array, array.values_ptr)
        {% end %}
        when Float16Array then run_starts(array, array.values_ptr.as(Pointer(UInt16)))
        when Float32Array then run_starts(array, array.values_ptr.as(Pointer(UInt32)))
        when Float64Array then run_starts(array, array.values_ptr.as(Pointer(UInt64)))
        when Utf8ViewArray, BinaryViewArray, FixedSizeBinaryArray
          run_starts(array) { |i, j| array.raw_bytes(i) == array.raw_bytes(j) }
        else
          run_starts(array) do |i, j|
            using(array.slice(i, 1)) { |a| using(array.slice(j, 1)) { |b| a.value_equal?(b) } }
          end
        end
      {% end %}
    ensure
      Arrow.keep_alive(array)
    end

    private def run_starts(array : ColumnArray, values : Pointer(T)) : Array(UInt32) forall T
      run_starts(array) { |i, j| values[i] == values[j] }
    end

    private def run_starts(array : ColumnArray, & : Int32, Int32 -> Bool) : Array(UInt32)
      starts = [] of UInt32
      validity = array.validity
      array.length.times do |i|
        if i > 0
          null = validity ? validity.null?(i) : false
          same = null == (validity ? validity.null?(i - 1) : false) && (null || yield(i - 1, i))
          next if same
        end
        starts << i.to_u32
      end
      starts
    end

    # --- Finding failures -----------------------------------------------------

    # First row whose value was lost in the conversion of *source* to *result*.
    def self.lost_row(source : ColumnArray, result : ColumnArray) : Int32?
      (0...source.length).find { |i| lost?(source, i, result, i) }
    end

    private def self.lost?(source : ColumnArray, i : Int32, result : ColumnArray, j : Int32) : Bool
      return false if null_at?(source, i)
      return true if null_at?(result, j)
      source, i = resolve(source, i)
      result, j = resolve(result, j)
      if source.is_a?(StructArray) && result.is_a?(StructArray)
        return struct_lost?(source, i, result, j, false)
      end
      from = elements_at(source, i)
      to = elements_at(result, j)
      return false unless from && to
      entries = source.is_a?(MapArray) || result.is_a?(MapArray)
      elements_lost?(from[0], from[1], to[0], to[1], entries)
    end

    # The elements of a list-like row.
    private def self.elements_at(array : ColumnArray, i : Int32) : {ColumnArray, {Int32, Int32}}?
      case array
      when ListArray, ListViewArray, FixedSizeListArray then {array.values, array.value_range(i)}
      when MapArray                                     then {array.entries.as(ColumnArray), array.entry_range(i)}
      end
    end

    private def self.elements_lost?(source : ColumnArray, from : {Int32, Int32}, result : ColumnArray, to : {Int32, Int32}, entries : Bool) : Bool
      (0...from[1] - from[0]).any? do |k|
        i = from[0] + k
        j = to[0] + k
        if entries && source.is_a?(StructArray) && result.is_a?(StructArray)
          source.valid?(i) && (result.null?(j) || struct_lost?(source, i, result, j, true))
        else
          lost?(source, i, result, j)
        end
      end
    end

    private def self.struct_lost?(source : StructArray, i : Int32, result : StructArray, j : Int32, by_position : Bool) : Bool
      field_sources(source.field_names, result.field_names, by_position).each_with_index.any? do |field, target|
        !field.nil? && lost?(source.children[field], i, result.children[target], j)
      end
    end

    private def self.resolve(array : ColumnArray, i : Int32) : {ColumnArray, Int32}
      loop do
        case array
        when ConstantArray      then array, i = array.value, 0
        when DictionaryArray    then array, i = array.values, array.key_at(i)
        when RunEndEncodedArray then array, i = array.values, array.physical_index(i)
        when UnionArray         then array, i = array.locate(i)
        else                         return {array, i}
        end
      end
    end

    # Whether the value itself is null: also for a null value of a dictionary.
    def self.null_at?(array : ColumnArray, i : Int32) : Bool
      return true if array.null?(i)
      case array
      when ConstantArray      then null_at?(array.value, 0)
      when DictionaryArray    then null_at?(array.values, array.key_at(i))
      when RunEndEncodedArray then null_at?(array.values, array.physical_index(i))
      when UnionArray         then null_at?(*array.locate(i))
      else                         false
      end
    end
  end
end
