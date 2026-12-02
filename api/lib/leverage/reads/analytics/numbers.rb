module Leverage
  module Reads
    module Analytics
      # How a figure becomes JSON, and the nearest-rank median and 90th
      # percentile (FR-156; docs/analytics/PRD.md, Decisions 7).
      #
      # PostgreSQL's percentile_disc(p) is the nearest rank: the smallest
      # value whose cumulative share is at least p, the value at rank
      # ceil(p * n). It ignores nulls and answers null for an empty set, and
      # one value is its own median and 90th percentile.
      module Numbers
        module_function

        # Seconds or money to the microsecond, as a JSON number.
        def number(value) = value.nil? ? nil : exact(value).round(6).to_f

        def integer(value) = value.nil? ? 0 : Integer(value.to_s, 10)

        # A share from 0 to 1, or nil with nothing to divide by.
        def share(part, whole)
          whole = exact(whole)
          whole.zero? ? nil : (exact(part) / whole).round(6).to_f
        end

        # Seconds, exactly, from a count of microseconds.
        def seconds_of_micros(value) = value.nil? ? 0r : exact(value) / 1_000_000

        # A database number (BigDecimal, Integer or its text) or a
        # Rational, as an exact Rational.
        def exact(value) = value.is_a?(String) ? BigDecimal(value).to_r : value.to_r

        # The SELECT list of AnalyticsDurations over an expression, as
        # columns <prefix>n, <prefix>median and <prefix>p90.
        def durations_sql(expression, prefix = "d_")
          "count(#{expression}) AS #{prefix}n, " \
            "percentile_disc(0.5) WITHIN GROUP (ORDER BY #{expression}) AS #{prefix}median, " \
            "percentile_disc(0.9) WITHIN GROUP (ORDER BY #{expression}) AS #{prefix}p90"
        end

        def durations(row, prefix = "d_")
          { count: integer(row && row["#{prefix}n"]), median_seconds: number(row && row["#{prefix}median"]),
            p90_seconds: number(row && row["#{prefix}p90"]) }
        end

        # AnalyticsDurations of a list of numbers, by the same SQL the read
        # uses (for tests of the arithmetic).
        def durations_of(values)
          array = values.map { |value| BigDecimal(value.to_s).to_s("F") }.join(", ")
          row = ActiveRecord::Base.lease_connection.select_all(
            "SELECT #{durations_sql("x")} FROM unnest(ARRAY[#{array}]::numeric[]) AS t(x)"
          ).first
          durations(row)
        end
      end
    end
  end
end
