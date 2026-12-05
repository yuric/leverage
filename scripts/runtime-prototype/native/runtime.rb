require "fileutils"
require "json"
require "securerandom"
require "socket"
require "tmpdir"
require "uri"
require "rbconfig"
require "etc"
require "net/http"

module NativeRuntime
  module_function

  BUILD_ID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/

  def verify_build_marker!(marker, build, initialized:)
    raise "unexpected signed build" unless BUILD_ID.match?(build)
    begin
      stat = File.lstat(marker)
      raise "invalid workspace build record" unless stat.file? && stat.size == 36 && BUILD_ID.match?(File.read(marker))
    rescue Errno::ENOENT
      raise "missing workspace build record" if initialized
    end
  end

  def record_build!(marker, build)
    Dir.mktmpdir("native-build-", File.dirname(marker)) do |folder|
      staged = File.join(folder, "build")
      File.write(staged, build, perm: 0o600)
      File.rename(staged, marker)
    end
  end

  def listen(range)
    range.each do |port|
      begin
        return TCPServer.new("127.0.0.1", port)
      rescue Errno::EADDRINUSE
        next
      end
    end
    raise Errno::EADDRINUSE, "No free workspace port"
  end

  # The destination half of the Docker beta import. The app fences and
  # exports the beta (mac/Sources/LeverageAppServices/InstalledBeta*.swift,
  # compatible with scripts/beta_runtime_cutover.py) and writes input/; this
  # runtime answers in reply/ through bin/restore's runtime handoff
  # (api/lib/leverage/runtime_handoff.rb). Every step can be repeated after
  # an interruption. Runs before the API, sweep or backup can open the
  # database. A failed step is named in reply/failed for the app. Before
  # anything is exported, clear drops a native database nobody has used and
  # returns false over one that holds data, which the import never replaces.
  # The profile follows a clear: an abandoned import takes native/ with it
  # only if reply/target.json exists (InstalledBetaImport.finishParking).
  def import_beta(folder, restore:, wait:, clear:)
    return unless File.directory?(folder)

    input = File.join(folder, "input")
    reply = File.join(folder, "reply")
    enabled = File.join(reply, "enabled")
    return if File.file?(enabled)

    proof = File.join(input, "handed-off.json")
    fenced = File.join(input, "fenced.json")
    FileUtils.rm_f(File.join(reply, "failed"))
    step = "profile"
    unless File.file?(proof)
      unless File.file?(fenced) || clear.call
        step = "populated"
        raise "the native workspace already holds data"
      end
      publish(File.join(reply, "target.json")) do |path|
        restore.call("--target-profile", out: path)
        # Only the profile's JSON line; a logger may also write to stdout.
        profile = File.readlines(path).map(&:strip).reverse.find { |line| line.start_with?("{") }
        raise "invalid target profile" unless profile && JSON.parse(profile).is_a?(Hash)

        File.write(path, profile + "\n")
      end
      wait.call until File.file?(fenced) || File.file?(proof)
      unless File.file?(proof)
        step = "stage"
        restore.call(File.join(input, "source.dump"), "--stage-runtime", "--source-checkpoint", fenced,
          "--stage-receipt", File.join(reply, "receipt.json"))
        wait.call until File.file?(proof)
      end
    end
    step = "enable"
    restore.call("--enable-handoff", proof)
    publish(enabled) { |path| File.write(path, "") }
  rescue StandardError => error
    # Closing is the app's own stop, not a failed step.
    publish(File.join(reply, "failed")) { |path| File.write(path, "#{step}\n") } unless error.is_a?(NativeWorkspace::Closing)
    raise
  end

  def publish(path)
    partial = "#{path}.partial"
    File.unlink(partial) if File.exist?(partial)
    File.open(partial, File::WRONLY | File::CREAT | File::EXCL, 0o600, &:close)
    yield partial
    File.open(partial) { |file| file.fsync }
    File.rename(partial, path)
    File.open(File.dirname(path)) { |dir| dir.fsync }
  ensure
    File.unlink(partial) if partial && File.exist?(partial)
  end

  def credentials(folder)
    path = File.join(folder, "database-secrets.json")
    if File.symlink?(path) || File.exist?(path)
      stat = File.lstat(path)
      raise SecurityError, "unsafe credential file" unless stat.file? && stat.uid == Process.uid && stat.mode & 0o777 == 0o600
      values = JSON.parse(File.read(path))
      raise SecurityError, "invalid credentials" unless %w[owner role secret].all? { |k| /\A[0-9a-f]{64,128}\z/.match?(values[k]) }
      return values
    end
    values = { "owner" => SecureRandom.hex(32), "role" => SecureRandom.hex(32), "secret" => SecureRandom.hex(64) }
    temp = "#{path}.#{SecureRandom.hex(8)}"
    File.open(temp, "wx", 0o600) { |f| f.write(JSON.generate(values)); f.fsync }
    File.link(temp, path)
    values
  ensure
    File.unlink(temp) if temp && File.exist?(temp)
  end
