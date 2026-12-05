require "test_helper"

class LeaseClockSourceTest < ActiveSupport::TestCase
  S = Leverage::LeaseClockSource

  setup { S.instance_variable_set(:@darwin_boot_id, nil) }
  teardown { S.instance_variable_set(:@darwin_boot_id, nil) }

  test "the release image reads Linux's boot ID and the clock that counts suspend" do
    stub_const(S, :DARWIN, false) do
      assert_equal File.read("/proc/sys/kernel/random/boot_id").strip, S.boot_id
      assert_match S::UUID, S.boot_id
      before = Process.clock_gettime(Process::CLOCK_BOOTTIME, :microsecond)
      reading = S.elapsed_us
      assert_operator reading, :>=, before
      assert_operator reading, :<=, Process.clock_gettime(Process::CLOCK_BOOTTIME, :microsecond)
    end
  end

  test "a Mac reads its boot session once and refuses an unreadable one" do
    calls = 0
    session = lambda do
      calls += 1
      "0F1E2D3C-4B5A-4978-8877-665544332211\n"
    end
    stub_const(S, :DARWIN, true) do
      stub_const(S, :DARWIN_BOOT_ID, session) do
        assert_equal "0f1e2d3c-4b5a-4978-8877-665544332211", S.boot_id
        assert_equal S.boot_id, S.boot_id
        assert_equal 1, calls
      end
      [ "", "not-a-uuid", "0f1e2d3c-4b5a-4978-8877-66554433221" ].each do |output|
        S.instance_variable_set(:@darwin_boot_id, nil)
        stub_const(S, :DARWIN_BOOT_ID, -> { output }) do
          assert_raises(IOError) { S.boot_id }
        end
      end
    end
  end

  test "a Mac's elapsed reading comes from the raw monotonic clock" do
    stub_const(S, :DARWIN, true) do
      before = Process.clock_gettime(Process::CLOCK_MONOTONIC_RAW, :microsecond)
      reading = S.elapsed_us
      assert_operator reading, :>=, before
      assert_operator reading, :<=, Process.clock_gettime(Process::CLOCK_MONOTONIC_RAW, :microsecond)
    end
  end

  test "hosted leases read their clock from this source" do
    stub_const(S, :DARWIN_BOOT_ID, -> { "0F1E2D3C-4B5A-4978-8877-665544332211" }) do
      stub_const(S, :DARWIN, true) do
        clock = Leverage::Tokens.lease_clock
        assert_equal "0f1e2d3c-4b5a-4978-8877-665544332211", clock.boot_id
        assert_operator clock.elapsed_us, :<=, Process.clock_gettime(Process::CLOCK_MONOTONIC_RAW, :microsecond)
      end
    end
  end
end
