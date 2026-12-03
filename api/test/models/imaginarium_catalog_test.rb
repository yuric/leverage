require "test_helper"

class ImaginariumCatalogTest < ActiveSupport::TestCase
  # A one-pixel JPEG, without camera or color profile metadata.
  JPEG = (
    "/9j/wAALCAABAAEBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9" \
    "AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVW" \
    "V1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW" \
    "19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoK" \
    "CgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/90ABAAB/9oACAEBAAA/AP5/6//Z"
  ).freeze

  test "the initialized test database has the complete launch catalog and different images" do
    launch = ImaginariumCatalog.find(1).document
    assert_equal JSON.parse(File.read(Rails.root.join("db/imaginarium_catalog.json"))), launch
    categories = launch.fetch("categories")
    entries = launch.fetch("entries")
    assert_equal [ "Pictures", "Websites", "Apps", "Games", "Automations", "Gifts", "Learning", "Home and life" ], categories.pluck("name")
    assert_equal categories.to_h { |category| [ category.fetch("id"), 4 ] }, entries.pluck("category").tally
    assert_equal 32, entries.pluck("image").uniq.size
    assert entries.select { |entry| entry.fetch("category") == "pictures" }.all? { |entry| entry.fetch("needs") == [ "image_tool" ] }
    assert ImaginariumCatalog.new(version: 1, document: launch).valid?
  end

  test "a publication is immutable and retries of the same JSON are idempotent" do
    original = snapshot
    revision = ImaginariumCatalog.publish!(original)
    retry_document = original.to_a.reverse.to_h

    assert_equal revision, ImaginariumCatalog.publish!(retry_document)
    assert_equal original, revision.reload.document
    assert_equal 1, ImaginariumCatalog.where(version: original.fetch("version")).count

    retry_document.fetch("entries").first["title"] = "New wording"
    assert_raises(ImaginariumCatalog::VersionConflict) { ImaginariumCatalog.publish!(retry_document) }
    assert_equal "Pocket to-do", revision.reload.document.dig("entries", 0, "title")
  end

  test "latest follows the version while historical lookups match an exact version and id" do
    highest = ImaginariumCatalog.publish!(snapshot(version: 2_147_483_647, entry_id: "new-entry"))
    historical = ImaginariumCatalog.publish!(snapshot)

    assert_equal highest, ImaginariumCatalog.latest
    assert ImaginariumCatalog.includes_entry?(historical.version, "pocket-to-do")
    assert ImaginariumCatalog.includes_entry?(highest.version, "new-entry")
    refute ImaginariumCatalog.includes_entry?(historical.version, "new-entry")
    refute ImaginariumCatalog.includes_entry?(highest.version, "pocket-to-do")
    refute ImaginariumCatalog.includes_entry?(3, "new-entry")
    refute ImaginariumCatalog.includes_entry?(highest.version.to_s, "new-entry")
    refute ImaginariumCatalog.includes_entry?(highest.version, nil)
  end

  test "publication rejects the catalog defects described in FR-028" do
    assert_invalid("category does not exist") { |_doc, entry| entry["category"] = "games" }
    assert_invalid("duplicate category") { |doc| doc["categories"] *= 2 }
    [ "Apps_3", "a" * 129 ].each do |category_id|
      assert_invalid("invalid category id") do |doc, entry|
        doc["categories"].first["id"] = category_id
        entry["category"] = category_id
      end
    end
    assert_invalid("duplicate entry") { |doc| doc["entries"] *= 2 }
    assert_invalid("entry id format") { |_doc, entry| entry["id"] = "Pocket_To_Do" }
    assert_invalid("entry id length") { |_doc, entry| entry["id"] = "a" * 129 }
    assert_invalid("unknown fill") { |_doc, entry| entry["prompt"] = "{look} and {extra}" }
    assert_invalid("unused fill") { |_doc, entry| entry["prompt"] = "Build a to-do app." }
    assert_invalid("opening brace") { |_doc, entry| entry["prompt"] = "Build {{look}" }
    assert_invalid("closing brace") { |_doc, entry| entry["prompt"] = "Build {look}}" }
    assert_invalid("duplicate fill") { |_doc, entry| entry["fills"] *= 2 }
    assert_invalid("fill key format") { |_doc, entry| entry["fills"].first["key"] = "bad-key" }
    assert_invalid("missing fills") { |_doc, entry| entry["fills"] = [] }
    assert_invalid("too many fills") do |_doc, entry|
      entry["fills"] = 5.times.map { |i| { "key" => "k#{i}", "label" => "An option", "default" => "One" } }
      entry["prompt"] = "Build #{5.times.map { |i| "{k#{i}}" }.join(' ')}"
    end
    assert_invalid("missing Done when checks") { |_doc, entry| entry["done_when"] = [ "It opens" ] }
    assert_invalid("too many Done when checks") { |_doc, entry| entry["done_when"] *= 3 }
    assert_invalid("blank Done when check") { |_doc, entry| entry["done_when"][0] = " \n " }
    assert_invalid("blank category name") { |doc| doc["categories"].first["name"] = " " }
    assert_invalid("blank fill default") { |_doc, entry| entry["fills"].first["default"] = "\n" }
    assert_invalid("blank title") { |_doc, entry| entry["title"] = "\u00a0" }
    assert_invalid("nonpositive estimate") { |_doc, entry| entry["minutes"] = 0 }
    assert_invalid("fractional estimate") { |_doc, entry| entry["minutes"] = 5.5 }
    assert_invalid("unknown need") { |_doc, entry| entry["needs"] = [ "a_spaceship" ] }
  end

  test "publication checks document types, keys and version bounds" do
    [ nil, "", [], { version: 2 } ].each do |bad_document|
      assert_raises(ActiveRecord::RecordInvalid) { ImaginariumCatalog.publish!(bad_document) }
    end
    [ 0, -1, 2_147_483_648, "2", 2.0 ].each do |bad_version|
      assert_invalid("version #{bad_version.inspect}") { |doc| doc["version"] = bad_version }
    end
    assert_invalid("extra document key") { |doc| doc["metadata"] = {} }
    assert_invalid("extra entry key") { |_doc, entry| entry["metadata"] = {} }
    assert_invalid("entry keys and types") { |doc| doc["entries"] = [ nil ] }
    assert_invalid("category keys and types") { |doc| doc["categories"] = { "apps" => "Apps" } }
    assert_invalid("needs array") { |_doc, entry| entry["needs"] = "image_tool" }
    assert_invalid("text with a null character") { |_doc, entry| entry["description"] = "\u0000" }
    assert_invalid("oversized snapshot") { |_doc, entry| entry["description"] = "a" * (8 * 1024 * 1024) }
  end

  test "published text fits the task interface with default values filled in" do
    assert_invalid("long task title") { |_doc, entry| entry["title"] = "a" * 301 }
    assert_invalid("long task prompt") { |_doc, entry| entry["prompt"] = "{look}" + "a" * 24_002 }
    assert_invalid("long Done when check") { |_doc, entry| entry["done_when"][0] = "a" * 2_001 }
    assert_invalid("long filled prompt") do |_doc, entry|
      entry["prompt"] = "Build {look} in {look}."
      entry["fills"].first["default"] = "a" * 12_000
    end
  end

  test "publication requires a strict base64 JPEG of a bounded size" do
    assert_invalid("missing image") { |_doc, entry| entry.delete("image") }
    assert_invalid("invalid base64") { |_doc, entry| entry["image"] = "#{JPEG}\n" }
    assert_invalid("malformed JPEG") { |_doc, entry| entry["image"] = Base64.strict_encode64("\xFF\xD8junk\xFF\xD9".b) }
    assert_invalid("non-JPEG") { |_doc, entry| entry["image"] = Base64.strict_encode64("not a JPEG") }
    assert_invalid("oversized image") { |_doc, entry| entry["image"] = Base64.strict_encode64("a" * (256 * 1024 + 1)) }
    assert_invalid("oversized dimensions") do |_doc, entry|
      oversized = Base64.strict_decode64(JPEG)
      oversized[7, 2] = "\x7f\xff".b
      entry["image"] = Base64.strict_encode64(oversized)
    end
    assert_invalid("data after an early JPEG end marker") do |_doc, entry|
      bytes = Base64.strict_decode64(JPEG) + "trailing bytes\xFF\xD9".b
      entry["image"] = Base64.strict_encode64(bytes)
    end
    assert_invalid("a scan too short for the declared frame") do |_doc, entry|
      bytes = Base64.strict_decode64(JPEG)
      bytes[7, 4] = [ 512, 512 ].pack("n2")
      scan_marker = bytes.index("\xFF\xDA".b)
      scan_start = scan_marker + 2 + bytes.unpack1("n", offset: scan_marker + 2)
      entry["image"] = Base64.strict_encode64(bytes.byteslice(0, scan_start + 1) + "\xFF\xD9".b)
    end
  end

  test "running the seeds again retains the initial and newer published snapshots" do
    latest = ImaginariumCatalog.publish!(snapshot)

    assert_no_difference "ImaginariumCatalog.count" do
      Rails.application.load_seed
    end
    assert_equal latest, ImaginariumCatalog.latest
    assert ImaginariumCatalog.includes_entry?(1, "storybook-pet-portrait")
  end

  # FR-038: what counts as the entry's own, unedited contract.
  test "an unedited prompt is the entry's title, prompt with non-blank fill-ins, and Done when checks then a review" do
    document = snapshot
    document["entries"][0]["prompt"] = "Build a to-do app with a {look} look.\nKeep the {look} look everywhere."
    ImaginariumCatalog.publish!(document)
    criteria = [ { "text" => "It opens", "kind" => "build" }, { "text" => "It saves a task", "kind" => "build" },
                 { "text" => "A second agent reviews the work", "kind" => "review" } ]
    unedited = ->(details, title: "Pocket to-do", checks: criteria) do
      ImaginariumCatalog.unedited_prompt?(2, "pocket-to-do", title: title, details: details, criteria: checks)
    end

    assert unedited.call("Build a to-do app with a chalk\nboard look.\nKeep the chalk\nboard look everywhere.")
    refute unedited.call("Build a to-do app with a chalk look.\nKeep the paper look everywhere."), "one fill-in, two texts"
    refute unedited.call("Build a to-do app with a   look.\nKeep the   look everywhere."), "a blank fill-in"
    refute unedited.call("Build a to-do app with a paper look.\nKeep the paper look everywhere. Also purple.")
    refute unedited.call("Build a to-do app with a paper look.\nKeep the paper look everywhere.", title: "To-do")
    refute unedited.call("Build a to-do app with a paper look.\nKeep the paper look everywhere.", checks: criteria.reverse)
    refute unedited.call("Build a to-do app with a paper look.\nKeep the paper look everywhere.", checks: criteria.last(1))
    refute ImaginariumCatalog.unedited_prompt?(2, "no-such-entry", title: "Pocket to-do",
      details: "Build a to-do app with a paper look.\nKeep the paper look everywhere.", criteria: criteria)
  end

  private

  def assert_invalid(label)
    document = snapshot
    yield document, document["entries"].first
    assert_raises(ActiveRecord::RecordInvalid, label) { ImaginariumCatalog.publish!(document) }
    refute ImaginariumCatalog.exists?(version: 2), label
  end

  def snapshot(version: 2, entry_id: "pocket-to-do")
    {
      "version" => version,
      "categories" => [ { "id" => "apps", "name" => "Apps" } ],
      "entries" => [ {
        "id" => entry_id, "category" => "apps", "title" => "Pocket to-do", "description" => "A tiny to-do app.",
        "minutes" => 5, "fills" => [ { "key" => "look", "label" => "Look", "default" => "paper" } ],
        "prompt" => "Build a to-do app with a {look} look.", "done_when" => [ "It opens", "It saves a task" ],
        "needs" => [], "image" => JPEG
      } ]
    }
  end
end