end

class NativeWorkspace
  class Closing < StandardError; end

  def initialize(args)
    @state, permit, low, high, @control, mode = args
    @root = File.realpath(__dir__)
    @api = File.join(@root, "api")
    @ruby = File.join(@root, "ruby/bin/ruby")
    @pg = File.join(@root, "postgres/bin")
    # The app passes paths inside its own support folder, which only this
    # user may write. Its release record is the native build's own: the
    # Docker beta's API reads server/release-status in the same folder.
    @support = File.dirname(@state.to_s)
    @permit = permit
    raise "unexpected workspace" unless @support.start_with?("/") && File.basename(@state) == "native" &&
      File.directory?(@support) && File.stat(@support).owned? && File.stat(@support).mode & 0o022 == 0 &&
      permit == File.join(@support, "native-release-status") && File.dirname(@control) == @support &&
      /\Aboot-[a-f0-9-]+\z/i.match?(File.basename(@control)) && %w[seed reopen].include?(mode)
    raise "unexpected workspace ports" unless [low, high] == %w[47130 47139]
    @range = Integer(low)..Integer(high)
    @owner = Process.ppid
    @data = File.join(@state, "postgres")
    @services = []
  end

  def alive!
    raise Closing if @stopping || Process.ppid != @owner || File.exist?(File.join(@control, "finish"))
    @services.each { |pid| raise "workspace service stopped" if Process.waitpid(pid, Process::WNOHANG) }
  end

  def run
    File.umask(0o077)
    Process.setpgrp
    Signal.trap("TERM") { @stopping = true }
    Signal.trap("INT") { @stopping = true }
    FileUtils.mkdir_p(@state, mode: 0o700)
    raise "unsafe state" unless File.realpath(@state) == File.realpath(@support) + "/native"
    @lock = File.open(File.join(@state, "runtime.lock"), "a+", 0o600)
    raise "workspace already in use" unless @lock.flock(File::LOCK_EX | File::LOCK_NB)
    # Watch the supervisor pipe separately. If its process dies, its service
    # group must release the database, API port and worker leases.
    reader, @writer = IO.pipe
    group = Process.pid
    @watcher = fork do
      @writer.close
      Process.setsid
      # The writer sends one byte after orderly shutdown. EOF signals a crash.
      if reader.read(1).nil?
        Process.kill("TERM", -group) rescue Errno::ESRCH
      end
      exit! 0
    end
    reader.close
    @listener = NativeRuntime.listen(@range)
    @port = @listener.local_address.ip_port
    @sock = Dir.mktmpdir("leverage-native-", "/tmp")
    FileUtils.mkdir_p(File.join(@support, "logs"), mode: 0o700)
    @log = File.open(File.join(@support, "logs/native-workspace.log"), "a", 0o600)
    native_config = File.join(@api, "config/native-release")
    uuid = File.read(File.join(native_config, "leverage-release-build")).strip
    marker = File.join(@support, "native-build")
    NativeRuntime.verify_build_marker!(marker, uuid, initialized: File.exist?(@data))
    raise "hosted identity required" unless File.read(File.join(native_config, "leverage-owner-auth")).strip == "hosted"
    if File.exist?(@data) && !File.file?(File.join(@state, "database-secrets.json"))
      raise "workspace database credentials missing"
    end
    @secrets = NativeRuntime.credentials(@state)
    @base = {
      "PATH" => "#{File.dirname(@ruby)}:#{@pg}:/usr/bin:/bin", "LANG" => "en_US.UTF-8", "TZ" => "UTC",
      "HOME" => Etc.getpwuid.dir, "TMPDIR" => @sock, "PGOPTIONS" => "-c timezone=UTC",
      "RAILS_ENV" => "production", "RACK_ENV" => "production", "BUNDLE_GEMFILE" => File.join(@api, "Gemfile"),
      "BUNDLE_PATH" => File.join(@root, "gems"), "BUNDLE_APP_CONFIG" => File.join(@state, "bundler"),
      "BUNDLE_USER_HOME" => File.join(@state, "bundler"), "BUNDLE_DISABLE_SHARED_GEMS" => "true", "BUNDLE_FROZEN" => "true", "BUNDLE_WITHOUT" => "development:test",
      "BOOTSNAP_CACHE_DIR" => File.join(@state, "cache"), "SECRET_KEY_BASE" => @secrets["secret"],
      "BACKUP_DIR" => File.join(@support, "backups"), "RAILS_MAX_THREADS" => "64", "DB_POOL" => "32",
      "LEVERAGE_RELEASE_RECORD" => File.join(@permit, "status.json")
    }
    @base["LEVERAGE_HOSTING_KEYS"] = File.read(File.join(native_config, "receipt-keys.json"))
    FileUtils.mkdir_p(@base.fetch("BACKUP_DIR"), mode: 0o700)
    @owner_env = @base.merge("DATABASE_URL" => url("leverage", @secrets["owner"]), "LEVERAGE_API_DB_PASSWORD" => @secrets["role"])
    @role_env = @base.merge("DATABASE_URL" => url("leverage_api", @secrets["role"]))
    # The package's immutable hosted-mode and build marker must validate the
    # Mac's existing release record before initialization or schema writes.
    rails(@owner_env, "runner", "Leverage::ReleasePermit.check!")
    NativeRuntime.record_build!(marker, uuid) unless File.exist?(marker)
    provision
    server = start(@base.slice("LANG", "TZ"), [File.join(@pg, "postgres"), "-D", @data, "-h", "", "-k", @sock, "-p", "5432"])
    @services << server
    wait_until { File.socket?(File.join(@sock, ".s.PGSQL.5432")) && system(File.join(@pg, "pg_isready"), "-q", "-h", @sock, "-p", "5432", out: File::NULL, err: File::NULL) }
    NativeRuntime.import_beta(File.join(@support, "runtime-import"), wait: -> { sleep 0.3; alive! }, clear: -> { clear_unused_database },
      restore: ->(*args, out: @log) { once(@owner_env, [@ruby, File.join(@api, "bin/restore"), *args], out: out, seconds: 6 * 3600) })
    rails(@owner_env, "runner", "Leverage::Backup.prepare_public_upgrade!(folder: ENV.fetch('BACKUP_DIR')); Leverage::Backup.require_public_schema!")
    rails(@owner_env, "db:prepare", "leverage:install_shipped_rules", "leverage:install_imaginarium_project", "leverage:install_default_views")
    mark_populated if populated?
    serve_api
    @services << start(@role_env, [@ruby, File.join(@api, "bin/sweep")])
    @services << start(@owner_env.reject { |k, _| k == "LEVERAGE_API_DB_PASSWORD" }, [@ruby, File.join(@api, "bin/backup")])
    alive!
    # Only the signed child holding the workspace lock advances the build,
    # after checking its permit, verifying the upgrade backup and starting.
    NativeRuntime.record_build!(marker, uuid) unless File.read(marker) == uuid
    output = File.join(@control, "endpoint")
    File.write(output + ".tmp", "http://127.0.0.1:#{@port}")
    File.rename(output + ".tmp", output)
    loop { sleep 0.3; alive! }
  ensure
    stop
  end

  # Puma adopts the listener reserved in run, as file descriptor 3. An
  # ordinary open/close probe could publish a different process that
  # claimed the port before startup. Returns once /v1/health answers.
  def serve_api
    endpoint = "tcp://127.0.0.1:#{@port}"
    env = @role_env.merge("PUMA_INHERIT_0" => "3:#{endpoint}", "PIDFILE" => File.join(@sock, "api.pid"))
    @services << start(env, [@ruby, "-rbundler/setup", "-e", "load Gem.bin_path('puma', 'puma')", "--",
      "--no-config", "--bind", endpoint, "--threads", "64:64", File.join(@api, "config.ru")], { 3 => @listener })
    @listener.close
    wait_until do
      http = Net::HTTP.new("127.0.0.1", @port, nil)
      http.open_timeout = 1
      http.read_timeout = 2
      response = http.get("/v1/health")
      response.code == "200" && JSON.parse(response.body)["status"] == "ok"
    rescue IOError, SystemCallError, Net::ReadTimeout, JSON::ParserError
      false
    end
  end

  def url(role, password)
    "postgresql://#{role}:#{password}@localhost/leverage_production?" + URI.encode_www_form(host: @sock, port: 5432)
  end

  # A connectable leverage_production with no workspace and no events was
  # only prepared, never used. A held (unconnectable) one is a staged import
  # that bin/restore resumes.
  def clear_unused_database
    return true unless query("postgres", "SELECT datallowconn FROM pg_database WHERE datname = 'leverage_production'") == "t"
    if populated?
      mark_populated
      return false
    end

    query("postgres", "DROP DATABASE leverage_production")
    true
  end

  # The app offers to move the Docker beta only while this marker is absent.
  def mark_populated
    marker = File.join(@state, "populated")
    NativeRuntime.publish(marker) { |path| File.write(path, "") } unless File.file?(marker)
  end

  def populated?
    return false unless query("postgres", "SELECT 1 FROM pg_database WHERE datname = 'leverage_production' AND datallowconn") == "1"

    tables = query("leverage_production", "SELECT string_agg(relname, ' ') FROM pg_class " \
      "WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p') AND relname IN ('workspaces', 'events')").split
    tables.any? { |table| query("leverage_production", "SELECT EXISTS (SELECT 1 FROM public.#{table})") == "t" }
  end

  # The password goes in psql's environment, as Rails gets DATABASE_URL:
  # another user of the Mac can list a command's arguments.
  def query(database, sql)
    output = File.join(@sock, "query-#{SecureRandom.hex(8)}")
    once(@base.slice("LANG", "TZ").merge("PGPASSWORD" => @secrets.fetch("owner")), [File.join(@pg, "psql"), "-X", "-A", "-t", "-q",
      "-v", "ON_ERROR_STOP=1", "-h", @sock, "-p", "5432", "-U", "leverage", "-d", database, "-c", sql], out: output)
    File.read(output).strip
  ensure
    File.unlink(output) if output && File.exist?(output)
  end

  def provision
    return if File.file?(File.join(@data, "PG_VERSION"))
    raise "incomplete database" if File.exist?(@data)
    Dir.mktmpdir("init-", @state) do |temp|
      pass = File.join(temp, "password")
      File.write(pass, @secrets.fetch("owner"), perm: 0o600)
      fresh = File.join(temp, "cluster")
      once(@base.slice("LANG", "TZ"), [File.join(@pg, "initdb"), "-D", fresh, "-U", "leverage",
        "--encoding=UTF8", "--locale=C", "--auth=scram-sha-256", "--pwfile", pass])
      File.rename(fresh, @data)
    end
  end

  def rails(env, *args)
    once(env, [@ruby, File.join(@api, "bin/rails"), *args])
  end

  def start(env, command, inherited = {}, out: @log)
    alive!
    Process.spawn(env, *command, { chdir: @api, unsetenv_others: true, close_others: true,
      in: File::NULL, out: out, err: @log }.merge(inherited))
  end

  def once(env, command, out: @log, seconds: 180)
    @transient = start(env, command, out: out.is_a?(String) ? [ out, "w", 0o600 ] : out)
    wait_until(seconds) do
      _, status = Process.waitpid2(@transient, Process::WNOHANG)
      if status
        @transient = nil
        raise "workspace setup failed" unless status.success?
      end
      !status.nil?
    end
  end

  def wait_until(seconds = 90)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    loop do
      alive!
      return if yield
      raise "workspace setup timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.2
    end
  end

  def halt(pid, signal)
    return if Process.waitpid(pid, Process::WNOHANG)
    Process.kill(signal, pid)
    120.times do
      return if Process.waitpid(pid, Process::WNOHANG)
      sleep 0.1
    end
    Process.kill("KILL", pid)
    Process.waitpid(pid)
  rescue Errno::ECHILD, Errno::ESRCH
    nil
  end

  def stop
    halt(@transient, "TERM") if @transient
    @services&.reverse_each { |pid| halt(pid, pid == @services.first ? "INT" : "TERM") }
    @listener&.close unless @listener&.closed?
    FileUtils.remove_entry_secure(@sock) if @sock && File.directory?(@sock)
    # Normal teardown has reaped every child; let the guardian exit without
    # signaling the already empty service group.
    if @watcher
      @writer.write("q") rescue nil
      @writer.close
      Process.waitpid(@watcher) rescue nil
    end
    @writer&.close unless @writer&.closed?
    @lock&.close
    @log&.close
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    NativeWorkspace.new(ARGV).run
  rescue NativeWorkspace::Closing
    exit 0
  rescue StandardError, SecurityError => error
    # Log only the failure class and fixed diagnostic wording. DB credentials
    # are passed to Rails in its environment and never in a command line.
    warn "Native workspace stopped (#{error.class})"
    exit 1
  end
end
