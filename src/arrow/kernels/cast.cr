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
      out_buf = AlignedBuffer.allocate(len * sizeof(T), pool: pool, zero: false)
      out_ptr = out_buf.as_ptr(T)
      src_ptr = source.values_ptr
      src_valid = source.validity

      begin
        {% if S == T %}
          if len > 0
            AlignedLibC.memcpy(out_buf.data_ptr.as(Void*), source.values.data_ptr.as(Void*), (len * sizeof(T)).to_u64)
          end
          return PrimitiveArray(T).new(out_buf, len, src_valid.try(&.retain))
        {% elsif (T == Float64) || (T == Float32 && (S == Int8 || S == Int16 || S == UInt8 || S == UInt16)) ||
                   (T == Int64 && (S == Int8 || S == Int16 || S == Int32 || S == UInt8 || S == UInt16 || S == UInt32)) ||
                   (T == Int32 && (S == Int8 || S == Int16 || S == UInt8 || S == UInt16)) ||
                   (T == UInt64 && (S == UInt8 || S == UInt16 || S == UInt32)) %}
          # Lossless widening cast -> tight auto-vectorizable unrolled loop!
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
          return PrimitiveArray(T).new(out_buf, len, src_valid.try(&.retain))
        {% else %}
          # Potentially lossy narrowing / float->int / signed<->unsigned cast
          vb = ValidityBitmapBuilder.new(len, pool: pool)
          i = 0
          while i < len
            if src_valid && src_valid.null?(i)
              out_ptr[i] = T.zero
              vb.append(false)
            else
              val = src_ptr[i]
              converted = try_convert_numeric(val, T)
              if converted.nil?
                if strict
                  vb.release
                  raise CastError.new("Cannot cast #{S} value #{val} to #{T} at row #{i}")
                else
                  out_ptr[i] = T.zero
                  vb.append(false)
                end
              else
                out_ptr[i] = converted
                vb.append(true)
              end
            end
            i += 1
          end
          return PrimitiveArray(T).new(out_buf, len, vb.finish)
        {% end %}
      rescue ex
        out_buf.release
        raise ex
      end
    end

    @[AlwaysInline]
    private def try_convert_numeric(val : S, target : T.class) : T? forall S, T
      {% if (S == Float32 || S == Float64) && !(T == Float32 || T == Float64) %}
        return nil if val.nan? || val.infinite?
        return nil if val < T::MIN.to_f64 || val > T::MAX.to_f64
        T.new(val)
      {% elsif T == Float32 %}
        val.to_f32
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
