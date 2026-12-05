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

  test "the release image and the native Mac candidate each read their own sealed identity and permit" do
    paths = Leverage::ReleasePaths
    stub_const(paths, :DARWIN, false) do
      assert_equal "/etc/leverage-owner-auth", paths.marker("leverage-owner-auth")
      assert_equal "/etc/leverage-release-build", paths.marker("leverage-release-build")
      assert_equal "/run/leverage-release/status.json", paths.record
    end
    stub_const(paths, :DARWIN, true) do
      assert_equal Rails.root.join("config/native-release/leverage-release-build").to_s,
        paths.marker("leverage-release-build")
      assert_equal File.join(Etc.getpwuid.dir,
        "Library/Application Support/Leverage Native Candidate/server/release-status/status.json"), paths.record
    end
  end
end
