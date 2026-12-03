class ImaginariumCatalog < ApplicationRecord
  self.primary_key = :version

  MAX_VERSION = 2_147_483_647
  MAX_DOCUMENT_BYTES = 8 * 1024 * 1024
  LAUNCH_FILE = Rails.root.join("db/imaginarium_catalog.json").freeze

  class VersionConflict < StandardError; end
  class InvalidFile < StandardError; end

  validates_with DocumentValidator

  def self.latest = order(version: :desc).first

  def self.includes_entry?(version, entry_id)
    return false unless valid_version?(version) && entry_id.is_a?(String)

    where(version: version).where("(document -> 'entries') @> ?::jsonb", [ { id: entry_id } ].to_json).exists?
  end

  def self.valid_version?(version) = version.is_a?(Integer) && version.between?(1, MAX_VERSION)

  # Whether an entry of a published revision needs something beyond a
  # coding agent, such as image_tool (FR-027).
  def self.needs?(version, entry_id, need)
    return false unless valid_version?(version) && entry_id.is_a?(String)

    where(version: version).where("(document -> 'entries') @> ?::jsonb", [ { id: entry_id, needs: [ need ] } ].to_json).exists?
  end

  # One entry of a published revision, without reading the others' images.
  def self.entry(version, entry_id)
    return unless valid_version?(version) && entry_id.is_a?(String)

    found = where(version: version).pick(Arel.sql(sanitize_sql_array([
      "(SELECT entry FROM jsonb_array_elements(document -> 'entries') AS entry WHERE entry ->> 'id' = ? LIMIT 1)",
      entry_id ])))
    found.is_a?(String) ? JSON.parse(found) : found
  end

  # Whether a contract is the gallery entry's own, as the gallery sends it
  # unedited (FR-038): the entry's title, its prompt with every fill-in
  # given a value that is not blank, and its Done when checks in order
  # followed by the one review. The review's wording is the app's.
  def self.unedited_prompt?(version, entry_id, title:, details:, criteria:)
    entry = self.entry(version, entry_id)
    return false unless entry && title == entry["title"] && details.is_a?(String)

    *builds, review = Array(criteria)
    return false unless review.is_a?(Hash) && review["kind"] == "review"
    return false unless builds.map { |criterion| criterion.is_a?(Hash) && criterion.values_at("kind", "text") } ==
      entry["done_when"].map { |text| [ "build", text ] }

    prompt_pattern(entry["prompt"]).match?(details)
  end

  # The prompt with each {key} standing for any text that is not blank; a
  # key named twice stands for the same text both times.
  def self.prompt_pattern(prompt)
    named = Set.new
    source = prompt.split(DocumentValidator::PLACEHOLDER, -1).each_with_index.map do |part, index|
      next Regexp.escape(part) if index.even?

      named.add?(part) ? "(?<#{part}>.*?\\S.*?)" : "\\k<#{part}>"
    end
    Regexp.new("\\A#{source.join}\\z", Regexp::MULTILINE)
  end
  private_class_method :prompt_pattern

  def self.install_launch!
    publish_file! unless exists?(version: 1)
  end

  def self.publish_file!(path = LAUNCH_FILE)
    contents = File.binread(path, MAX_DOCUMENT_BYTES + 1)
    raise InvalidFile, "The catalog file must be at most #{MAX_DOCUMENT_BYTES} bytes." if contents.bytesize > MAX_DOCUMENT_BYTES

    publish!(JSON.parse(contents, allow_duplicate_key: false))
  end

  def self.publish!(document)
    version = document["version"] if document.is_a?(Hash)
    # The primary key arbitrates concurrent publications. A savepoint lets
    # us compare with the existing revision after the unique-key violation.
    transaction(requires_new: true) { create!(version: version, document: document) }
  rescue ActiveRecord::RecordNotUnique
    existing = find(version)
    return existing if existing.document == document

    raise VersionConflict, "Catalog version #{version} already has different content. Publish under a new version."
  end
end
