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
    @cleared = 0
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

  # Clearing an unused native database is the runtime's; the test counts it.
  def import(folder, restore:, wait:, clear: -> { @cleared += 1; true })
    NativeRuntime.import_beta(folder, restore: restore, wait: wait, clear: clear)
  end

  def test_no_selection_does_nothing
    import(File.join(@dir, "missing"), restore: restore, wait: app)
    assert_empty @calls
  end

  def test_profile_stage_and_enable_follow_the_app
    import(@folder, restore: restore, wait: app)
    assert_equal [ [ "--target-profile" ],
      [ File.join(@input, "source.dump"), "--stage-runtime", "--source-checkpoint", File.join(@input, "fenced.json"),
        "--stage-receipt", File.join(@reply, "receipt.json") ],
      [ "--enable-handoff", File.join(@input, "handed-off.json") ] ], @calls
    assert_equal "#{PROFILE}\n", File.read(File.join(@reply, "target.json"))
    assert_equal 0o600, File.stat(File.join(@reply, "target.json")).mode & 0o777
    assert File.file?(File.join(@reply, "enabled"))
    assert_equal 1, @cleared
    @calls.clear
    # A later start finds the import enabled and leaves the database alone.
    import(@folder, restore: restore, wait: app)
    assert_empty @calls
  end

  def test_a_committed_handoff_only_enables_again
    File.write(File.join(@input, "handed-off.json"), "{}")
    import(@folder, restore: restore, wait: -> { flunk "no wait after handoff" })
    assert_equal [ [ "--enable-handoff", File.join(@input, "handed-off.json") ] ], @calls
    assert_equal 0, @cleared
  end

  def test_a_native_workspace_with_data_is_never_replaced
    assert_raises(RuntimeError) { import(@folder, restore: restore, wait: app, clear: -> { false }) }
    assert_empty @calls
    assert_equal [ "failed" ], Dir.children(@reply)
    assert_equal "populated\n", File.read(File.join(@reply, "failed"))
  end

  # The app parks native/ with an abandoned import only when this profile
  # exists (InstalledBetaImport.finishParking), so it must follow the clear.
  def test_the_profile_is_published_only_after_the_database_was_cleared
    seen = []
    clear = -> { seen << File.exist?(File.join(@reply, "target.json")); true }
    import(@folder, restore: restore, wait: app, clear: clear)
    assert_equal [ false ], seen
    assert File.file?(File.join(@reply, "target.json"))
  end

  # The clear step's psql gets the owner's password in its environment,
  # never in its arguments, which every user of the Mac can list.
  def test_database_queries_keep_the_password_out_of_psql_arguments
    support = File.join(File.realpath(@dir), "leverage")
    FileUtils.mkdir_p(support, mode: 0o700)
    workspace = NativeWorkspace.new([ File.join(support, "native"), File.join(support, "native-release-status"),
      "47130", "47139", File.join(support, "boot-0123abcd"), "reopen" ])
    password = "0f" * 32
    workspace.instance_variable_set(:@secrets, { "owner" => password, "role" => "1e" * 32, "secret" => "2d" * 64 })
    workspace.instance_variable_set(:@sock, @dir)
    workspace.instance_variable_set(:@base, { "LANG" => "en_US.UTF-8", "TZ" => "UTC", "PATH" => "/usr/bin:/bin" })
    ran = []
    workspace.define_singleton_method(:once) do |env, command, out:|
      ran << [ env, command ]
      File.write(out, "t\n")
    end
    assert_equal "t", workspace.query("postgres", "SELECT 1")
    env, command = ran.fetch(0)
    refute command.any? { |argument| argument.include?(password) }, "the password is in psql's arguments"
    assert_equal password, env.fetch("PGPASSWORD")
    assert_equal [ "-h", @dir, "-p", "5432", "-U", "leverage", "-d", "postgres" ], command[command.index("-h"), 8]
  end

  def test_a_fenced_export_is_staged_without_clearing_again
    File.write(File.join(@input, "fenced.json"), "{}")
    import(@folder, restore: restore, wait: app, clear: -> { flunk "cleared after the fence" })
    assert_equal [ "--target-profile" ], @calls.first
    assert File.file?(File.join(@reply, "enabled"))
  end

  def test_a_failed_step_names_itself_for_the_app_and_stops
    failing = ->(*_args, out: nil) { File.write(out, "not json\n") if out }
    assert_raises(RuntimeError) { import(@folder, restore: failing, wait: app) }
    assert_equal [ "failed" ], Dir.children(@reply)
    assert_equal "profile\n", File.read(File.join(@reply, "failed"))
    stopped = ->(*args, out: nil) { args.include?("--stage-runtime") ? raise("workspace setup failed") : restore.call(*args, out: out) }
    assert_raises(RuntimeError) { import(@folder, restore: stopped, wait: app) }
    assert_equal "stage\n", File.read(File.join(@reply, "failed"))
    refute File.exist?(File.join(@reply, "enabled"))
    refute File.exist?(File.join(@input, "handed-off.json"))
    # A later start that succeeds clears the failure.
    import(@folder, restore: restore, wait: app)
    refute File.exist?(File.join(@reply, "failed"))
  end

  def test_the_apps_stop_is_not_a_failure
    closing = -> { raise NativeWorkspace::Closing }
    assert_raises(NativeWorkspace::Closing) { import(@folder, restore: restore, wait: closing) }
    refute File.exist?(File.join(@reply, "failed"))
  end
end
