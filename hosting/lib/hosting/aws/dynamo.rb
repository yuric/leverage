require "aws-sdk-dynamodb"
require "bigdecimal"

module Hosting
  module AwsAdapters
    # The key-value adapter of Hosting::Store on DynamoDB, with the store's
    # condition language turned into condition expressions.
    class Dynamo
      # A timed client's timeouts are whole hundredths of a second, rounded
      # down, never up; with less than one left no request is started.
      TIMEOUT_STEPS = 100
      SHORTEST_TIMEOUT = 1.0 / TIMEOUT_STEPS

      # Clients for reads with a deadline: connect, TLS and read timeouts of
      # the time left, rounded down to a hundredth of a second, and one
      # attempt. One client per timeout, kept.
      def self.timed_clients(**options)
        clients = Hash.new do |hash, seconds|
          hash[seconds] = ::Aws::DynamoDB::Client.new(
            **options, http_open_timeout: seconds, http_read_timeout: seconds, ssl_timeout: seconds,
                       retry_mode: "legacy", retry_limit: 0, max_attempts: 1
          )
        end
        lambda do |seconds|
          steps = (seconds * TIMEOUT_STEPS).floor
          raise ArgumentError, "less than #{SHORTEST_TIMEOUT} s left" if steps < 1

          clients[steps / TIMEOUT_STEPS.to_f]
        end
      end

      # timed_client: seconds -> a client whose timeouts are those seconds
      # and which makes one attempt, for a read with a deadline (count).
      # clock: monotonic seconds.
      def initialize(client:, tables:, timed_client: ->(_seconds) { client },
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @client = client
        @tables = tables
        @timed_client = timed_client
        @clock = clock
      end

      def get(table, key)
        normalize(@client.get_item(table_name: @tables.fetch(table), key: key, consistent_read: true).item)
      end

      # A single write (put, update, delete) refused because a transaction
      # was writing its item is Busy, as a cancelled transaction is: worth
      # trying again.
      def put(table, item, condition: nil)
        params = { table_name: @tables.fetch(table), item: item }
        params.merge!(self.class.condition_expression(condition, Store::KEYS.fetch(table))) if condition
        @client.put_item(params)
        nil
      rescue ::Aws::DynamoDB::Errors::ConditionalCheckFailedException
        raise ConditionFailed
      rescue ::Aws::DynamoDB::Errors::TransactionConflictException
        raise Busy
      end

      # Several writes in one transaction, all or none, each one of
      #   {put: table, item:, condition:}
      #   {update: table, key:, set:, add:, condition:}
      #   {check: table, key:, condition:}
      # A failed condition raises ConditionFailed naming the writes, by
      # their place in the list, whose condition failed. timeout: seconds
      # the transaction may take, on a timed client that makes one attempt
      # (the switch, bounded by its deadline).
      def write_all(writes, timeout: nil)
        items = writes.map do |write|
          if (table = write[:put])
            put = { table_name: @tables.fetch(table), item: write.fetch(:item) }
            put.merge!(self.class.condition_expression(write[:condition], Store::KEYS.fetch(table))) if write[:condition]
            { put: put }
          elsif (table = write[:update])
            update = { table_name: @tables.fetch(table), key: write.fetch(:key) }
            update.merge!(self.class.update_expression(set: write.fetch(:set, {}), add: write.fetch(:add, {}), remove: write.fetch(:remove, []),
                                                        condition: write[:condition], key_attrs: Store::KEYS.fetch(table)))
            { update: update }
          else
            table = write.fetch(:check)
            { condition_check: { table_name: @tables.fetch(table), key: write.fetch(:key) }
              .merge(self.class.condition_expression(write.fetch(:condition), Store::KEYS.fetch(table))) }
          end
        end
        (timeout ? @timed_client.call(timeout) : @client).transact_write_items(transact_items: items)
        nil
      rescue ::Aws::DynamoDB::Errors::TransactionCanceledException => e
        transaction_failed(e)
      end

      # Returns the item as written, or with returning: :old as it was (nil
      # when there was none). timeout: seconds the write may take, on a
      # timed client that makes one attempt (a lease write of the minute
      # guard, bounded by its deadline).
      def update(table, key, set: {}, add: {}, remove: [], condition: nil, returning: :new, timeout: nil)
        params = { table_name: @tables.fetch(table), key: key, return_values: returning == :old ? "ALL_OLD" : "ALL_NEW" }
        params.merge!(self.class.update_expression(set: set, add: add, remove: remove, condition: condition,
                                                    key_attrs: Store::KEYS.fetch(table)))
        normalize((timeout ? @timed_client.call(timeout) : @client).update_item(params).attributes)
      rescue ::Aws::DynamoDB::Errors::ConditionalCheckFailedException
        raise ConditionFailed
      rescue ::Aws::DynamoDB::Errors::TransactionConflictException
        raise Busy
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
        transaction_failed(e)
      end

      def delete(table, key, condition: nil)
        params = { table_name: @tables.fetch(table), key: key }
        params.merge!(self.class.condition_expression(condition, Store::KEYS.fetch(table))) if condition
        @client.delete_item(params)
      rescue ::Aws::DynamoDB::Errors::ConditionalCheckFailedException
        raise ConditionFailed
      rescue ::Aws::DynamoDB::Errors::TransactionConflictException
        raise Busy
      end

      # consistent: a strongly consistent read, which only the table
      # itself gives, not an index.
      def query(table, index:, key:, consistent: false)
        attr, value = key.first
        params = { table_name: @tables.fetch(table), key_condition_expression: "#k = :v",
                   expression_attribute_names: { "#k" => attr }, expression_attribute_values: { ":v" => value } }
        params[:index_name] = index if index
        params[:consistent_read] = true if consistent
        @client.query(params).each_page.flat_map { |page| page.items.map { |item| normalize(item) } }
      end

      # The number of items of the index's key whose attributes equal the
      # given ones: a Query that returns only the count, page by page, each
      # request on a timed client with the time left. nil when less than
      # SHORTEST_TIMEOUT was left before the last page. A missing or empty
      # last key ends the count.
      def count(table, index:, key:, equals:, timeout:)
        deadline = @clock.call + timeout
        key_attr, key_value = key.first
        attr, value = equals.first
        params = { table_name: @tables.fetch(table), index_name: index, select: "COUNT",
                   key_condition_expression: "#k = :k", filter_expression: "#f = :f",
                   expression_attribute_names: { "#k" => key_attr, "#f" => attr },
                   expression_attribute_values: { ":k" => key_value, ":f" => value } }
        total = 0
        loop do
          left = deadline - @clock.call
          return nil unless left >= SHORTEST_TIMEOUT

          page = @timed_client.call(left).query(params)
          total += page.count
          return total if page.last_evaluated_key.nil? || page.last_evaluated_key.empty?

          params = params.merge(exclusive_start_key: page.last_evaluated_key)
        end
      end

      # consistent: a strongly consistent scan, every item as of its read.
      def scan(table, consistent: false)
        params = { table_name: @tables.fetch(table) }
        params[:consistent_read] = true if consistent
        @client.scan(params).each_page.flat_map { |page| page.items.map { |item| normalize(item) } }
      end

      # Several items ([table, key] each) as of one moment, in one
      # TransactGetItems; nil for each item that is not there. DynamoDB
      # authorizes it as GetItem on each item. A read cancelled because
      # another transaction was writing one of the items is Busy, worth
      # trying again (transaction_failed).
      def get_all(reads)
        items = reads.map { |table, key| { get: { table_name: @tables.fetch(table), key: key } } }
        @client.transact_get_items(transact_items: items).responses.map { |response| normalize(response.item) }
      rescue ::Aws::DynamoDB::Errors::TransactionCanceledException => e
        transaction_failed(e)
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
          # attr below n, or at n with every value given.
          when :older
            arg.each do |attr, (n, others)|
              ref = name.call(attr)
              at = value.call(n)
              same = others.map { |other, v| "#{name.call(other)} = #{value.call(v)}" }
              parts << "(attribute_not_exists(#{ref}) OR #{ref} < #{at} OR (#{([ "#{ref} = #{at}" ] + same).join(" AND ")}))"
            end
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

      # A failed condition is ConditionFailed; another transaction on the
      # same items is Busy, worth trying again.
      def transaction_failed(error)
        codes = Array(error.cancellation_reasons).map(&:code)
        failed = codes.each_index.select { |i| codes[i] == "ConditionalCheckFailed" }
        raise ConditionFailed.new(failed: failed) unless failed.empty?
        raise Busy if codes.include?("TransactionConflict")
        raise error
      end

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
