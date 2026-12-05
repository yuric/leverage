require "test_helper"
require "tmpdir"

class ReleasePermitTest < ActiveSupport::TestCase
  test "a packaged API requires its own unexpired read-only permit, including after a downgrade" do
    Dir.mktmpdir do |folder|
      path = File.join(folder, "status.json")
      id = "11111111-1111-4111-8111-111111111111"
      check = ->(now, build = id) { Leverage::ReleasePermit.allowed?(build: build, path: path, now: now) }
      assert check.call(100, nil)
      refute check.call(100, "")
      refute check.call(100)
      record = { build_id: id, verified_at: 100, permit_until: 101, usable_offline: true }
      File.write(path, record.to_json)
      assert check.call(100)
      refute check.call(99)
      refute check.call(101)
      refute check.call(100, "prior")
      File.write(path, record.merge(usable_offline: false).to_json)
      refute check.call(100)
      File.write(path, record.merge(permit_until: 100 + 604801).to_json)
      refute check.call(100)
      File.write(path, "{}")
      refute check.call(100)
    end
  end

  test "the release image and the native Mac runtime each read their own sealed identity and permit" do
    paths = Leverage::ReleasePaths
    stub_const(paths, :DARWIN, false) do
      assert_equal "/etc/leverage-owner-auth", paths.marker("leverage-owner-auth")
      assert_equal "/etc/leverage-release-build", paths.marker("leverage-release-build")
      assert_equal "/run/leverage-release/status.json", paths.record
    end
    stub_const(paths, :DARWIN, true) do
      assert_equal Rails.root.join("config/native-release/leverage-release-build").to_s,
        paths.marker("leverage-release-build")
      record = "/private/support/server/release-status/status.json"
      with_record(record) { assert_equal record, paths.record }
      # Without the runtime's path no permit is found, so a hosted build refuses to start.
      with_record(nil) do
        assert_equal "", paths.record
        assert_not Leverage::ReleasePermit.allowed?(build: "f53ee094-b71d-4216-9dd8-d365d1dc83e5", path: paths.record)
      end
    end
  end

  private

  def with_record(value)
    previous = ENV["LEVERAGE_RELEASE_RECORD"]
    value ? ENV["LEVERAGE_RELEASE_RECORD"] = value : ENV.delete("LEVERAGE_RELEASE_RECORD")
    yield
  ensure
    previous ? ENV["LEVERAGE_RELEASE_RECORD"] = previous : ENV.delete("LEVERAGE_RELEASE_RECORD")
  end
end
