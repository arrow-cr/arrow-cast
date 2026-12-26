module Arrow
  # Exact conversions between binary floating point and decimals.
  # :nodoc:
  module CastDecimal
    extend self

    # *value* times 10^*scale*, rounded half to even from the exact binary value. `nil`
    # if it is not finite or has more than *precision* digits.
    def from_float(value : Float64, scale : Int32, precision : Int32, type : N.class) : N? forall N
      return nil unless value.finite?
      return N.zero if value == 0
      bits = value.unsafe_as(UInt64)
      raw_exponent = ((bits >> 52) & 0x7FF).to_i32
      mantissa = bits & 0xF_FFFF_FFFF_FFFF_u64
      if raw_exponent == 0
        raw_exponent = 1
      else
        mantissa |= 1_u64 << 52
      end
      exponent = raw_exponent - 1075 # value == mantissa * 2^exponent
      {% if N == Int128 %}
        limit = Decimal128Array::POW10_U128[precision]
        if 0 <= scale <= 38
          magnitude = scaled_up(mantissa, exponent, Decimal128Array::POW10_U128[scale])
        else
          magnitude = scaled(mantissa, exponent, scale).try { |wide| wide.hi == 0 ? wide.lo : nil }
        end
        return nil if magnitude.nil? || magnitude >= limit
        value < 0 ? -magnitude.to_i128 : magnitude.to_i128
      {% else %}
        magnitude = scaled(mantissa, exponent, scale)
        return nil if magnitude.nil? || magnitude >= Int256.pow10(precision)
        value < 0 ? -magnitude : magnitude
      {% end %}
    end

    # mantissa * 2^exponent * 10^scale, rounded half to even, or `nil` beyond 254 bits.
    private def scaled(mantissa : UInt64, exponent : Int32, scale : Int32) : Int256?
      number = Limbs.new(mantissa)
      # 10^scale = 5^scale * 2^scale. One more bit tells halves from less.
      shift = exponent + scale + 1
      if scale >= 0
        number.multiply_by_powers_of_five(scale)
      else
        if shift > 0
          number.shift_left(shift)
          shift = 0
        end
        number.divide_by_powers_of_five(-scale)
      end
      if shift > 0
        return nil if number.bit_length + shift > 255
        number.shift_left(shift)
      else
        number.shift_right(-shift)
      end
      return nil if number.bit_length > 255
      number.half
    end

    # An unsigned integer of 1280 bits. The largest number here is 2^1025.
    private struct Limbs
      SIZE   =                40
      FIVE13 = 1_220_703_125_u32

      # Whether anything but zeros was dropped.
      @inexact = false

      def initialize(value : UInt64)
        @limbs = StaticArray(UInt32, SIZE).new(0_u32)
        @limbs[0] = value.to_u32!
        @limbs[1] = (value >> 32).to_u32!
      end

      def bit_length : Int32
        (SIZE - 1).downto(0) { |i| return i * 32 + 32 - @limbs[i].leading_zeros_count.to_i32 if @limbs[i] != 0 }
        0
      end

      def multiply_by_powers_of_five(count : Int32) : Nil
        each_factor(count) do |factor|
          carry = 0_u64
          SIZE.times do |i|
            product = @limbs[i].to_u64 &* factor &+ carry
            @limbs[i] = product.to_u32!
            carry = product >> 32
          end
        end
      end

      def divide_by_powers_of_five(count : Int32) : Nil
        each_factor(count) do |factor|
          rest = 0_u64
          (SIZE - 1).downto(0) do |i|
            current = (rest << 32) | @limbs[i]
            @limbs[i] = (current // factor).to_u32!
            rest = current % factor
          end
          @inexact = true if rest != 0
        end
      end

      private def each_factor(count : Int32, & : UInt32 ->) : Nil
        while count >= 13
          yield FIVE13
          count -= 13
        end
        yield 5_u32 ** count if count > 0
      end

      def shift_left(bits : Int32) : Nil
        words, bits = bits.divmod(32)
        (SIZE - 1).downto(0) do |i|
          high = i >= words ? @limbs[i - words] : 0_u32
          low = i > words ? @limbs[i - words - 1] : 0_u32
          @limbs[i] = (((high.to_u64 << 32) | low) >> (32 - bits)).to_u32!
        end
      end

      def shift_right(bits : Int32) : Nil
        return if bits == 0
        words, bits = bits.divmod(32)
        SIZE.times { |i| @inexact = true if @limbs[i] != 0 && (i < words || (i == words && @limbs[i].to_u64 & ((1_u64 << bits) - 1) != 0)) }
        SIZE.times do |i|
          low = i + words < SIZE ? @limbs[i + words] : 0_u32
          high = i + words + 1 < SIZE ? @limbs[i + words + 1] : 0_u32
          @limbs[i] = (((high.to_u64 << 32) | low) >> bits).to_u32!
        end
      end

      # Half of the number, which has at most 255 bits, rounded half to even.
      def half : Int256
        odd = @limbs[0].odd?
        above = @inexact
        shift_right(1)
        value = Int256.new(join(4).to_i128!, join(0))
        odd && (above || @limbs[0].odd?) ? value &+ Int256.new(1) : value
      end

      private def join(from : Int32) : UInt128
        3.downto(0).reduce(0_u128) { |value, i| (value << 32) | @limbs[from + i] }
      end
    end

    # mantissa * factor * 2^exponent, or `nil` beyond 128 bits.
    private def scaled_up(mantissa : UInt64, exponent : Int32, factor : UInt128) : UInt128?
      # The product as high:low with 64 low bits; it has at most 180 bits.
      product = factor.to_u64!.to_u128! &* mantissa
      low = product.to_u64!
      high = (factor >> 64) &* mantissa &+ (product >> 64)
      if exponent >= 0
        return nil if high >> 64 != 0
        whole = (high << 64) | low
        return nil if exponent > 127 || whole > (UInt128::MAX >> exponent)
        return whole << exponent
      end

      shift = -exponent
      return 0_u128 if shift > 181
      if shift <= 64
        return nil if high >> (64 + shift - 1) >> 1 != 0
        quotient = shift == 64 ? high : (high << (64 - shift)) | (low >> shift)
        rest = shift == 64 ? low : low & ((1_u64 << shift) &- 1)
        half = 1_u64 << (shift - 1)
        above = rest > half
        tie = rest == half
      else
        upper = shift - 64
        quotient = upper >= 128 ? 0_u128 : high >> upper
        rest = upper >= 128 ? high : high & ((1_u128 << upper) &- 1)
        half = 1_u128 << (upper - 1)
        above = rest > half || (rest == half && low != 0)
        tie = rest == half && low == 0
      end
      above || (tie && quotient.odd?) ? quotient &+ 1 : quotient
    end

    # *value* at another scale. `nil` if digits are lost without *truncate*, or if the
    # magnitude reaches *limit*.
    def rescale(value : Int128, from : Int32, to : Int32, limit : UInt128, truncate : Bool) : Int128?
      magnitude = value < 0 ? 0_u128 &- value.to_u128! : value.to_u128!
      if to > from
        if magnitude != 0
          return nil if to - from > 38
          factor = Decimal128Array::POW10_U128[to - from]
          return nil if magnitude > (limit - 1) // factor
          magnitude *= factor
        end
      elsif to < from
        if from - to > 38
          return nil unless magnitude == 0 || truncate
          magnitude = 0_u128
        else
          magnitude, rest = magnitude.divmod(Decimal128Array::POW10_U128[from - to])
          return nil unless rest == 0 || truncate
        end
      end
      return nil if magnitude >= limit
      value < 0 ? -magnitude.to_i128 : magnitude.to_i128
    end

    # :ditto:
    def rescale(value : Int256, from : Int32, to : Int32, limit : Int256, truncate : Bool) : Int256?
      moved = value.rescale(to - from)
      return nil if moved.nil? || moved >= limit || moved <= -limit
      # Moving the digits back shows whether some were dropped.
      return nil unless to >= from || truncate || moved.rescale(from - to) == value
      moved
    end
  end
end
