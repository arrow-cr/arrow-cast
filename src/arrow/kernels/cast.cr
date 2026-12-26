require "arrow-array"

module Arrow
  # Vectorized strict and non-strict numeric type-casting kernels over
  # `Arrow::PrimitiveArray` types.
  #
  # ```
  # pool = Arrow::MemoryPool.new
  # ints = Arrow::Int32Array.from_values([1, 200, 300], pool: pool)
  # u8 = Arrow::Kernels.cast_numeric(ints, UInt8, pool: pool, strict: false)
  # u8.to_a # => [1_u8, 200_u8, nil]
  # u8.release
  # ints.release
  # ```
  module Kernels
    extend self

    # Strict/non-strict numeric cast between `PrimitiveArray` types.
    #
    # When `strict` is `true` (default), raises `Arrow::CastError` if any
    # non-null value falls outside the representable range of `target`.
    # When `strict` is `false`, out-of-range values become `NULL` in the
    # returned array. Fractions are cut off when the target is an integer.
    #
    # Decimals stored in `source` are cast by value; dates, times, timestamps and
    # durations as their number of days or ticks.
    def cast_numeric(
      source : PrimitiveArray(S),
      target : T.class,
      pool : MemoryPool = MemoryPool.default,
      strict : Bool = true,
    ) : PrimitiveArray(T) forall S, T
      {% if T == Int256 %} {% raise "cast_numeric has no decimal target: use cast" %} {% end %}
      {% if S == Int256 || S == Float16 || T == Float16 %}
        cast_by_type(source, target, pool, strict)
      {% else %}
        source.data_type.decimal? ? cast_by_type(source, target, pool, strict) : cast_plain(source, target, pool, strict)
      {% end %}
    end

    private def cast_by_type(source : PrimitiveArray(S), target : T.class, pool : MemoryPool, strict : Bool) : PrimitiveArray(T) forall S, T
      cast(source, PrimitiveArray(T).default_data_type, pool, strict, truncate: true).as(PrimitiveArray(T))
    end

    # `cast_numeric` of numbers that are what they are stored as.
    private def cast_plain(
      source : PrimitiveArray(S),
      target : T.class,
      pool : MemoryPool,
      strict : Bool,
    ) : PrimitiveArray(T) forall S, T
      len = source.length
      out_buf = AlignedBuffer.allocate(len.to_i64 * sizeof(T).to_i64, pool: pool, zero: false)
      vb : ValidityBitmapBuilder? = nil
      out_valid : ValidityBitmap? = nil

      begin
        out_ptr = out_buf.as_slice(T, len).to_unsafe
        src_ptr = source.to_slice.to_unsafe
        src_valid = source.validity

        {% if S == T %}
          if len > 0
            AlignedLibC.memcpy(
              out_buf.data_ptr.as(Void*),
              source.values.data_ptr.as(Void*),
              (len.to_i64 * sizeof(T).to_i64).to_u64
            )
          end
          out_valid = src_valid.try(&.retain)
          return PrimitiveArray(T).new(out_buf, len, out_valid)
        {% elsif (T == Float64) ||
                   (T == Float32 && (S == Int8 || S == Int16 || S == Int32 || S == Int64 || S == UInt8 || S == UInt16 || S == UInt32 || S == UInt64)) ||
                   (T == Int64 && (S == Int8 || S == Int16 || S == Int32 || S == UInt8 || S == UInt16 || S == UInt32)) ||
                   (T == Int32 && (S == Int8 || S == Int16 || S == UInt8 || S == UInt16)) ||
                   (T == Int16 && (S == Int8 || S == UInt8)) ||
                   (T == UInt64 && (S == UInt8 || S == UInt16 || S == UInt32)) ||
                   (T == UInt32 && (S == UInt8 || S == UInt16)) ||
                   (T == UInt16 && S == UInt8) %}
          # Non-overflowing widening cast -> tight auto-vectorizable unrolled loop!
          i = 0
          limit = len - 3
          while i < limit
            out_ptr[i] = T.new(src_ptr[i])
            out_ptr[i + 1] = T.new(src_ptr[i + 1])
            out_ptr[i + 2] = T.new(src_ptr[i + 2])
            out_ptr[i + 3] = T.new(src_ptr[i + 3])
            i += 4
          end
          while i < len
            out_ptr[i] = T.new(src_ptr[i])
            i += 1
          end
          out_valid = src_valid.try(&.retain)
          return PrimitiveArray(T).new(out_buf, len, out_valid)
        {% else %}
          # Potentially lossy narrowing / float->int / float64->float32 / signed<->unsigned cast
          if strict
            # Strict mode never introduces new nulls: branchless SIMD-friendly loop + cold error check
            bad = 0_u32
            if src_valid && source.null_count > 0
              full_words = len >> 6
              rem = len & 63
              v_buf = src_valid.buffer
              v_ptr = v_buf.data_ptr
              v_len = v_buf.byte_length
              v_off = src_valid.bit_offset.to_i64
              aligned_v = v_off == 0_i64 && v_len >= full_words.to_i64 * 8_i64 && (v_ptr.address & 7_u64) == 0_u64
              v_words = aligned_v ? v_buf.as_ptr(UInt64) : Pointer(UInt64).null

              full_words.times do |w|
                word = aligned_v ? v_words[w] : ValidityBitmap.read_word_at(v_ptr, v_len, v_off + (w.to_i64 << 6))
                base = w << 6
                if word == 0_u64
                  AlignedLibC.memset((out_ptr + base).as(Void*), 0, (64_i64 * sizeof(T).to_i64).to_u64)
                elsif word == UInt64::MAX
                  64.times do |bit|
                    idx = base + bit
                    val = src_ptr[idx]
                    ok = numeric_in_range?(val, T)
                    bad |= ok ? 0_u32 : 1_u32
                    out_ptr[idx] = ok ? unchecked_convert_numeric(val, T) : T.zero
                  end
                else
                  64.times do |bit|
                    idx = base + bit
                    is_v = ((word >> bit) & 1_u64) != 0_u64
                    val = src_ptr[idx]
                    ok = numeric_in_range?(val, T)
                    bad |= (is_v && !ok) ? 1_u32 : 0_u32
                    out_ptr[idx] = (is_v && ok) ? unchecked_convert_numeric(val, T) : T.zero
                  end
                end
              end
              if rem > 0
                base = full_words << 6
                word = ValidityBitmap.read_word_at(v_ptr, v_len, v_off + base.to_i64) & ((1_u64 << rem) - 1_u64)
                rem.times do |bit|
                  idx = base + bit
                  is_v = ((word >> bit) & 1_u64) != 0_u64
                  val = src_ptr[idx]
                  ok = numeric_in_range?(val, T)
                  bad |= (is_v && !ok) ? 1_u32 : 0_u32
                  out_ptr[idx] = (is_v && ok) ? unchecked_convert_numeric(val, T) : T.zero
                end
              end
              if bad != 0_u32
                len.times do |i|
                  if src_valid.valid?(i) && !numeric_in_range?(src_ptr[i], T)
                    raise CastError.new("Cannot cast #{S} value #{src_ptr[i]} to #{T} at row #{i}")
                  end
                end
              end
              out_valid = src_valid.retain
            else
              i = 0
              while i < len
                val = src_ptr[i]
                ok = numeric_in_range?(val, T)
                bad |= ok ? 0_u32 : 1_u32
                out_ptr[i] = ok ? unchecked_convert_numeric(val, T) : T.zero
                i += 1
              end
              if bad != 0_u32
                len.times do |j|
                  unless numeric_in_range?(src_ptr[j], T)
                    raise CastError.new("Cannot cast #{S} value #{src_ptr[j]} to #{T} at row #{j}")
                  end
                end
              end
              out_valid = src_valid.try(&.retain)
            end
            return PrimitiveArray(T).new(out_buf, len, out_valid)
          else
            # Non-strict mode: word-wise 64-bit validity packing, releases bitmap if all valid
            words = ValidityBitmap.words_for_bits(len)
            valid_buf = AlignedBuffer.allocate(words.to_i64 * 8_i64, pool: pool, zero: true)
            begin
              valid_words = valid_buf.as_ptr(UInt64)
              full_words = len >> 6
              rem = len & 63
              all_valid_acc = UInt64::MAX

              if src_valid && source.null_count > 0
                v_buf = src_valid.buffer
                v_ptr = v_buf.data_ptr
                v_len = v_buf.byte_length
                v_off = src_valid.bit_offset.to_i64
                aligned_v = v_off == 0_i64 && v_len >= full_words.to_i64 * 8_i64 && (v_ptr.address & 7_u64) == 0_u64
                v_words = aligned_v ? v_buf.as_ptr(UInt64) : Pointer(UInt64).null

                full_words.times do |w|
                  sw = aligned_v ? v_words[w] : ValidityBitmap.read_word_at(v_ptr, v_len, v_off + (w.to_i64 << 6))
                  base = w << 6
                  if sw == 0_u64
                    AlignedLibC.memset((out_ptr + base).as(Void*), 0, (64_i64 * sizeof(T).to_i64).to_u64)
                    valid_words[w] = 0_u64
                    all_valid_acc = 0_u64
                  else
                    ov = 0_u64
                    64.times do |bit|
                      idx = base + bit
                      val = src_ptr[idx]
                      ok = numeric_in_range?(val, T)
                      good = (((sw >> bit) & 1_u64) != 0_u64) && ok
                      out_ptr[idx] = good ? unchecked_convert_numeric(val, T) : T.zero
                      ov |= (good ? 1_u64 : 0_u64) << bit
                    end
                    valid_words[w] = ov
                    all_valid_acc &= ov
                  end
                end
                if rem > 0
                  base = full_words << 6
                  sw = ValidityBitmap.read_word_at(v_ptr, v_len, v_off + base.to_i64) & ((1_u64 << rem) - 1_u64)
                  ov = 0_u64
                  rem.times do |bit|
                    idx = base + bit
                    val = src_ptr[idx]
                    ok = numeric_in_range?(val, T)
                    good = (((sw >> bit) & 1_u64) != 0_u64) && ok
                    out_ptr[idx] = good ? unchecked_convert_numeric(val, T) : T.zero
                    ov |= (good ? 1_u64 : 0_u64) << bit
                  end
                  valid_words[full_words] = ov
                  tail_mask = (1_u64 << rem) - 1_u64
                  all_valid_acc &= (ov | ~tail_mask)
                end
              else
                full_words.times do |w|
                  base = w << 6
                  ov = 0_u64
                  64.times do |bit|
                    idx = base + bit
                    val = src_ptr[idx]
                    ok = numeric_in_range?(val, T)
                    out_ptr[idx] = ok ? unchecked_convert_numeric(val, T) : T.zero
                    ov |= (ok ? 1_u64 : 0_u64) << bit
                  end
                  valid_words[w] = ov
                  all_valid_acc &= ov
                end
                if rem > 0
                  base = full_words << 6
                  ov = 0_u64
                  rem.times do |bit|
                    idx = base + bit
                    val = src_ptr[idx]
                    ok = numeric_in_range?(val, T)
                    out_ptr[idx] = ok ? unchecked_convert_numeric(val, T) : T.zero
                    ov |= (ok ? 1_u64 : 0_u64) << bit
                  end
                  valid_words[full_words] = ov
                  tail_mask = (1_u64 << rem) - 1_u64
                  all_valid_acc &= (ov | ~tail_mask)
                end
              end

              if all_valid_acc == UInt64::MAX
                valid_buf.release
              else
                out_valid = ValidityBitmap.new(valid_buf, 0, len)
              end
            rescue ex
              valid_buf.release if out_valid.nil?
              raise ex
            end
            return PrimitiveArray(T).new(out_buf, len, out_valid)
          end
        {% end %}
      rescue ex
        out_valid.try(&.release)
        vb.try(&.release)
        out_buf.release
        raise ex
      end
    ensure
      Arrow.keep_alive(source)
    end

    @[AlwaysInline]
    private def numeric_in_range?(val : S, target : T.class) : Bool forall S, T
      {% if (S == Float32 || S == Float64) && !(T == Float32 || T == Float64) %}
        d = val.to_f64
        {% if T == Int64 %}
          (d >= -9223372036854775808.0) && (d < 9223372036854775808.0)
        {% elsif T == UInt64 %}
          (d > -1.0) && (d < 18446744073709551616.0)
        {% else %}
          (d > (T::MIN.to_f64 - 1.0)) && (d < (T::MAX.to_f64 + 1.0))
        {% end %}
      {% elsif S == Float64 && T == Float32 %}
        # Exact IEEE-754 round-to-nearest-even finite->Inf overflow boundary:
        # [0x47EFFFFF_F0000000, 0x7FF00000_00000000) overflows to +/-Inf.
        abs_bits = val.unsafe_as(UInt64) & 0x7FFF_FFFF_FFFF_FFFF_u64
        (abs_bits &- 0x47EF_FFFF_F000_0000_u64) >= (0x7FF0_0000_0000_0000_u64 - 0x47EF_FFFF_F000_0000_u64)
      {% elsif (S == Int8 || S == Int16 || S == Int32 || S == Int64) && (T == Int8 || T == Int16 || T == Int32 || T == Int64) %}
        (val >= T::MIN) && (val <= T::MAX)
      {% elsif (S == UInt8 || S == UInt16 || S == UInt32 || S == UInt64) && (T == UInt8 || T == UInt16 || T == UInt32 || T == UInt64) %}
        val <= T::MAX
      {% elsif (S == Int8 || S == Int16 || S == Int32 || S == Int64) && (T == UInt8 || T == UInt16 || T == UInt32 || T == UInt64) %}
        {% if sizeof(S) > sizeof(T) %}
          (val >= 0) && (val <= T::MAX)
        {% else %}
          val >= 0
        {% end %}
      {% elsif (S == UInt8 || S == UInt16 || S == UInt32 || S == UInt64) && (T == Int8 || T == Int16 || T == Int32 || T == Int64) %}
        val <= T::MAX.to_u64
      {% else %}
        !try_convert_numeric(val, T).nil?
      {% end %}
    end

    @[AlwaysInline]
    private def unchecked_convert_numeric(val : S, target : T.class) : T forall S, T
      {% if (S == Float32 || S == Float64) && (T == UInt8 || T == UInt16 || T == UInt32 || T == UInt64) %}
        d = val.to_f64
        T.new!((d >= 0.0 ? d : 0.0).to_u64!)
      {% elsif (S == Float32 || S == Float64) && T == Int64 %}
        val.to_f64.to_i64!
      {% elsif (S == Float32 || S == Float64) && !(T == Float32 || T == Float64) %}
        T.new!(val.to_f64)
      {% elsif S == Float64 && T == Float32 %}
        val.to_f32!
      {% else %}
        T.new!(val)
      {% end %}
    end

    @[AlwaysInline]
    private def try_convert_numeric(val : S, target : T.class) : T? forall S, T
      {% if (S == Float32 || S == Float64) && !(T == Float32 || T == Float64) %}
        return nil if val.nan? || val.infinite?
        d = val.to_f64.trunc
        {% if T == Int64 %}
          return nil if d < -9223372036854775808.0 || d >= 9223372036854775808.0
          d.to_i64!
        {% elsif T == UInt64 %}
          return nil if d < 0.0 || d >= 18446744073709551616.0
          d.to_u64!
        {% else %}
          return nil if d < T::MIN.to_f64 || d > T::MAX.to_f64
          T.new!(d)
        {% end %}
      {% elsif S == Float64 && T == Float32 %}
        f32 = val.to_f32!
        return nil if val.finite? && !f32.finite?
        f32
      {% elsif (S == Int8 || S == Int16 || S == Int32 || S == Int64) && (T == Int8 || T == Int16 || T == Int32 || T == Int64) %}
        # Signed -> narrower Signed
        return nil if val < T::MIN || val > T::MAX
        T.new!(val)
      {% elsif (S == UInt8 || S == UInt16 || S == UInt32 || S == UInt64) && (T == UInt8 || T == UInt16 || T == UInt32 || T == UInt64) %}
        # Unsigned -> narrower Unsigned
        return nil if val > T::MAX
        T.new!(val)
      {% elsif (S == Int8 || S == Int16 || S == Int32 || S == Int64) && (T == UInt8 || T == UInt16 || T == UInt32 || T == UInt64) %}
        # Signed -> Unsigned
        return nil if val < 0
        {% if sizeof(S) > sizeof(T) %}
          return nil if val > T::MAX
        {% end %}
        T.new!(val)
      {% elsif (S == UInt8 || S == UInt16 || S == UInt32 || S == UInt64) && (T == Int8 || T == Int16 || T == Int32 || T == Int64) %}
        # Unsigned -> Signed (same width or narrower; wider handled in fast path)
        return nil if val > T::MAX.to_u64
        T.new!(val)
      {% else %}
        begin
          T.new(val)
        rescue OverflowError
          nil
        end
      {% end %}
    end
  end
end
