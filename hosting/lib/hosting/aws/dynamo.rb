require "aws-sdk-dynamodb"
require "bigdecimal"

module Hosting
  module AwsAdapters
    # The key-value adapter of Hosting::Store on DynamoDB, with the store's
    # condition language turned into condition expressions.
    class Dynamo
      def initialize(client:, tables:)
        @client = client
        @tables = tables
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

      # Several puts ([table, item, condition or nil]) in one transaction:
      # all are written or none.
      def put_all(puts)
        items = puts.map do |table, item, condition|
          put = { table_name: @tables.fetch(table), item: item }
          put.merge!(self.class.condition_expression(condition, Store::KEYS.fetch(table))) if condition
          { put: put }
        end
        @client.transact_write_items(transact_items: items)
        nil
      rescue ::Aws::DynamoDB::Errors::TransactionCanceledException => e
        transaction_failed(e)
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
        transaction_failed(e)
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

      # A failed condition is ConditionFailed; another transaction on the
      # same items is Busy, worth trying again.
      def transaction_failed(error)
        codes = Array(error.cancellation_reasons).map(&:code)
        raise ConditionFailed if codes.include?("ConditionalCheckFailed")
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
