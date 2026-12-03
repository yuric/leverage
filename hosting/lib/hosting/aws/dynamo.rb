require "aws-sdk-dynamodb"
require "bigdecimal"

module Hosting
  module AwsAdapters
    # The key-value adapter of Hosting::Store on DynamoDB, with the store's
    # condition language turned into condition expressions.
    class Dynamo
      # BatchGetItem's keys left unprocessed are asked for again at most
      # this many times in all, within this many seconds, well under the
      # account service's 5 second read timeout.
      BATCH_ATTEMPTS = 4
      BATCH_DEADLINE = 2.0
      BATCH_PAUSE = 0.05

      def initialize(client:, tables:, sleeper: ->(seconds) { sleep(seconds) },
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, random: Random.new)
        @client = client
        @tables = tables
        @sleeper = sleeper
        @clock = clock
        @random = random
      end

      def get(table, key)
        normalize(@client.get_item(table_name: @tables.fetch(table), key: key, consistent_read: true).item)
      end

      def put(table, item, condition: nil)
        params = { table_name: @tables.fetch(table), item: item }
        params.merge!(self.class.condition_expression(condition, Store::KEYS.fetch(table))) if condition
        @client.put_item(params)
        nil
      rescue ::Aws::DynamoDB::Errors::ConditionalCheckFailedException
        raise ConditionFailed
      end

      # Returns the item as written, or with returning: :old as it was (nil
      # when there was none).
      def update(table, key, set: {}, add: {}, remove: [], condition: nil, returning: :new)
        params = { table_name: @tables.fetch(table), key: key, return_values: returning == :old ? "ALL_OLD" : "ALL_NEW" }
        params.merge!(self.class.update_expression(set: set, add: add, remove: remove, condition: condition,
                                                    key_attrs: Store::KEYS.fetch(table)))
        normalize(@client.update_item(params).attributes)
      rescue ::Aws::DynamoDB::Errors::ConditionalCheckFailedException
        raise ConditionFailed
      end

      # One update, written only while each check ([table, key, condition])
      # holds too, in one transaction. Returns nothing.
      def update_checked(table, key, set: {}, condition: nil, checks: [])
        update = { table_name: @tables.fetch(table), key: key }
        update.merge!(self.class.update_expression(set: set, add: {}, remove: [], condition: condition,
                                                    key_attrs: Store::KEYS.fetch(table)))
        items = checks.map do |check_table, check_key, check_condition|
          { condition_check: { table_name: @tables.fetch(check_table), key: check_key }
            .merge(self.class.condition_expression(check_condition, Store::KEYS.fetch(check_table))) }
        end
        @client.transact_write_items(transact_items: items + [{ update: update }])
        nil
      rescue ::Aws::DynamoDB::Errors::TransactionCanceledException => e
        codes = Array(e.cancellation_reasons).map(&:code)
        raise ConditionFailed if codes.include?("ConditionalCheckFailed")
        raise Busy if codes.include?("TransactionConflict")
        raise
      end

      def delete(table, key, condition: nil)
        params = { table_name: @tables.fetch(table), key: key }
        params.merge!(self.class.condition_expression(condition, Store::KEYS.fetch(table))) if condition
        @client.delete_item(params)
      rescue ::Aws::DynamoDB::Errors::ConditionalCheckFailedException
        raise ConditionFailed
      end

      def query(table, index:, key:)
        attr, value = key.first
        params = { table_name: @tables.fetch(table), key_condition_expression: "#k = :v",
                   expression_attribute_names: { "#k" => attr }, expression_attribute_values: { ":v" => value } }
        params[:index_name] = index if index
        @client.query(params).each_page.flat_map { |page| page.items.map { |item| normalize(item) } }
      end

      # [items, unread keys] for at most 100 distinct keys: one BatchGetItem,
      # each item read strongly consistent, items in no particular order.
      # Keys DynamoDB leaves unprocessed are asked for again after a growing
      # pause with jitter, within BATCH_ATTEMPTS and BATCH_DEADLINE; those
      # still unprocessed come back unread.
      def batch_get(table, keys)
        name = @tables.fetch(table)
        items = []
        pending = keys
        deadline = @clock.call + BATCH_DEADLINE
        BATCH_ATTEMPTS.times do |attempt|
          break if pending.empty?
          if attempt.positive?
            pause = @random.rand * BATCH_PAUSE * (2**attempt)
            break if @clock.call + pause >= deadline
            @sleeper.call(pause)
          end
          answer = @client.batch_get_item(request_items: { name => { keys: pending, consistent_read: true } })
          items.concat(Array(answer.responses[name]).map { |item| normalize(item) })
          pending = Array(answer.unprocessed_keys.to_h.dig(name, :keys)).map { |key| normalize(key.to_h) }
        end
        [items, pending]
      end

      # Several updates, each with its own condition, in one transaction:
      # all are written or none. Each is {table:, key:, set:, add:,
      # condition:}.
      def transact(updates)
        items = updates.map do |update|
          table = update.fetch(:table)
          { update: { table_name: @tables.fetch(table), key: update.fetch(:key) }
            .merge(self.class.update_expression(set: update[:set] || {}, add: update[:add] || {}, remove: [],
                                                condition: update[:condition], key_attrs: Store::KEYS.fetch(table))) }
        end
        @client.transact_write_items(transact_items: items)
        nil
      rescue ::Aws::DynamoDB::Errors::TransactionCanceledException => e
        codes = Array(e.cancellation_reasons).map(&:code)
        raise ConditionFailed if codes.include?("ConditionalCheckFailed")
        raise Busy if codes.include?("TransactionConflict")
        raise
      end

      def scan(table)
        @client.scan(table_name: @tables.fetch(table)).each_page.flat_map { |page| page.items.map { |item| normalize(item) } }
      end

      # --- Expressions -----------------------------------------------------

      def self.condition_expression(condition, key_attrs)
        names = {}
        values = {}
        expression = condition_parts(condition, key_attrs, names, values).join(" AND ")
        result = { condition_expression: expression, expression_attribute_names: names }
        result[:expression_attribute_values] = values unless values.empty?
        result
      end

      def self.update_expression(set:, add:, remove:, condition:, key_attrs:)
        names = {}
        values = {}
        clauses = []
        sets = set.map.with_index do |(attr, value), i|
          names["#s#{i}"] = attr
          values[":s#{i}"] = value
          "#s#{i} = :s#{i}"
        end
        clauses << "SET #{sets.join(", ")}" unless sets.empty?
        adds = add.map.with_index do |(attr, value), i|
          names["#a#{i}"] = attr
          values[":a#{i}"] = value
          "#a#{i} :a#{i}"
        end
        clauses << "ADD #{adds.join(", ")}" unless adds.empty?
        removes = remove.map.with_index do |attr, i|
          names["#r#{i}"] = attr
          "#r#{i}"
        end
        clauses << "REMOVE #{removes.join(", ")}" unless removes.empty?
        result = { update_expression: clauses.join(" ") }
        if condition
          result[:condition_expression] = condition_parts(condition, key_attrs, names, values).join(" AND ")
        end
        result[:expression_attribute_names] = names unless names.empty?
        result[:expression_attribute_values] = values unless values.empty?
        result
      end

      def self.condition_parts(condition, key_attrs, names, values)
        parts = []
        n = 0
        name = lambda do |attr|
          n += 1
          names["#c#{n}"] = attr
          "#c#{n}"
        end
        value = lambda do |v|
          n += 1
          values[":c#{n}"] = v
          ":c#{n}"
        end
        condition.each do |kind, arg|
          case kind
          when :absent then parts << "attribute_not_exists(#{name.call(key_attrs.first)})"
          when :exists then parts << "attribute_exists(#{name.call(key_attrs.first)})"
          when :equals
            arg.each do |attr, v|
              ref = name.call(attr)
              # The store never writes nil where it asks for nil: nil means
              # the attribute is absent.
              parts << (v.nil? ? "attribute_not_exists(#{ref})" : "#{ref} = #{value.call(v)}")
            end
          when :below
            arg.each { |attr, v| ref = name.call(attr); parts << "(attribute_not_exists(#{ref}) OR #{ref} < #{value.call(v)})" }
          when :not_in
            arg.each do |attr, list|
              ref = name.call(attr)
              parts << "(attribute_not_exists(#{ref}) OR NOT #{ref} IN (#{list.map { |v| value.call(v) }.join(", ")}))"
            end
          else
            raise ArgumentError, "unknown condition #{kind}"
          end
        end
        parts
      end

      private

      # Numbers come back as BigDecimal; the store's items use integers.
      def normalize(value)
        case value
        when nil then nil
        when Hash then value.to_h { |key, item| [key, normalize(item)] }
        when Array then value.map { |item| normalize(item) }
        when BigDecimal then value.frac.zero? ? value.to_i : value.to_f
        else value
        end
      end
    end
  end
end
