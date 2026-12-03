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
