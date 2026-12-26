module Arrow
  # Text forms of Arrow values, shared by the casts from and to strings.
  #
  # The `parse_*` methods return `nil` for anything but the documented syntax; they
  # never raise and never read outside of the given bytes.
  # :nodoc:
  module CastText
    extend self

    # Reads a byte slice from left to right.
    struct Scanner
      getter pos : Int32

      def initialize(@bytes : Bytes, @pos : Int32 = 0)
      end

      def done? : Bool
        @pos >= @bytes.size
      end

      def peek : UInt8
        @pos < @bytes.size ? @bytes.unsafe_fetch(@pos) : 0_u8
      end

      def digit? : Bool
        0x30_u8 <= peek <= 0x39_u8
      end

      def accept(char : Char) : Bool
        return false if done? || peek != char.ord
        @pos += 1
        true
      end

      # `true` for a minus sign, `false` for a plus sign or none.
      def negative : Bool
        return true if accept('-')
        accept('+')
        false
      end

      # A number of exactly *count* digits.
      def digits(count : Int32) : Int32?
        value = 0
        count.times do
          return nil unless digit?
          value = value * 10 + (peek - 0x30)
          @pos += 1
        end
        value
      end

      # A number of at least one digit, below 10^18.
      def number : Int64?
        return nil unless digit?
        value = 0_i64
        while digit?
          return nil if value >= 100_000_000_000_000_000_i64
          value = value * 10 + (peek - 0x30)
          @pos += 1
        end
        value
      end

      # The digits after a decimal point as a multiple of 10^-*scale*; `nil` if there
      # are none, or more than *scale*.
      def fraction(scale : Int32) : Int64?
        return nil unless digit?
        value = 0_i64
        scale.times do
          value *= 10
          next unless digit?
          value += peek - 0x30
          @pos += 1
        end
        digit? ? nil : value
      end
    end

    # Whether *bytes* are valid UTF-8.
    @[AlwaysInline]
    def valid_utf8?(bytes : Bytes) : Bool
      high = 0_u8
      if bytes.size <= 32
        # Short text is mostly ASCII, which needs no decoder.
        bytes.each { |byte| high |= byte }
        return true if high < 0x80
      end
      Unicode.valid?(bytes)
    end

    # --- Booleans and numbers -------------------------------------------------

    def parse_bool(bytes : Bytes) : Bool?
      case bytes.size
      when 1
        return true if bytes[0] == '1'.ord
        return false if bytes[0] == '0'.ord
      when 4 then return true if same_letters?(bytes, "true")
      when 5 then return false if same_letters?(bytes, "false")
      end
      nil
    end

    # Decimal digits with an optional minus sign, or the bits in hexadecimal (`0xFF`).
    def parse_int(bytes : Bytes, type : T.class) : T? forall T
      return parse_hex(bytes[2, bytes.size - 2], type) if bytes.size > 2 && bytes[0] == '0'.ord && (bytes[1] | 0x20) == 'x'.ord
      negative = bytes.size > 0 && bytes[0] == '-'.ord
      i = negative ? 1 : 0
      return nil if i == bytes.size
      return nil if negative && T::MIN == 0
      limit = T::MAX.to_u64 + (negative ? 1 : 0)
      value = 0_u64
      while i < bytes.size
        digit = bytes.unsafe_fetch(i) &- 0x30_u8
        return nil if digit > 9 || value > (limit &- digit) // 10
        value = value &* 10 &+ digit
        i &+= 1
      end
      T.new!(negative ? 0_u64 &- value : value)
    end

    private def parse_hex(bytes : Bytes, type : T.class) : T? forall T
      return nil if bytes.size > sizeof(T) * 2
      value = 0_u64
      bytes.each do |byte|
        digit = byte.unsafe_chr.to_i?(16)
        return nil unless digit
        value = (value << 4) | digit
      end
      T.new!(value)
    end

    # Decimal or scientific notation, `inf`, `infinity` or `nan` in any case. Values
    # beyond the largest number give infinity, as IEEE 754 rounding asks for.
    def parse_float(bytes : Bytes, type : T.class) : T? forall T
      short = parse_short_float(bytes, T)
      return short if short
      start = bytes.size > 0 && (bytes[0] == '-'.ord || bytes[0] == '+'.ord) ? 1 : 0
      negative = start == 1 && bytes[0] == '-'.ord
      rest = bytes + start
      if (rest.size == 3 && same_letters?(rest, "inf")) || (rest.size == 8 && same_letters?(rest, "infinity"))
        return negative ? -T::INFINITY : T::INFINITY
      end
      return T::NAN if rest.size == 3 && same_letters?(rest, "nan")
      number = split_number(rest)
      return nil unless number
      exact = parse_exact_float(number, T)
      return negative ? -exact : exact if exact
      parsed = {% if T == Float32 %} String.new(bytes).to_f32? {% else %} String.new(bytes).to_f64? {% end %}
      return parsed if parsed
      # Only magnitudes out of range are left: zero for tiny numbers.
      nonzero = number.digits.any? { |byte| 0x31 <= byte <= 0x39 }
      value = nonzero && significant_digits(number)[0] > 0 ? T::INFINITY : T.zero
      negative ? -value : value
    end

    # Digits with an optional decimal point, few enough to be exact, in one pass.
    private def parse_short_float(bytes : Bytes, type : T.class) : T? forall T
      size = bytes.size
      return nil unless 0 < size <= 20
      negative = bytes[0] == '-'.ord
      start = i = negative ? 1 : 0
      point = -1
      value = 0_u64
      while i < size
        digit = bytes.unsafe_fetch(i) &- 0x30_u8
        if digit <= 9
          value = value &* 10 &+ digit
        elsif bytes.unsafe_fetch(i) == '.'.ord && point < 0
          point = i
        else
          return nil
        end
        i &+= 1
      end
      digits = i - start - (point < 0 ? 0 : 1)
      return nil if digits == 0 || digits > 18 || value > (1_u64 << (sizeof(T) == 4 ? 24 : 53))
      power = point < 0 ? 0 : i - point - 1
      return nil if power > (sizeof(T) == 4 ? 10 : 22)
      number = T.new(value) / T.new(POWERS.to_unsafe[power])
      negative ? -number : number
    end

    # Most numbers are a small integer and a small power of ten. Both are exact, so that
    # one operation rounds correctly.
    private def parse_exact_float(number : NumberParts, type : T.class) : T? forall T
      return nil if number.digits.size > 18
      value = 0_i64
      number.digits.each { |byte| value = value * 10 + (byte - 0x30) unless byte == '.'.ord }
      power = number.exponent - Math.max(number.digits.size - number.point - 1, 0)
      return nil if value > (1_i64 << (sizeof(T) == 4 ? 24 : 53)) || power.abs > (sizeof(T) == 4 ? 10 : 22)
      factor = T.new(POWERS.to_unsafe[power.abs])
      power < 0 ? T.new(value) / factor : T.new(value) * factor
    end

    # Like `parse_float`, rounded once from the exact number.
    def parse_half(bytes : Bytes) : Float16?
      double = parse_float(bytes, Float64)
      return nil unless double
      return Float16.new(double) unless between_halves?(double)
      number = split_number(bytes[0] == '-'.ord || bytes[0] == '+'.ord ? bytes + 1 : bytes)
      return nil unless number
      # The digits decide in which direction the number leaves the tie.
      magnitude = double.abs
      order = significant_digits(number) <=> significant_digits(magnitude)
      magnitude = magnitude.next_float if order > 0
      magnitude = magnitude.prev_float if order < 0
      Float16.new(double < 0 ? -magnitude : magnitude)
    end

    # Whether *value* is exactly in the middle of two neighbouring `Float16`.
    def between_halves?(value : Float64) : Bool
      magnitude = value.abs
      return false unless 0 < magnitude < 65_536
      exponent = Math.max(((magnitude.unsafe_as(UInt64) >> 52) & 0x7FF).to_i32 - 1023, -14)
      halves = magnitude * (2.0 ** (11 - exponent))
      halves == halves.floor && halves.to_i64.odd?
    end

    # Position of the decimal point and the digits from the first to the last that is not
    # zero, which compare like the numbers.
    private def significant_digits(number : NumberParts) : {Int32, String}
      digits = String.new(number.digits).delete('.')
      zeros = digits.size - digits.lstrip('0').size
      {number.point + number.exponent - zeros, digits.strip('0')}
    end

    # For a multiple of 2^-25.
    private def significant_digits(value : Float64) : {Int32, String}
      digits = ((value * 33_554_432.0).to_i128 * 298_023_223_876_953_125_i128).to_s
      {digits.size - 25, digits.strip('0')}
    end

    private POWERS = StaticArray(Float64, 23).new { |i| "1e#{i}".to_f64 }

    record NumberParts, digits : Bytes, point : Int32, exponent : Int32

    # Checks `123.45e-6` without sign. *digits* include the point, whose position is
    # *point*, or the size of *digits* without one.
    private def split_number(bytes : Bytes) : NumberParts?
      size = bytes.size
      i = 0
      point = -1
      count = 0
      while i < size
        byte = bytes.unsafe_fetch(i)
        if 0x30 <= byte <= 0x39
          count += 1
        elsif byte == '.'.ord && point < 0
          point = i
        else
          break
        end
        i += 1
      end
      return nil if count == 0
      digits = bytes[0, i]
      exponent = 0
      if i < size
        return nil unless (bytes[i] | 0x20) == 'e'.ord
        i += 1
        negative = false
        if i < size && (bytes[i] == '-'.ord || bytes[i] == '+'.ord)
          negative = bytes[i] == '-'.ord
          i += 1
        end
        return nil if i == size
        while i < size
          byte = bytes.unsafe_fetch(i)
          return nil unless 0x30 <= byte <= 0x39
          # Far beyond any type; the cap keeps the sum with a digit count in range.
          exponent = Math.min(exponent * 10 + (byte - 0x30), 100_000_000)
          i += 1
        end
        exponent = -exponent if negative
      end
      NumberParts.new(digits, point < 0 ? digits.size : point, exponent)
    end

    # Decimal or scientific notation. Digits beyond *scale* must be zero, unless
    # *truncate* allows to drop them.
    def parse_decimal(bytes : Bytes, precision : Int32, scale : Int32, truncate : Bool, type : N.class) : N? forall N
      negative = bytes.size > 0 && bytes[0] == '-'.ord
      value = N.zero
      # Digits are collected in groups that fit a machine word.
      group = 0_u64
      count = 0
      zeros = each_decimal_digit(bytes, scale, truncate) do |digit|
        return nil if count == precision
        group = group &* 10 &+ digit
        count &+= 1
        if count == 18 || count == 36 || count == 54 || count == 72
          value = value * power_of_ten(18, N) + N.new(group)
          group = 0_u64
        end
      end
      return nil unless zeros
      if count > 0
        # Zeros that the exponent adds.
        return nil if zeros + count > precision
        value = count < 18 ? N.new(group) : value * power_of_ten(count % 18, N) + N.new(group)
        value *= power_of_ten(zeros.to_i32, N) if zeros > 0
      end
      negative ? -value : value
    end

    @[AlwaysInline]
    private def power_of_ten(exponent : Int32, type : N.class) : N forall N
      {% if N == Int256 %}
        Int256.pow10(exponent)
      {% else %}
        Decimal128Array::POW10_U128[exponent].to_i128!
      {% end %}
    end

    # Yields the digits of a number in units of its last place at *scale*, from the first
    # that is not zero. Returns how many zeros follow them, or `nil` for malformed text
    # and if digits other than zero are left without *truncate*.
    @[AlwaysInline]
    private def each_decimal_digit(bytes : Bytes, scale : Int32, truncate : Bool, & : UInt8 ->) : Int64?
      bytes += 1 if bytes.size > 0 && (bytes[0] == '-'.ord || bytes[0] == '+'.ord)
      number = split_number(bytes)
      return nil unless number
      # Power of ten of the next digit.
      power = number.point.to_i64 + number.exponent + scale - 1
      last_power = 0_i64
      started = false
      number.digits.each do |byte|
        next if byte == '.'.ord
        digit = byte - 0x30
        if power >= 0
          if started || digit != 0
            started = true
            yield digit
          end
          last_power = power
        elsif digit != 0 && !truncate
          return nil
        end
        power -= 1
      end
      last_power
    end

    # Shortest digits that read back as the same number: `1.5`, `1000`, `1e+20`,
    # `1.5e-7`, `nan`, `inf`, `-0`. Overwrites *scratch*.
    def write_float(io : IO, value : Float32 | Float64, scratch : IO::Memory) : Nil
      return io << "nan" if value.nan?
      io << '-' if value.sign_bit < 0
      return io << "inf" if value.infinite?
      return io << '0' if value == 0

      # The number as digits and the position of the decimal point.
      buffer = uninitialized UInt8[32]
      count = 0
      point = 0
      exponent = 0
      seen_point = false
      scratch.clear
      value.abs.to_s(scratch)
      source = scratch.to_slice
      source.each_with_index do |byte, i|
        if byte == '.'.ord
          seen_point = true
        elsif byte == 'e'.ord
          tail = source + i + 1
          tail += 1 if tail[0] == '+'.ord
          exponent = parse_int(tail, Int32) || 0
          break
        elsif count > 0 || byte != '0'.ord
          buffer[count] = byte
          count += 1
          point += 1 unless seen_point
        elsif seen_point
          point -= 1 # a zero between the point and the first digit
        end
      end
      write_digits(io, buffer.to_slice[0, count], point + exponent)
    end

    # :ditto:
    def write_float(io : IO, value : Float16, scratch : IO::Memory) : Nil
      exact = value.to_f64
      return write_float(io, exact, scratch) if exact == 0 || !exact.finite?
      io << '-' if exact < 0
      exact = exact.abs
      power = Math.log10(exact).floor.to_i32
      # Five digits are enough to tell every value from its neighbours.
      (1..5).each do |count|
        unit = 10.0 ** (power - count + 1)
        digits = (exact / unit).round.to_i32
        next unless count == 5 || Float16.new(digits * unit) == Float16.new(exact)
        text = digits.to_s
        return write_digits(io, text.to_slice, power - count + 1 + text.size)
      end
    end

    # Writes a number given as digits, the first of them not zero, and the position of
    # the decimal point.
    private def write_digits(io : IO, digits : Bytes, point : Int32) : Nil
      count = digits.size
      while count > 1 && digits[count - 1] == '0'.ord
        count -= 1
      end
      digits = digits[0, count]
      power = point - 1
      if -6 <= power < 10
        if point <= 0
          io << "0."
          (-point).times { io << '0' }
          io.write(digits)
        elsif count <= point
          io.write(digits)
          (point - count).times { io << '0' }
        else
          io.write(digits[0, point])
          io << '.'
          io.write(digits + point)
        end
      else
        io.write(digits[0, 1])
        if count > 1
          io << '.'
          io.write(digits + 1)
        end
        io << 'e' << (power < 0 ? '-' : '+') << power.abs
      end
    end

    # *letters* must be lower case and as long as *bytes*.
    private def same_letters?(bytes : Bytes, letters : String) : Bool
      expected = letters.to_slice
      bytes.size.times.all? { |i| (bytes[i] | 0x20) == expected[i] }
    end

    # --- Dates and times ------------------------------------------------------

    SECONDS_PER_DAY = 86_400_i64

    # Days since 1970-01-01 of a date in the proleptic Gregorian calendar.
    def days_from_civil(year : Int64, month : Int32, day : Int32) : Int64
      year -= 1 if month <= 2
      era = year // 400
      year_of_era = year - era * 400
      day_of_year = (153 * (month + (month > 2 ? -3 : 9)) + 2) // 5 + day - 1
      era * 146_097 + year_of_era * 365 + year_of_era // 4 - year_of_era // 100 + day_of_year - 719_468
    end

    # Everything below writes at a pointer and returns the position after the text, which
    # has at most this many bytes.
    MAX_TEXT = 64

    # Year, month and day of a number of days since 1970-01-01.
    @[AlwaysInline]
    def civil_from_days(days : Int64) : {Int64, Int32, Int32}
      # Counting from 400 * 2^31 years earlier leaves no negative number.
      shifted = (days &+ 719_468 &+ (146_097_i64 << 31)).to_u64!
      era = shifted // 146_097
      day_of_era = shifted &- era &* 146_097
      year_of_era = (day_of_era &- day_of_era // 1460 &+ day_of_era // 36_524 &- day_of_era // 146_096) // 365
      day_of_year = day_of_era &- (365_u64 &* year_of_era &+ year_of_era // 4 &- year_of_era // 100)
      month_from_march = (5_u64 &* day_of_year &+ 2) // 153
      day = (day_of_year &- (153_u64 &* month_from_march &+ 2) // 5 &+ 1).to_i32!
      month = (month_from_march < 10 ? month_from_march &+ 3 : month_from_march &- 9).to_i32!
      year = (year_of_era &+ era &* 400).to_i64! &- (400_i64 << 31)
      {month <= 2 ? year &+ 1 : year, month, day}
    end

    # `YYYY-MM-DD`; years outside of 0..9999 have a sign or more digits.
    @[AlwaysInline]
    def put_date(p : Pointer(UInt8), days : Int64) : Pointer(UInt8)
      year, month, day = civil_from_days(days)
      if 0 <= year <= 9999
        put_pair(p, year.to_i32! // 100)
        put_pair(p + 2, year.to_i32! % 100)
        p += 4
      else
        if year < 0
          p.value = '-'.ord.to_u8
          p += 1
        end
        p = year.abs > 9999 ? put_int(p, year.abs) : put_padded(p, year.abs, 4)
      end
      p[0] = p[3] = '-'.ord.to_u8
      put_pair(p + 1, month)
      put_pair(p + 4, day)
      p + 6
    end

    def parse_date(bytes : Bytes) : Int64?
      if bytes.size == 10 && (days = common_date(bytes.to_unsafe))
        return days
      end
      scanner = Scanner.new(bytes)
      days = scan_date(pointerof(scanner))
      scanner.done? ? days : nil
    end

    # The days of a valid `YYYY-MM-DD` in the ten bytes at *p*.
    @[AlwaysInline]
    private def common_date(p : Pointer(UInt8)) : Int64?
      invalid = (p[4] ^ '-'.ord) | (p[7] ^ '-'.ord)
      year = pair_at(p, pointerof(invalid)) &* 100 &+ pair_at(p + 2, pointerof(invalid))
      month = pair_at(p + 5, pointerof(invalid))
      day = pair_at(p + 8, pointerof(invalid))
      return nil unless invalid == 0 && 1 <= month <= 12 && 1 <= day && (day <= 28 || day <= days_in_month(year.to_i64, month))
      # Unsigned, from March of year -400 on.
      year &-= 1 if month <= 2
      years = (year &+ 400).to_u32!
      day_of_year = (153_u32 &* (month &+ (month > 2 ? -3 : 9)).to_u32! &+ 2) // 5 &+ day &- 1
      (365_u32 &* years &+ years // 4 &- years // 100 &+ years // 400 &+ day_of_year).to_i64! &- 719_468 &- 146_097
    end

    # Two digits; sets bits of *invalid* for anything else.
    @[AlwaysInline]
    private def pair_at(p : Pointer(UInt8), invalid : Pointer(UInt8)) : Int32
      tens = p[0] &- 0x30
      ones = p[1] &- 0x30
      invalid.value |= 1_u8 if tens > 9 || ones > 9
      tens.to_i32 &* 10 &+ ones
    end

    private def scan_date(scanner : Pointer(Scanner)) : Int64?
      negative = scanner.value.negative
      start = scanner.value.pos
      year = scanner.value.number
      width = scanner.value.pos - start
      return nil unless year && width >= 4 && (width == 4 || year > 9999) && year <= 1_000_000_000_000
      year = -year if negative
      return nil unless scanner.value.accept('-')
      month = scanner.value.digits(2)
      return nil unless month && 1 <= month <= 12 && scanner.value.accept('-')
      day = scanner.value.digits(2)
      return nil unless day && 1 <= day <= days_in_month(year, month)
      days_from_civil(year, month, day)
    end

    private def days_in_month(year : Int64, month : Int32) : Int32
      case month
      when 2           then year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
      when 4, 6, 9, 11 then 30
      else                  31
      end
    end

    # `YYYY-MM-DD HH:MM:SS` and the digits of the unit, then `Z` or the offset of *zone*.
    @[AlwaysInline]
    def put_timestamp(p : Pointer(UInt8), ticks : Int64, digits : Int32, zone : Zone?) : Pointer(UInt8)
      seconds, fraction = floor_divmod(ticks, TICKS.to_unsafe[digits])
      offset = 0
      if zone && !zone.utc?
        # Old local mean times have odd seconds, which `±HHMM` cannot express. Leaving
        # them out of the clock as well keeps the instant exact.
        offset = zone.offset_at(seconds)
        offset -= offset.remainder(60)
      end
      # Split first: the sum could exceed 64 bits.
      days, second = floor_divmod(seconds, SECONDS_PER_DAY)
      if offset != 0
        carry, second = floor_divmod(second &+ offset, SECONDS_PER_DAY)
        days &+= carry
      end
      p = put_date(p, days)
      p.value = ' '.ord.to_u8
      p = put_clock(p + 1, second.to_i32!, fraction, digits)
      return p unless zone
      if zone.utc?
        p.value = 'Z'.ord.to_u8
        return p + 1
      end
      p.value = (offset < 0 ? '-' : '+').ord.to_u8
      put_pair(p + 1, offset.abs // 3600)
      put_pair(p + 3, offset.abs % 3600 // 60)
      p + 5
    end

    # `HH:MM:SS` and the digits of the unit. *ticks* outside of a day are taken modulo one.
    @[AlwaysInline]
    def put_time(p : Pointer(UInt8), ticks : Int64, digits : Int32) : Pointer(UInt8)
      seconds, fraction = floor_divmod(ticks, TICKS.to_unsafe[digits])
      put_clock(p, floor_divmod(seconds, SECONDS_PER_DAY)[1].to_i32!, fraction, digits)
    end

    # Powers of ten: ticks per second by the number of digits after the point.
    TICKS = StaticArray(Int64, 10).new { |i| 10_i64 ** i }

    @[AlwaysInline]
    def floor_divmod(value : Int64, by : Int64) : {Int64, Int64}
      quotient = value.unsafe_div(by)
      rest = value &- quotient &* by
      rest < 0 ? {quotient &- 1, rest &+ by} : {quotient, rest}
    end

    @[AlwaysInline]
    private def put_clock(p : Pointer(UInt8), second : Int32, fraction : Int64, digits : Int32) : Pointer(UInt8)
      rest = second.to_u32!
      p[2] = p[5] = ':'.ord.to_u8
      put_pair(p, (rest // 3600).to_i32!)
      put_pair(p + 3, (rest % 3600 // 60).to_i32!)
      put_pair(p + 6, (rest % 60).to_i32!)
      return p + 8 if digits == 0
      p[8] = '.'.ord.to_u8
      put_padded(p + 9, fraction, digits)
    end

    # The digits of 0..99, two bytes each.
    private PAIRS = StaticArray(UInt8, 200).new { |i| 0x30_u8 + (i.even? ? i // 20 : i // 2 % 10) }

    @[AlwaysInline]
    private def put_pair(p : Pointer(UInt8), value : Int32) : Nil
      source = PAIRS.to_unsafe + value &* 2
      p[0] = source[0]
      p[1] = source[1]
    end

    # A number that is not negative with at least *width* digits.
    @[AlwaysInline]
    private def put_padded(p : Pointer(UInt8), value : Int64, width : Int32) : Pointer(UInt8)
      rest = value.to_u64!
      at = width
      while at > 0
        at &-= 1
        p[at] = 0x30_u8 &+ (rest % 10).to_u8!
        rest //= 10
      end
      p + width
    end

    # A number in decimal digits.
    @[AlwaysInline]
    def put_int(p : Pointer(UInt8), value : T) : Pointer(UInt8) forall T
      {% if T == Int8 || T == Int16 || T == Int32 || T == Int64 %}
        if value < 0
          p.value = '-'.ord.to_u8
          return put_digits(p + 1, 0_u64 &- value.to_i64!.to_u64!)
        end
      {% end %}
      put_digits(p, value.to_u64!)
    end

    @[AlwaysInline]
    private def put_digits(p : Pointer(UInt8), value : UInt64) : Pointer(UInt8)
      size = 1
      power = 10_u64
      while value >= power
        size &+= 1
        break if size == 20
        power &*= 10
      end
      at = size
      while at >= 2
        at &-= 2
        put_pair(p + at, (value % 100).to_i32!)
        value //= 100
      end
      p[0] = 0x30_u8 &+ value.to_u8! if at == 1
      p + size
    end

    # A date, then optionally `T` or a space and `HH[:MM[:SS[.fraction]]]`. With
    # *zoned* the text must end in `Z`, `+HH`, `+HHMM` or `+HH:MM`, without it must not.
    def parse_timestamp(bytes : Bytes, unit : TimeUnit, zoned : Bool) : Int64?
      digits = fraction_digits(unit)
      second = 0
      fraction = 0_i64
      if days = common_timestamp(bytes, pointerof(second))
        scanner = Scanner.new(bytes, 19)
        if scanner.accept('.')
          fraction = scanner.fraction(digits) || return nil
        end
        clock = true
      else
        scanner = Scanner.new(bytes)
        days = scan_date(pointerof(scanner))
        return nil unless days
        clock = scanner.accept('T') || scanner.accept(' ')
        if clock
          time = scan_clock(pointerof(scanner), digits, minutes: false)
          return nil unless time
          second, fraction = time
        end
      end
      if clock && zoned
        offset = scan_offset(pointerof(scanner))
        return nil unless offset
        second -= offset
      elsif zoned
        return nil
      end
      return nil unless scanner.done?
      ticks = (days.to_i128 * SECONDS_PER_DAY + second) * 10_i64 ** digits + fraction
      Int64::MIN <= ticks <= Int64::MAX ? ticks.to_i64! : nil
    end

    # The days and seconds of a valid `YYYY-MM-DD HH:MM:SS` at the start of *bytes*.
    @[AlwaysInline]
    private def common_timestamp(bytes : Bytes, second : Pointer(Int32)) : Int64?
      return nil if bytes.size < 19
      p = bytes.to_unsafe
      return nil unless p[10] == ' '.ord || p[10] == 'T'.ord
      invalid = (p[13] ^ ':'.ord) | (p[16] ^ ':'.ord)
      hours = pair_at(p + 11, pointerof(invalid))
      minutes = pair_at(p + 14, pointerof(invalid))
      seconds = pair_at(p + 17, pointerof(invalid))
      return nil unless invalid == 0 && hours < 24 && minutes < 60 && seconds < 60
      second.value = hours &* 3600 &+ minutes &* 60 &+ seconds
      common_date(p)
    end

    # `HH[:MM[:SS[.fraction]]]` as seconds and ticks; the minutes may be required.
    private def scan_clock(scanner : Pointer(Scanner), digits : Int32, minutes : Bool) : {Int32, Int64}?
      hour = scanner.value.digits(2)
      return nil unless hour && hour < 24
      second = hour * 3600
      fraction = 0_i64
      return minutes ? nil : {second, fraction} unless scanner.value.accept(':')
      minute = scanner.value.digits(2)
      return nil unless minute && minute < 60
      second += minute * 60
      if scanner.value.accept(':')
        sec = scanner.value.digits(2)
        return nil unless sec && sec < 60
        second += sec
        if scanner.value.accept('.')
          fraction = scanner.value.fraction(digits) || return nil
        end
      end
      {second, fraction}
    end

    # `HH:MM[:SS[.fraction]]` in ticks since midnight.
    def parse_time(bytes : Bytes, unit : TimeUnit) : Int64?
      digits = fraction_digits(unit)
      scanner = Scanner.new(bytes)
      time = scan_clock(pointerof(scanner), digits, minutes: true)
      return nil unless time && scanner.done?
      time[0].to_i64 * TICKS[digits] + time[1]
    end

    # Seconds east of UTC of `Z` or `±HH[[:]MM]`.
    private def scan_offset(scanner : Pointer(Scanner)) : Int32?
      return 0 if scanner.value.accept('Z')
      negative = scanner.value.accept('-')
      return nil unless negative || scanner.value.accept('+')
      hour = scanner.value.digits(2)
      return nil unless hour && hour < 24
      minute = 0
      unless scanner.value.done?
        scanner.value.accept(':')
        minute = scanner.value.digits(2)
        return nil unless minute && minute < 60
      end
      offset = hour * 3600 + minute * 60
      negative ? -offset : offset
    end

    def fraction_digits(unit : TimeUnit) : Int32
      unit.value.to_i32 * 3
    end

    # Time zone of a timestamp type: a name of the tz database or a fixed offset.
    class Zone
      # Beyond every transition listed in the tz database.
      private DISTANT_FUTURE = 100_000_000_000_i64

      getter? utc : Bool
      @fixed : Int32?
      @location : Time::Location

      def initialize(name : String)
        @utc = name == "UTC"
        @fixed = @utc ? 0 : CastText.parse_offset(name.to_slice)
        @location = @fixed ? Time::Location::UTC : Zone.load_location(name)
      end

      # The zones read so far, which are never changed or looked up themselves, by the
      # directory that takes precedence and their name.
      private LOADED  = {} of {String?, String} => Time::Location
      private LOADING = Mutex.new

      # A `Time::Location` remembers the last zone it found in several steps, so contexts
      # that ran in parallel would read each other's. The shallow copy has its own memory.
      protected def self.load_location(name : String) : Time::Location
        override = ENV["TZDIR"]? || ENV["ZONEINFO"]?
        LOADING.synchronize { LOADED[{override, name}] ||= read_location(name, override) }.dup
      rescue ex : Time::Location::InvalidLocationNameError | Time::Location::InvalidTZDataError | IO::Error | ArgumentError
        raise CastError.new("Unknown time zone #{name.inspect}")
      end

      # Reads the file of the zone here, since `Time::Location.load` keeps what it loads in
      # a table without a lock, which other code of the application may be changing.
      # Archives and the special names of the standard library are left to it.
      private def self.read_location(name : String, override : String?) : Time::Location
        unless name.in?("", "Etc/UTC", "GMT", "Etc/GMT", "Local") || name.includes?("..") || name.starts_with?('/') || name.starts_with?('\\')
          sources = override ? {override} : Crystal::System::Time.zone_sources
          sources.each do |source|
            path = ::File.join(source, name)
            next if source.ends_with?(".zip") || !::File.file?(path)
            return ::File.open(path) { |file| Time::Location.read_zoneinfo(name, file) }
          end
        end
        Time::Location.load(name)
      end

      # Seconds east of UTC at an instant.
      def offset_at(unix_seconds : Int64) : Int32
        if fixed = @fixed
          return fixed
        end
        # The calendar repeats every 400 years, and with it the rules for the future.
        # The standard library cannot look up the most distant years.
        if unix_seconds > DISTANT_FUTURE
          unix_seconds = DISTANT_FUTURE + (unix_seconds - DISTANT_FUTURE) % (SECONDS_PER_DAY * 146_097)
        end
        @location.lookup(Math.max(unix_seconds, -DISTANT_FUTURE)).offset
      end
    end

    def parse_offset(bytes : Bytes) : Int32?
      return nil if bytes.size > 0 && bytes[0] == 'Z'.ord
      scanner = Scanner.new(bytes)
      offset = scan_offset(pointerof(scanner))
      scanner.done? ? offset : nil
    end

    # --- Intervals (ISO 8601 durations) ---------------------------------------

    # `P1Y2M3DT4H5M6.789S`; parts may have different signs, zero is `PT0S`.
    def write_interval(io : IO, value : IntervalMonthDayNano) : Nil
      if value.months == 0 && value.days == 0 && value.nanoseconds == 0
        io << "PT0S"
        return
      end
      io << 'P'
      write_part(io, value.months.tdiv(12), 'Y')
      write_part(io, value.months.remainder(12), 'M')
      write_part(io, value.days, 'D')
      nanos = value.nanoseconds
      return if nanos == 0
      io << 'T'
      write_part(io, nanos.tdiv(3_600_000_000_000), 'H')
      write_part(io, nanos.remainder(3_600_000_000_000).tdiv(60_000_000_000), 'M')
      rest = nanos.remainder(60_000_000_000)
      return if rest == 0
      io << '-' if rest < 0
      io << rest.tdiv(1_000_000_000).abs
      fraction = rest.remainder(1_000_000_000).abs
      if fraction != 0
        width = 9
        while fraction % 10 == 0
          fraction //= 10
          width -= 1
        end
        io << '.'
        pad(io, fraction, width)
      end
      io << 'S'
    end

    private def write_part(io : IO, value : Int, unit : Char) : Nil
      io << value << unit if value != 0
    end

    # Reads what `write_interval` writes, weeks (`W`) and a sign before `P` included.
    def parse_interval(bytes : Bytes) : IntervalMonthDayNano?
      scanner = Scanner.new(bytes)
      sign = scanner.negative ? -1 : 1
      return nil unless scanner.accept('P')
      months = 0_i128
      days = 0_i128
      nanos = 0_i128
      parts = 0
      # Every unit may appear once, in this order.
      { {'Y', 12}, {'M', 1}, {'W', -7}, {'D', -1} }.each do |unit, factor|
        next unless scanner.digit? || scanner.peek == '-'.ord || scanner.peek == '+'.ord
        ahead = scanner
        negative = ahead.negative
        value = ahead.number
        next unless value && ahead.accept(unit)
        scanner = ahead
        value = -value if negative
        factor > 0 ? (months += value.to_i128 * factor) : (days -= value.to_i128 * factor)
        parts += 1
      end
      if scanner.accept('T')
        time_parts = 0
        { {'H', 3_600_000_000_000_i64}, {'M', 60_000_000_000_i64}, {'S', 1_000_000_000_i64} }.each do |unit, factor|
          next if scanner.done?
          ahead = scanner
          negative = ahead.negative
          value = ahead.number
          next unless value
          amount = value.to_i128 * factor
          if unit == 'S' && ahead.accept('.')
            fraction = ahead.fraction(9)
            return nil unless fraction
            amount += fraction
          end
          next unless ahead.accept(unit)
          scanner = ahead
          nanos += negative ? -amount : amount
          time_parts += 1
        end
        return nil if time_parts == 0
        parts += time_parts
      end
      return nil unless parts > 0 && scanner.done?
      months *= sign
      days *= sign
      nanos *= sign
      return nil unless Int32::MIN <= months <= Int32::MAX && Int32::MIN <= days <= Int32::MAX && Int64::MIN <= nanos <= Int64::MAX
      IntervalMonthDayNano.new(months.to_i32, days.to_i32, nanos.to_i64)
    end

    private def pad(io : IO, value : Int, width : Int32) : Nil
      buffer = uninitialized UInt8[20]
      pos = 20
      value = value.to_u64
      while value > 0 || pos > 20 - width
        pos -= 1
        buffer[pos] = 0x30_u8 + (value % 10)
        value //= 10
      end
      io.write(buffer.to_slice + pos)
    end
  end
end
