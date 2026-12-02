module Hosting
  # RFC 8785, the JSON Canonicalization Scheme: the bytes a receipt's
  # signature covers (FR-178). Objects are sorted by their keys' UTF-16 code
  # units, numbers are written as ECMAScript writes a double, and strings
  # escape only what JSON requires.
  module Jcs
    module_function

    SAFE_INTEGER = 2**53

    def canonicalize(value)
      out = +""
      write(value, out)
      out.force_encoding(Encoding::UTF_8)
    end

    def write(value, out)
      case value
      when nil then out << "null"
      when true then out << "true"
      when false then out << "false"
      when String then write_string(value, out)
      when Integer
        raise ArgumentError, "integer outside the exact range of a double" if value.abs > SAFE_INTEGER
        out << value.to_s
      when Float then out << number(value)
      when Array
        out << "["
        value.each_with_index do |item, index|
          out << "," if index.positive?
          write(item, out)
        end
        out << "]"
      when Hash
        out << "{"
        keys = value.keys.map do |key|
          raise ArgumentError, "object keys must be strings" unless key.is_a?(String)
          key
        end
        keys.sort_by { |key| key.encode(Encoding::UTF_16BE).bytes }.each_with_index do |key, index|
          out << "," if index.positive?
          write_string(key, out)
          out << ":"
          write(value[key], out)
        end
        out << "}"
      else
        raise ArgumentError, "#{value.class} has no JSON form"
      end
    end

    SHORT_ESCAPES = { 0x08 => "\\b", 0x09 => "\\t", 0x0a => "\\n", 0x0c => "\\f", 0x0d => "\\r",
                      0x22 => "\\\"", 0x5c => "\\\\" }.freeze

    def write_string(string, out)
      text = string.encode(Encoding::UTF_8)
      raise ArgumentError, "string is not valid UTF-8" unless text.valid_encoding?
      out << '"'
      text.each_codepoint do |point|
        if (escape = SHORT_ESCAPES[point])
          out << escape
        elsif point < 0x20
          out << format("\\u%04x", point)
        else
          out << point.chr(Encoding::UTF_8)
        end
      end
      out << '"'
    end

    # ECMAScript's Number::toString for a finite double (ECMA-262 7.1.12.1),
    # from the shortest digits that read back as the same double, which is
    # what Ruby's Float#to_s prints.
    def number(float)
      raise ArgumentError, "NaN and Infinity have no JSON form" unless float.finite?
      return "0" if float.zero?

      sign = float.negative? ? "-" : ""
      mantissa, exponent = float.abs.to_s.split("e")
      whole, fraction = mantissa.split(".")
      raw = whole + fraction.to_s
      point = whole.length + exponent.to_i
      leading = raw[/\A0*/].length
      digits = raw[leading..].sub(/0+\z/, "")
      n = point - leading
      k = digits.length
      sign + if k <= n && n <= 21
        digits + ("0" * (n - k))
      elsif n.positive? && n <= 21
        "#{digits[0, n]}.#{digits[n..]}"
      elsif n > -6 && n <= 0
        "0.#{"0" * -n}#{digits}"
      else
        e = n - 1
        head = k == 1 ? digits : "#{digits[0]}.#{digits[1..]}"
        "#{head}e#{e.negative? ? "-" : "+"}#{e.abs}"
      end
    end
  end
end
