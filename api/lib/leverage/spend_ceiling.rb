require "bigdecimal"

module Leverage
  # A token's per-run spend ceiling (FR-077, ADR 0024 item 17): US dollars,
  # sent as a decimal string, more than zero and within the money column.
  module SpendCeiling
    PATTERN = /\A(0|[1-9][0-9]{0,7})(\.[0-9]{1,6})?\z/
    MAX = BigDecimal("99999999.999999")

    module_function

    # The ceiling a request's string names, as BigDecimal; nil for nil.
    # Raises Transitions::Invalid for anything else, and for zero.
    def parse(value)
      return nil if value.nil?
      raise Transitions::Invalid, "A run spend ceiling is a decimal number of US dollars." unless value.is_a?(String) && value.match?(PATTERN)

      ceiling = BigDecimal(value)
      raise Transitions::Invalid, "A run spend ceiling is more than zero." unless ceiling.positive? && ceiling <= MAX

      ceiling
    end

    # The ceiling as an event payload carries it: a JSON number.
    def payload(ceiling) = ceiling&.to_f
  end
end
