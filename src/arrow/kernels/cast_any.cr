require "../cast/caster"

module Arrow
  module Kernels
    extend self

    # Converts a column to the type *to*. See the README for the types and text forms.
    #
    # A value that has no counterpart in *to* raises `Arrow::CastError` if *strict* is
    # `true`, otherwise it becomes null. Losing part of a value counts as such: a
    # fraction cast to an integer, digits beyond the scale of a decimal or the unit of
    # a timestamp, an integer that a floating point type cannot hold. With *truncate*
    # these parts are cut off (toward zero) instead.
    #
    # Pairs of types without a conversion raise `Arrow::TypeError` in both modes.
    #
    # ```
    # text = Arrow::Utf8ViewArray.from_values(["1.5", "x"])
    # Arrow::Kernels.cast(text, Arrow::DataType.float64, strict: false) # => [1.5, nil]
    # ```
    def cast(
      array : ColumnArray,
      to : DataType,
      pool : MemoryPool = MemoryPool.default,
      strict : Bool = true,
      truncate : Bool = false,
    ) : ColumnArray
      caster = Caster.new(pool, truncate)
      result = caster.convert(array, to)
      return result unless strict && caster.failed?
      begin
        row = Caster.lost_row(array, result)
      rescue ex
        result.release
        raise ex
      end
      return result unless row
      result.release
      raise CastError.new("Cannot cast #{cast_source_text(array, row, pool)} of type #{array.data_type} to #{to} at row #{row}")
    end

    private def cast_source_text(array : ColumnArray, row : Int32, pool : MemoryPool) : String
      cell = array.slice(row, 1)
      begin
        text = Caster.new(pool, true).convert(cell, DataType.utf8)
        begin
          text = text.value if text.is_a?(ConstantArray)
          value = text.is_a?(Utf8ViewArray) && text.valid?(0) ? String.new(text.raw_bytes(0)) : "value"
          value = value[0, 60] + "..." if value.size > 60
          array.data_type.string? ? value.inspect : value
        ensure
          text.release
        end
      ensure
        cell.release
      end
    end
  end
end
