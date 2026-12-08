require "json"
require "json_schemer"

module Leverage
  module Http
    # Reads a request's JSON body and checks it against the operation's
    # requestBody schema in openapi.json (IF-3; milestone 2 plan §2.1).
    #
    #   body = Leverage::Http::RequestSchema.body!("add_task", request.raw_post)
    module RequestSchema
      # The body is not JSON: 400 malformed.
      class Malformed < StandardError; end

      # The body fails its schema: 422 invalid.
      class Invalid < StandardError; end

      # The API switches an x-leverage-switch mark can name, each with
      # whether it is on now. A mark that names no switch here reads as off.
      SWITCHES = { "agent_actions" => -> { AgentActions.enabled? } }.freeze

      @mutex = Mutex.new
      @switched_off = {}

      module_function

      # The parsed body (a Hash with string keys) of an operation's
      # request. An operation that takes no body accepts an empty body or
      # an empty JSON object, and answers {}; any other body is 422 invalid
      # (one rule for the agent, owner and helper interfaces).
      #
      # A body with a NUL character in any key or text is 422 invalid too.
      # JSON can carry one (the escape \u0000) and every string schema
      # accepts it, but PostgreSQL text and bcrypt cannot take one: the
      # command would fail where the value is stored or compared and
      # answer 500, on sign-in and setup as on any other call.
      def body!(operation_id, raw_body)
        pointer = schema_pointer(operation_id)
        text = raw_body.to_s
        if pointer.nil?
          return {} if text.strip.empty? || parse(text) == {}

          raise Invalid, "#{operation_id} takes no body"
        end

        return {} if text.strip.empty? && operation(operation_id).last.fetch("requestBody")["required"] == false

        body = parse(text)
        raise Invalid, "Text cannot contain a NUL character" if nul?(body)

        errors = request_schemer.ref(pointer).validate(body).map { |error| "#{error.fetch("data_pointer")} #{error.fetch("error")}" }
        raise Invalid, "The body does not match the contract: #{errors.first(3).join("; ")}" unless errors.empty?

        body
      end

      # The JSON pointer of the operation's request body schema, or nil. A
      # body marked x-leverage-switch is taken only while the switch it
      # names is on (FR-210): while it is off the operation takes no body,
      # as before the switch existed.
      def schema_pointer(operation_id)
        template, verb, operation = operation(operation_id)
        return nil unless operation.key?("requestBody")
        return nil if (name = operation.fetch("requestBody")["x-leverage-switch"]) && !switch_on?(name)

        "#/paths/#{escape(template)}/#{verb}/requestBody/content/application~1json/schema"
      end

      # A path template as one token of a JSON pointer inside a URI
      # fragment: "~" and "/" escaped as RFC 6901 says, and the braces of
      # a path parameter ({id}) percent-encoded, because json_schemer reads
      # the pointer as a URI and a raw brace is not allowed in one.
      def escape(template)
        template.gsub("~", "~0").gsub("/", "~1").gsub("{", "%7B").gsub("}", "%7D")
      end

      def operation(operation_id)
        Contract.openapi.fetch("paths").each do |template, item|
          item.each do |verb, operation|
            return [ template, verb, operation ] if operation.is_a?(Hash) && operation["operationId"] == operation_id
          end
        end
        raise KeyError, "no operation #{operation_id} in openapi.json"
      end

      def parse(text)
        JSON.parse(text)
      rescue JSON::ParserError
        raise Malformed, "The body is not JSON"
      end

      # Whether a parsed body holds a NUL character in a key or a text, at
      # any depth. The parsed value is read, not the raw body, where the
      # six characters \u0000 may also be an escaped backslash and "u0000".
      def nul?(value)
        case value
        when String then value.include?("\u0000")
        when Array then value.any? { |item| nul?(item) }
        when Hash then value.any? { |key, item| nul?(key) || nul?(item) }
        else false
        end
      end

      def schemer
        @schemer || @mutex.synchronize { @schemer ||= JSONSchemer.openapi(Contract.openapi) }
      end

      def switch_on?(name) = SWITCHES[name]&.call == true

      # The schemer request bodies are checked with. While a switch is off
      # (FR-210) it reads the document as it was before that switch existed:
      # a property whose x-leverage-switch names it is not there, so a body
      # that names one is refused with the words it was refused with then.
      # One the owner's contract form sends back for an action that kept a
      # mark or a condition from while the switch was on is marked
      # x-leverage-switch-requests "kept" and stays.
      def request_schemer
        off = SWITCHES.keys.reject { |name| switch_on?(name) }.sort

        @switched_off[off] || @mutex.synchronize do
          @switched_off[off] ||= JSONSchemer.openapi(switched_off(Contract.openapi, off))
        end
      end

      def switched_off(node, off)
        case node
        when Array then node.map { |item| switched_off(item, off) }
        when Hash
          node.each_with_object({}) do |(key, value), fields|
            value = value.reject { |_name, schema| switched?(schema, off) } if key == "properties" && value.is_a?(Hash)
            fields[key] = switched_off(value, off)
          end
        else node
        end
      end

      # A property left out: its mark names a switch that is off, or one
      # this API does not know.
      def switched?(schema, off)
        return false unless schema.is_a?(Hash) && (name = schema["x-leverage-switch"])

        (off.include?(name) || !SWITCHES.key?(name)) && schema["x-leverage-switch-requests"] != "kept"
      end
    end
  end
end
