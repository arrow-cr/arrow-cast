require "arrow-array"

module Arrow
  module Kernels
    extend self

    # Strict/non-strict numeric cast between `PrimitiveArray` types.
    def cast_numeric(
      source : PrimitiveArray(S),
      target : T.class,
      pool : MemoryPool = MemoryPool.default,
      strict : Bool = true,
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
            # Strict mode never introduces new nulls: skip ValidityBitmapBuilder completely
            if src_valid
              i = 0
              while i < len
                if src_valid.valid?(i)
                  val = src_ptr[i]
                  converted = try_convert_numeric(val, T)
                  if converted.nil?
                    raise CastError.new("Cannot cast #{S} value #{val} to #{T} at row #{i}")
                  end
                  out_ptr[i] = converted
                else
                  out_ptr[i] = T.zero
                end
                i += 1
              end
              out_valid = src_valid.retain
            else
              i = 0
              while i < len
                val = src_ptr[i]
                converted = try_convert_numeric(val, T)
                if converted.nil?
                  raise CastError.new("Cannot cast #{S} value #{val} to #{T} at row #{i}")
                end
                out_ptr[i] = converted
                i += 1
              end
            end
            return PrimitiveArray(T).new(out_buf, len, out_valid)
          else
            vb = ValidityBitmapBuilder.new(len, pool: pool)
            if src_valid
              i = 0
              while i < len
                if src_valid.null?(i)
                  out_ptr[i] = T.zero
                  vb.append(false)
                else
                  val = src_ptr[i]
                  converted = try_convert_numeric(val, T)
                  if converted.nil?
                    out_ptr[i] = T.zero
                    vb.append(false)
                  else
                    out_ptr[i] = converted
                    vb.append(true)
                  end
                end
                i += 1
              end
            else
              i = 0
              while i < len
                val = src_ptr[i]
                converted = try_convert_numeric(val, T)
                if converted.nil?
                  out_ptr[i] = T.zero
                  vb.append(false)
                else
                  out_ptr[i] = converted
                  vb.append(true)
                end
                i += 1
              end
            end
            out_valid = vb.finish
            return PrimitiveArray(T).new(out_buf, len, out_valid)
          end
        {% end %}
      rescue ex
        out_valid.try(&.release)
        vb.try(&.release)
        out_buf.release
        raise ex
      end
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
