# The wire vocabulary for Leverage's use of MacInteractionKit's schema 1.
module MacInteractionBatch
  MAX_BYTES = 128 * 1024
  MAX_EVENTS = 100
  MAX_INTEGER = (2**63) - 1
  APP = "leverage".freeze
  BUILD = /\A(?:dev|[0-9]+(?:\.[0-9]+)*)\z/
  UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  SECTIONS = %w[board needsYou chat decided activity agents handoff imaginarium rules projects].freeze
  NAVIGATION = (SECTIONS + %w[credentials subscription]).freeze
  CONTROLS = (NAVIGATION + %w[task.add]).freeze
  OUTCOMES = %w[task.start task.idea task.saved task.partial task.failed].freeze
  ROLES = %w[
    AXButton AXRadioButton AXCheckBox AXPopUpButton AXMenuButton AXSlider AXLink AXTab AXSwitch AXRow AXIncrementor
  ].freeze
  REQUIRED = %w[schema app build recording sequence elapsedMS section kind].freeze
  REQUIRED_BY_KIND = {
    "sectionLeft" => %w[keyWindowMS].freeze,
    "controlsChanged" => %w[controls].freeze,
    "pointerDown" => %w[point viewport button].freeze,
    "movement" => %w[point viewport].freeze,
    "outcome" => %w[control].freeze
  }.freeze
  OPTIONAL_BY_KIND = {
    "sectionEntered" => %w[catalog controls].freeze,
    "sectionLeft" => %w[activeMS].freeze,
    "pointerDown" => %w[role control].freeze
  }.freeze

  class TooLarge < StandardError; end
  class Invalid < StandardError; end

  def self.decode(body)
    raise TooLarge if body.bytesize > MAX_BYTES
    body = body.dup.force_encoding(Encoding::UTF_8)
    raise Invalid unless body.valid_encoding?

    envelope = JSON.parse(body, max_nesting: 4, allow_duplicate_key: false)
    raise Invalid unless envelope.is_a?(Hash) && envelope.keys == ["events"]

    events = envelope.fetch("events")
    raise Invalid unless events.is_a?(Array) && events.any?
    raise TooLarge if events.length > MAX_EVENTS

    events.map do |event|
      raise Invalid unless valid_event?(event)

      {
        schema_version: event["schema"], app: event["app"], build: event["build"], recording: event["recording"],
        sequence: event["sequence"], elapsed_ms: event["elapsedMS"], section: event["section"], kind: event["kind"],
        control: event["control"], key_window_ms: event["keyWindowMS"], active_ms: event["activeMS"],
        details: event.slice("catalog", "controls", "role", "point", "viewport", "button")
      }
    end
  rescue JSON::ParserError
    raise Invalid
  end

  def self.valid_event?(event)
    return false unless event.is_a?(Hash) && (REQUIRED - event.keys).empty?

    kind = event["kind"]
    return false unless REQUIRED_BY_KIND.key?(kind) || OPTIONAL_BY_KIND.key?(kind)

    required = REQUIRED_BY_KIND.fetch(kind, [])
    allowed = required + OPTIONAL_BY_KIND.fetch(kind, [])
    return false unless (required - event.keys).empty? && (event.keys - REQUIRED - allowed).empty?
    return false unless event["schema"].eql?(1) && event["app"] == APP && SECTIONS.include?(event["section"])
    return false unless event["build"].is_a?(String) && event["build"].bytesize <= 32 &&
      event["build"].ascii_only? && BUILD.match?(event["build"])
    return false unless event["recording"].is_a?(String) && event["recording"].ascii_only? && UUID.match?(event["recording"])
    return false unless integer?(event["sequence"], minimum: 1) && integer?(event["elapsedMS"])

    return false unless allowed.all? { |field| !event.key?(field) || valid_field?(field, event[field], kind) }

    case kind
    when "sectionLeft"
      !event.key?("activeMS") || event["activeMS"] <= event["keyWindowMS"]
    when "pointerDown", "movement"
      # The recorder rounds points, but the viewport can have fractional dimensions.
      event["point"].zip(event["viewport"]).all? { |coordinate, size| size.positive? && coordinate.between?(0, size + 0.5) }
    else
      true
    end
  end

  def self.valid_field?(field, value, kind)
    case field
    when "catalog"
      vocabulary_list?(value, NAVIGATION)
    when "controls"
      vocabulary_list?(value, CONTROLS)
    when "control"
      (kind == "outcome" ? OUTCOMES : CONTROLS).include?(value)
    when "role"
      ROLES.include?(value)
    when "point", "viewport"
      value.is_a?(Array) && value.length == 2 &&
        value.all? { |coordinate| coordinate.is_a?(Numeric) && coordinate.to_f.finite? }
    when "button", "keyWindowMS", "activeMS"
      integer?(value)
    else
      false
    end
  end

  def self.integer?(value, minimum: 0)
    value.is_a?(Integer) && value.between?(minimum, MAX_INTEGER)
  end

  def self.vocabulary_list?(value, vocabulary)
    value.is_a?(Array) && value.length <= vocabulary.length && (value - vocabulary).empty?
  end

  private_class_method :valid_event?, :valid_field?, :integer?, :vocabulary_list?
end
