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

      def update(table, key, set: {}, add: {}, remove: [], condition: nil)
        params = { table_name: @tables.fetch(table), key: key, return_values: "ALL_NEW" }
        params.merge!(self.class.update_expression(set: set, add: add, remove: remove, condition: condition,
                                                    key_attrs: Store::KEYS.fetch(table)))
        normalize(@client.update_item(params).attributes)
      rescue ::Aws::DynamoDB::Errors::ConditionalCheckFailedException
        raise ConditionFailed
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
