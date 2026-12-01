require "base64"

class ImaginariumCatalog::DocumentValidator < ActiveModel::Validator
  DOCUMENT_KEYS = %w[version categories entries].freeze
  CATEGORY_KEYS = %w[id name].freeze
  ENTRY_KEYS = %w[id category title description minutes fills prompt done_when needs image].freeze
  FILL_KEYS = %w[key label default].freeze
  CATALOG_ID = /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  FILL_KEY = /\A[a-z][a-z0-9_]*\z/
  PLACEHOLDER = /\{([a-z][a-z0-9_]*)\}/
  MAX_IMAGE_BYTES = 256 * 1024

  class InvalidDocument < StandardError; end

  def validate(record)
    document = record.document
    require_keys(document, DOCUMENT_KEYS, "Catalog")
    check(ImaginariumCatalog.valid_version?(document["version"]) && record.version == document["version"],
      "Catalog version must be a positive 32-bit integer matching the revision.")

    categories = require_array(document["categories"], "Categories")
    category_ids = categories.each_with_index.map { |category, index| validate_category(category, index) }
    check(category_ids.uniq == category_ids, "Category ids must be unique.")

    categories_by_id = category_ids.to_set
    entries = require_array(document["entries"], "Entries")
    entry_ids = entries.each_with_index.map { |entry, index| validate_entry(entry, index, categories_by_id) }
    check(entry_ids.uniq == entry_ids, "Entry ids must be unique.")
    check(ActiveSupport::JSON.encode(document).bytesize <= ImaginariumCatalog::MAX_DOCUMENT_BYTES,
      "Catalog exceeds #{ImaginariumCatalog::MAX_DOCUMENT_BYTES} bytes.")
  rescue InvalidDocument => error
    record.errors.add(:document, error.message)
  rescue JSON::GeneratorError
    record.errors.add(:document, "must have valid JSON text.")
  end

  private

  def validate_category(category, index)
    label = "Category #{index + 1}"
    require_keys(category, CATEGORY_KEYS, label)
    require_text(category["name"], "#{label} name")
    require_id(category["id"], "#{label} id")
  end

  def validate_entry(entry, index, category_ids)
    label = "Entry #{index + 1}"
    require_keys(entry, ENTRY_KEYS, label)
    id, category, title, description, minutes, fills, prompt, done_when, needs, image = entry.values_at(*ENTRY_KEYS)
    require_id(id, "#{label} id")
    check(category_ids.include?(category), "#{label} category must name a catalog category.")
    require_text(title, "#{label} title", maximum: task_length_limit("title"))
    require_text(description, "#{label} description")
    require_text(prompt, "#{label} prompt", maximum: task_length_limit("details"))
    check(minutes.is_a?(Integer) && minutes.between?(1, (2**63) - 1), "#{label} minutes must be a positive integer.")
    check(require_array(needs, "#{label} needs").all?("image_tool"), "#{label} names an unknown tool.")
    validate_fills(fills, prompt, label)
    check(require_array(done_when, "#{label} Done when").size.between?(2, 4), "#{label} must have two to four Done when checks.")
    criterion_limit = schemas.fetch("CriterionInput").fetch("properties").fetch("text").fetch("maxLength")
    done_when.each { |text| require_text(text, "#{label} Done when check", maximum: criterion_limit) }
    check(valid_jpeg?(image), "#{label} image must be a base64 JPEG up to #{MAX_IMAGE_BYTES} bytes and #{ImaginariumCatalog::Jpeg::MAX_DIMENSION} pixels per side.")
    id
  end

  def validate_fills(fills, prompt, label)
    check(require_array(fills, "#{label} fill-ins").size.between?(1, 4), "#{label} must have one to four fill-ins.")
    defaults = {}
    fills.each do |fill|
      require_keys(fill, FILL_KEYS, "#{label} fill-in")
      key = require_text(fill["key"], "#{label} fill-in key")
      check(key.match?(FILL_KEY), "#{label} fill-in keys must be lowercase snake_case.")
      check(!defaults.key?(key), "#{label} fill-in keys must be unique.")
      require_text(fill["label"], "#{label} fill-in label")
      defaults[key] = require_text(fill["default"], "#{label} fill-in default").length
    end
    placeholders = prompt.scan(PLACEHOLDER).flatten
    check(placeholders.to_set == defaults.keys.to_set && !prompt.gsub(PLACEHOLDER, "").match?(/[{}]/),
      "#{label} prompt must name every fill-in and have no other braces.")

    expanded_length = prompt.length + placeholders.sum { |key| defaults.fetch(key) - key.length - 2 }
    check(expanded_length <= task_length_limit("details"), "#{label} prompt is too long with its default fill-ins.")
  end

  def require_keys(value, keys, label)
    check(value.is_a?(Hash) && value.size == keys.size && keys.all? { |key| value.key?(key) },
      "#{label} must have these keys: #{keys.join(', ')}.")
  end

  def require_text(value, label, maximum: nil)
    check(value.is_a?(String) && value.encoding.ascii_compatible? && value.valid_encoding? && value.present? && !value.include?("\0"),
      "#{label} must be nonempty text.")
    check(value.length <= maximum, "#{label} must be at most #{maximum} characters.") if maximum
    value
  end

  def require_id(value, label)
    id = require_text(value, label, maximum: 128)
    check(id.match?(CATALOG_ID), "#{label} must be lowercase kebab-case.")
    id
  end

  def schemas = Leverage::Contract.openapi.fetch("components").fetch("schemas")

  def task_length_limit(field)
    %w[AddTaskRequest CompleteContractRequest].map do |request|
      schemas.fetch(request).fetch("properties").fetch(field).fetch("maxLength")
    end.min
  end

  def require_array(value, label)
    check(value.is_a?(Array), "#{label} must be an array.")
    value
  end

  def check(condition, message)
    raise InvalidDocument, message unless condition
  end

  def valid_jpeg?(image)
    return false unless image.is_a?(String) && image.bytesize <= ((MAX_IMAGE_BYTES + 2) / 3) * 4

    bytes = Base64.strict_decode64(image)
    bytes.bytesize <= MAX_IMAGE_BYTES && ImaginariumCatalog::Jpeg.new(bytes).valid?
  rescue ArgumentError
    false
  end
end
