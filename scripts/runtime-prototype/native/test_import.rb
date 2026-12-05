require "minitest/autorun"
require "tmpdir"
require_relative "runtime"

# The runtime's half of a Docker beta import, with bin/restore and the app
# played by the test: the order of the restore calls, and resumption.
class NativeImportTest < Minitest::Test
  PROFILE = '{"version":1,"schema":"s","system_identifier":"1","database":"leverage_production","build":"b"}'.freeze

  def setup
    @dir = Dir.mktmpdir
    @folder = File.join(@dir, "runtime-import")
    @input = File.join(@folder, "input")
    @reply = File.join(@folder, "reply")
    [ @folder, @input, @reply ].each { |path| Dir.mkdir(path, 0o700) }
    @calls = []
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  # The app answers the runtime's profile with the fenced export, and its
  # receipt with the handoff proof.
  def app
    lambda do
      if File.file?(File.join(@reply, "receipt.json"))
        File.write(File.join(@input, "handed-off.json"), "{}")
      elsif File.file?(File.join(@reply, "target.json"))
        File.write(File.join(@input, "fenced.json"), "{}")
      else
        flunk "the runtime waited before publishing its profile"
      end
    end
  end

  def restore
    lambda do |*args, out: nil|
      @calls << args
      File.write(out, "I, [log] production logger line\n#{PROFILE}\n") if args == [ "--target-profile" ]
      File.write(File.join(@reply, "receipt.json"), "{}") if args.include?("--stage-runtime")
    end
  end

  def test_no_selection_does_nothing
    NativeRuntime.import_beta(File.join(@dir, "missing"), restore: restore, wait: app)
    assert_empty @calls
  end

  def test_profile_stage_and_enable_follow_the_app
    NativeRuntime.import_beta(@folder, restore: restore, wait: app)
    assert_equal [ [ "--target-profile" ],
      [ File.join(@input, "source.dump"), "--stage-runtime", "--source-checkpoint", File.join(@input, "fenced.json"),
        "--stage-receipt", File.join(@reply, "receipt.json") ],
      [ "--enable-handoff", File.join(@input, "handed-off.json") ] ], @calls
    assert_equal "#{PROFILE}\n", File.read(File.join(@reply, "target.json"))
    assert_equal 0o600, File.stat(File.join(@reply, "target.json")).mode & 0o777
    assert File.file?(File.join(@reply, "enabled"))
    @calls.clear
    # A later start finds the import enabled and leaves the database alone.
    NativeRuntime.import_beta(@folder, restore: restore, wait: app)
    assert_empty @calls
  end

  def test_a_committed_handoff_only_enables_again
    File.write(File.join(@input, "handed-off.json"), "{}")
    NativeRuntime.import_beta(@folder, restore: restore, wait: -> { flunk "no wait after handoff" })
    assert_equal [ [ "--enable-handoff", File.join(@input, "handed-off.json") ] ], @calls
  end

  def test_a_failed_step_names_itself_for_the_app_and_stops
    failing = ->(*_args, out: nil) { File.write(out, "not json\n") if out }
    assert_raises(RuntimeError) { NativeRuntime.import_beta(@folder, restore: failing, wait: app) }
    assert_equal [ "failed" ], Dir.children(@reply)
    assert_equal "profile\n", File.read(File.join(@reply, "failed"))
    stopped = ->(*args, out: nil) { args.include?("--stage-runtime") ? raise("workspace setup failed") : restore.call(*args, out: out) }
    assert_raises(RuntimeError) { NativeRuntime.import_beta(@folder, restore: stopped, wait: app) }
    assert_equal "stage\n", File.read(File.join(@reply, "failed"))
    refute File.exist?(File.join(@reply, "enabled"))
    refute File.exist?(File.join(@input, "handed-off.json"))
    # A later start that succeeds clears the failure.
    NativeRuntime.import_beta(@folder, restore: restore, wait: app)
    refute File.exist?(File.join(@reply, "failed"))
  end

  def test_the_apps_stop_is_not_a_failure
    closing = -> { raise NativeWorkspace::Closing }
    assert_raises(NativeWorkspace::Closing) { NativeRuntime.import_beta(@folder, restore: restore, wait: closing) }
    refute File.exist?(File.join(@reply, "failed"))
  end
end
