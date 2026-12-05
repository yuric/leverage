module Leverage
  # Where the offline hosted lease reads its clock (Tokens::LeaseClock).
  # Elapsed readings keep counting while the computer sleeps, ignore wall
  # clock changes, and are comparable only within one operating-system
  # boot, which boot_id names.
  #
  # Linux, the release image: the kernel's boot_id and CLOCK_BOOTTIME.
  # macOS, the native candidate: the boot session UUID and
  # CLOCK_MONOTONIC_RAW, which on Darwin counts sleep and is not slewed
  # (CLOCK_UPTIME_RAW is the Darwin clock that stops during sleep).
  module LeaseClockSource
    DARWIN = RUBY_PLATFORM.include?("darwin")
    UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
    LINUX_BOOT_ID = -> { File.read("/proc/sys/kernel/random/boot_id") }
    DARWIN_BOOT_ID = lambda do
      output = IO.popen([ "/usr/sbin/sysctl", "-n", "kern.bootsessionuuid" ], err: File::NULL, &:read)
      $?.success? ? output : ""
    end

    module_function

    def boot_id
      return LINUX_BOOT_ID.call.strip unless DARWIN

      # A process never outlives its boot, so one reading serves every lease.
      @darwin_boot_id ||= begin
        id = DARWIN_BOOT_ID.call.strip.downcase
        raise IOError, "Cannot identify this Mac boot" unless UUID.match?(id)

        id.freeze
      end
    end

    def elapsed_us
      Process.clock_gettime(DARWIN ? Process::CLOCK_MONOTONIC_RAW : Process::CLOCK_BOOTTIME, :microsecond)
    end
  end
end
