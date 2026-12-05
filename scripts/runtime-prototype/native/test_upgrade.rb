require "minitest/autorun"
require "tmpdir"
require_relative "runtime"

class NativeBuildMarkerTest < Minitest::Test
  OLD = "11111111-1111-4111-8111-111111111111"
  NEW = "22222222-2222-4222-8222-222222222222"

  def test_existing_database_requires_an_intact_build_record
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "native-build")
      NativeRuntime.verify_build_marker!(marker, NEW, initialized: false)
      assert_raises(RuntimeError) { NativeRuntime.verify_build_marker!(marker, NEW, initialized: true) }
      File.write(marker, "bad")
      assert_raises(RuntimeError) { NativeRuntime.verify_build_marker!(marker, NEW, initialized: true) }
      NativeRuntime.record_build!(marker, OLD)
      assert_equal 0o600, File.stat(marker).mode & 0o777
      NativeRuntime.verify_build_marker!(marker, NEW, initialized: true)
      assert_equal OLD, File.read(marker)
      assert_raises(RuntimeError) { NativeRuntime.verify_build_marker!(marker, "invalid", initialized: true) }
    end
  end
end
