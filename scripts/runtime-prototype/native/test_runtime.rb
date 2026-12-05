require "minitest/autorun"
require "tmpdir"
require_relative "runtime"
require_relative "../../../api/lib/leverage/release_paths"
require_relative "../../../api/lib/leverage/lease_clock_source"

class NativeRuntimeTest < Minitest::Test
  def test_lease_clock_uses_this_boot_and_elapsed_time_across_sleep
    boot = Leverage::LeaseClockSource.boot_id
    assert_match(/\A[0-9a-f-]{36}\z/, boot)
    assert_equal boot, Leverage::LeaseClockSource.boot_id
    before = Leverage::LeaseClockSource.elapsed_us
    sleep 0.005
    assert_operator Leverage::LeaseClockSource.elapsed_us, :>, before
    if RUBY_PLATFORM.include?("darwin")
      assert_equal IO.popen(["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"], &:read).strip.downcase, boot
      # CLOCK_UPTIME_RAW stops during sleep; the lease clock must not.
      awake = Process.clock_gettime(Process::CLOCK_UPTIME_RAW, :microsecond)
      assert_operator Leverage::LeaseClockSource.elapsed_us, :>=, awake
    end
  end

  def test_exclusive_port_stays_owned_by_its_listener
    a = TCPServer.new("127.0.0.1", 0)
    assert_raises(Errno::EADDRINUSE) { NativeRuntime.listen(a.addr[1]..a.addr[1]) }
    a.close
    b = NativeRuntime.listen(0..0)
    assert_equal "127.0.0.1", b.local_address.ip_address
  ensure
    a&.close
    b&.close
  end

  def test_database_credentials_reopen_only_in_private_regular_file
    Dir.mktmpdir do |path|
      first = NativeRuntime.credentials(path)
      assert_equal first, NativeRuntime.credentials(path)
      file = File.join(path, "database-secrets.json")
      assert_equal 0o600, File.stat(file).mode & 0o777
      assert_equal 3, first.values.uniq.size
      File.chmod(0o644, file)
      assert_raises(SecurityError) { NativeRuntime.credentials(path) }
      File.unlink(file)
      File.symlink("/dev/null", file)
      assert_raises(SecurityError) { NativeRuntime.credentials(path) }
    end
  end

  def test_packaged_native_identity_is_relative_to_the_api_and_permit_is_private
    skip "requires a Darwin build" unless RUBY_PLATFORM.include?("darwin")
    root = File.expand_path("../../../api", __dir__)
    assert_equal File.join(root, "config/native-release/leverage-owner-auth"), Leverage::ReleasePaths.marker("leverage-owner-auth")
    record = "/private/support/native-release-status/status.json"
    previous = ENV["LEVERAGE_RELEASE_RECORD"]
    ENV["LEVERAGE_RELEASE_RECORD"] = record
    assert_equal record, Leverage::ReleasePaths.record
    ENV.delete("LEVERAGE_RELEASE_RECORD")
    assert_equal "", Leverage::ReleasePaths.record
  ensure
    previous ? ENV["LEVERAGE_RELEASE_RECORD"] = previous : ENV.delete("LEVERAGE_RELEASE_RECORD")
  end

  def test_workspace_paths_stay_in_a_support_folder_only_this_user_writes
    Dir.mktmpdir do |dir|
      support = File.join(File.realpath(dir), "Application Support", "leverage")
      FileUtils.mkdir_p(support, mode: 0o700)
      args = ->(root = support) do
        [File.join(root, "native"), File.join(root, "native-release-status"), "47130", "47139",
         File.join(root, "boot-0123abcd"), "seed"]
      end
      NativeWorkspace.new(args.call)
      File.chmod(0o755, support)
      NativeWorkspace.new(args.call)
      File.chmod(0o775, support)
      assert_raises(RuntimeError) { NativeWorkspace.new(args.call) }
      File.chmod(0o700, support)
      bad = args.call
      bad[1] = File.join(dir, "native-release-status")
      assert_raises(RuntimeError) { NativeWorkspace.new(bad) }
      # The Docker beta's API reads server/release-status and refuses every
      # request under another build's record: never this runtime's.
      bad = args.call
      bad[1] = File.join(support, "server/release-status")
      assert_raises(RuntimeError) { NativeWorkspace.new(bad) }
      bad = args.call
      bad[0] = File.join(support, "guest")
      assert_raises(RuntimeError) { NativeWorkspace.new(bad) }
      assert_raises(RuntimeError) { NativeWorkspace.new(args.call("relative/leverage")) }
      bad = args.call
      bad[3] = "47140"
      assert_raises(RuntimeError) { NativeWorkspace.new(bad) }
    end
  end
end
