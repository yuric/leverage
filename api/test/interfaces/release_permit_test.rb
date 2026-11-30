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
end
