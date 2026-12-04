# Runs two operations of the hosting service on one World so that the
# first is paused before each of its calls to the records or the database
# in turn, the second runs to completion meanwhile, and then the first
# resumes and finishes (hosting-api.md, "The app's database").
#
# Each operation runs as an actor: a deploy worker of a grant, a Waive's
# removal of a grant's deploy, or a removal of the whole app. Every
# statement the database runs is attributed to its actor, and three
# invariants are checked as the statements run, from what the database
# and the records hold at that moment, whatever the code under test keeps:
#
#   live:     no statement drops the app's database, or gives its login
#             a password the live version does not hold, while the app is
#             live on a deploy whose manifest uses the database;
#   done:     no deploy worker of a grant makes the login, or publishes a
#             database under the app's name, after a Waive of that grant
#             recorded its removal done;
#   sealed:   every database is made allowing no connection, under a name
#             that is not the app's, and is the administrator's and
#             closed for as long as it has that name (a stale CREATE
#             DATABASE makes nothing anyone can reach, and nothing the
#             app's login has an owner's rights over);
#   landed:   no deploy worker's CREATE DATABASE runs after a Waive of its
#             grant recorded its removal done, or after its app was
#             recorded removed, unless the worker was paused for longer
#             than Lambda lets it live (Deployer::WORKER_SECONDS);
#   creator:  a Waive of a grant drops only a database, or a login, a
#             deploy worker of that grant made, or one of a grant whose
#             own Waive is done, unless it is removing the whole app;
#   been live: after any switch of an app, no Waive drops its database or
#             its login, and the app is marked removing only when its
#             removal was asked for (removal_asked) or when only one
#             grant's deploy has ever switched and that grant is waived:
#             what a live deploy's users may have stored is the app's
#             (ADR 0035, item 5);
#   crash:    no actor raises anything but RemovalUnfinished, the one
#             failure a removal leaves for its next run (finding 8 of the
#             review of #299: a teardown that always raised passed);
#   finished: once every lease has passed and each unfinished removal has
#             been run again, as Lambda's retry and the hourly sweep do,
#             every removal is done and every deploy has ended
#             (finish_and_check);
#   reaped:   after the minute guard has run, with no further deploy, no
#             database a stopped making or drop left is on the cluster;
#   capped:   after the guard, no database over the size cap lets its
#             login connect or leaves it a session;
#   serves:   at the end, every version that serves or would be put back
#             (the live one, the one a Waive of the live deploy restores,
#             the one a pending repair restores) opens the database with
#             the password it holds, judged as a new connection would be.
#
# Besides pausing, an operation can be stopped at each of its calls in
# turn (crash): before the call, as a process Lambda ended, or just after
# it with its answer lost.
#
# The pause is taken before the call, so the paused worker resumes
# straight into it: a check read before the pause and the statement it
# guards after it.
class Interleaving
  Actor = Struct.new(:kind, :grant_id) do
    def to_s
      "#{kind} #{grant_id}"
    end
  end

  KV_CALLS = %i[get put write_all update update_checked delete query scan get_all count].freeze
  FENCED = /\ADO \$fence\$ .*? END IF; (.*); END \$fence\$\z/m
  LOGIN = /app_[a-z0-9]+/

  attr_reader :violations, :calls, :labels

  def initialize(world)
    @world = world
    @violations = []
    @done = {}
    @made_by = {}
    @login_made_by = {}
    @verifiers = {}
    @calls = 0
    @labels = []
    @depth = 0
    @fiber = nil
    @pause_at = nil
    @pause_seconds = 0
    @crash_at = nil
    @crash_after = false
    @removed = {}
    @been_live = {}
    @live_grants = Hash.new { |grants, app_id| grants[app_id] = [] }
    @removal_asked = {}
    install
  end

  # The actor of the running fiber (fiber-local).
  def self.actor
    Thread.current[:interleaving_actor]
  end

  def as(actor)
    previous = Thread.current[:interleaving_actor]
    Thread.current[:interleaving_actor] = actor
    yield
  ensure
    Thread.current[:interleaving_actor] = previous
  end

  # Runs first in a fiber of its own as first_actor, paused before its
  # pause_at-th call; then pause_seconds pass, second runs to completion,
  # and first resumes. Returns false when first finished before that call
  # (every pause point has been tried). An exception of either is
  # recorded (outcome): only RemovalUnfinished is a failure left for
  # Lambda's retry; anything else is the crash violation.
  def run(first_actor, first, pause_at:, pause_seconds:, &second)
    @pause_at = pause_at
    @pause_seconds = pause_seconds
    @fiber = Fiber.new do
      as(first_actor) { outcome(&first) }
      :finished
    end
    return false if @fiber.resume == :finished
    @world.time += pause_seconds
    outcome(&second)
    nil while @fiber.alive? && @fiber.resume != :finished
    true
  ensure
    @fiber = nil
  end

  # A process Lambda ended: nothing rescues it.
  Died = Class.new(Exception) # rubocop:disable Lint/InheritException
  # A call that was carried out and whose answer never came.
  LostAnswer = Class.new(StandardError)

  # Runs operation as actor and stops it at its crash_at-th call: before
  # the call (the process died), or with after, once the call was carried
  # out, by raising LostAnswer from it (a write whose answer was lost;
  # the operation goes on as its own handling of that decides). Returns
  # false when the operation ended before that call.
  def crash(actor, operation, crash_at:, after: false)
    @crash_at = crash_at
    @crash_after = after
    @fiber = Fiber.new do
      as(actor) do
        operation.call
      rescue Died, StandardError
        # The invocation failed, as one stopped there may: what matters is
        # what its retry and everything after it leave.
        nil
      end
      :finished
    end
    @fiber.resume
    @calls >= crash_at
  ensure
    @fiber = nil
    @crash_at = nil
  end

  def crashed_at
    @labels[@calls - 1]
  end

  # The removals' retries (Lambda's, then the hourly sweep's): once every
  # lease and hold has passed, each removal still running is run again,
  # a few times; then every removal must be done and every deploy ended.
  RETRIES = 3

  def finish_and_check
    RETRIES.times do
      @world.time += 1000
      running = @world.store.all_apps.select { |app| app["state"] == "removing" }
      grants = @world.kv.scan(:records).select { |item| item["sk"] == "GRANT" && item["removal"] == "running" }
      break if running.empty? && grants.empty?
      running.each { |app| as(Actor.new(:removal, nil)) { outcome { Hosting::TeardownWorker.run(@world.deps, { "remove_app" => app["app_id"] }) } } }
      grants.each do |grant|
        as(Actor.new(:waive, grant["grant_id"])) do
          outcome { Hosting::TeardownWorker.run(@world.deps, { "remove_deploy" => grant["grant_id"] }) }
        end
      end
    end
    as(Actor.new(:guard, nil)) do
      @world.metrics.database_state = :awake
      outcome { Hosting::Jobs.new(@world.deps).database_guard }
    end
    @world.kv.scan(:records).each do |item|
      violation("finished", "the removal of grant #{item["grant_id"]} is #{item["removal"]}") if item["sk"] == "GRANT" && item["removal"] && item["removal"] != "done"
      violation("finished", "app #{item["app_id"]} is still removing") if item["sk"] == "APP" && item["state"] == "removing"
      if item["sk"] == "DEPLOY" && Hosting::Store::UNFINISHED.include?(item["state"])
        violation("finished", "deploy #{item["deploy_id"]} is #{item["state"]}")
      end
    end
    check_final
  end

  # Records that a deploy worker of actor made the login and its database
  # before this helper watched (a test's earlier history).
  def made(login, actor)
    @made_by[login] = actor
    @login_made_by[login] = actor
  end

  # The owner or an admin asked for the removal of the whole app.
  def removal_asked(app_id)
    @removal_asked[app_id] = true
  end

  def paused_at
    @labels[@pause_at - 1]
  end

  # Runs the teardown worker's queued jobs, each as its own actor.
  def run_teardown_jobs
    functions = @world.functions
    while (job = functions.async.find { |name, _| name == "leverage-hosting-teardown" })
      functions.async.delete(job)
      event = job[1]
      actor = event["remove_deploy"] ? Actor.new(:waive, event["remove_deploy"]) : Actor.new(:removal, nil)
      as(actor) { outcome { Hosting::TeardownWorker.run(@world.deps, event) } }
    end
  end

  # What must hold once everything has finished and the guard has run.
  def check_final
    database = @world.database
    left = database.databases.keys.grep(/\A(making|dropping)_/)
    violation("reaped", "#{left.join(", ")} is still on the cluster") unless left.empty?
    @world.store.all_apps.each do |app|
      login = Hosting::AppDatabase.login(app["app_id"])
      if database.databases.key?(login) && database.sizes.fetch(login, 0) > Hosting::AppDatabase::SIZE_LIMIT &&
         database.roles.dig(login, :limit) != 0
        violation("capped", "the database of #{app["app_id"]} is over the cap and its login may connect")
      end
      if database.sizes.fetch(login, 0) > Hosting::AppDatabase::SIZE_LIMIT && database.open_sessions[login].positive?
        violation("capped", "the database of #{app["app_id"]} is over the cap and a session of its login goes on")
      end
      serving(app).each do |version, role|
        url = @world.functions.environment(Hosting::Deployer.function_name(app["app_id"]), qualifier: version)&.fetch("DATABASE_URL", nil)
        next unless url
        violation("serves", "the #{role} version #{version} does not open its database") unless opens_but_for_the_cap?(url)
      end
    end
  end

  # The versions that serve or would be put back, each with what it is.
  def serving(app)
    return {} if %w[removing removed].include?(app["state"])
    found = {}
    found[app["live_version"]] = "live" if app["live_version"]
    from = app["live_deploy_id"] || app[Hosting::Store::WITHDRAWN_BY]
    deploy = from && @world.store.deploy(from)
    if deploy && deploy["previous_version"] && !deploy["previous_retired"]
      found[deploy["previous_version"]] ||= app["live_deploy_id"] ? "restorable" : "pending restore"
    end
    found
  end

  # As a new connection would be judged, but for a login closed at the
  # size cap, which is refused whatever its password.
  def opens_but_for_the_cap?(url)
    database = @world.database
    uri = URI.parse(url)
    role = database.roles[uri.user] or return false
    was = role[:limit]
    role[:limit] = -1
    database.opens?(url)
  ensure
    role[:limit] = was if role
  end

  # Runs an actor's operation. A removal left unfinished (another
  # holds the lease, or a worker may still be writing) is the failure
  # Lambda retries; any other exception is a crash.
  def outcome
    yield
  rescue Hosting::RemovalUnfinished
    nil
  rescue StandardError => e
    violation("crash", "#{Interleaving.actor} raised #{e.class}: #{e.message[0, 120]}")
  end

  private

  def install
    kv = @world.kv
    helper = self
    KV_CALLS.each do |name|
      original = kv.method(name)
      kv.define_singleton_method(name) do |*args, **options, &block|
        helper.send(:around, helper.send(:kv_label, name, args)) do
          result = original.call(*args, **options, &block)
          helper.send(:observe_write, name, args, options)
          result
        end
      end
    end
    database = @world.database
    execute = database.method(:execute)
    database.define_singleton_method(:execute) do |sql, **options|
      helper.send(:around, "sql #{sql[0, 60]}") do
        helper.send(:observe_sql, sql) { execute.call(sql, **options) }
      end
    end
  end

  def kv_label(name, args)
    key = args[1]
    "kv.#{name} #{args.first} #{key.is_a?(Hash) ? key.values.join("/") : ""}".strip
  end

  # The pause comes before the outermost call only: a transaction of the
  # fake that calls its own update is never split.
  def around(label)
    lost = false
    if @depth.zero? && @fiber && Fiber.current == @fiber
      @calls += 1
      @labels << label
      Fiber.yield(:paused) if @calls == @pause_at
      if @calls == @crash_at
        raise Died, "made-up end of the process" unless @crash_after
        lost = true
      end
    end
    @depth += 1
    result = begin
      yield
    ensure
      @depth -= 1
    end
    raise LostAnswer, "made-up lost answer" if lost
    result
  end

  def observe_write(name, args, options)
    return unless @depth == 1
    writes = name == :write_all ? args.first : [{ key: args[1], set: options[:set] || {} }]
    writes.each do |write|
      key = write[:key] || write[:item]
      next unless key.is_a?(Hash)
      set = write.fetch(:set, {}) || {}
      @done[key["pk"].delete_prefix("GRANT#")] = true if key["sk"] == "GRANT" && set["removal"] == "done"
      @removed[key["pk"].delete_prefix("APP#")] = true if key["sk"] == "APP" && set["state"] == "removed"
      next unless key["sk"] == "APP"
      app_id = key["pk"].delete_prefix("APP#")
      @been_live[app_id] = true if set["state"] == "live"
      if name == :write_all && set["state"] == "live" && (switched = args.first.find { |other| other[:set] && other[:set]["switched"] })
        deploy = @world.kv.get(:records, switched[:key])
        @live_grants[app_id] |= [deploy["grant_id"]] if deploy
      end
      if set["state"] == "removing" && @been_live[app_id] && !removal_allowed?(app_id)
        violation("been live", "#{Interleaving.actor || "a call"} marks an app that has been live removing")
      end
    end
  end

  def observe_sql(sql)
    statement = sql[FENCED, 1] || sql
    login = statement[LOGIN]
    database = @world.database
    existed = login && database.databases.key?(login)
    before = login && check_before(statement, login, existed)
    result = yield
    after(statement, login, before) if login
    result
  end

  # Judged before the statement runs, from the records as they are then;
  # recorded only once it has succeeded.
  def check_before(statement, login, existed)
    actor = Interleaving.actor
    app = app_of(login)
    app_id = login.delete_prefix("app_")
    whole_app = app && app["state"] == "removing"
    waive_of_live = actor&.kind == :waive && @been_live[app_id] && !removal_allowed?(app_id)
    found = []
    drops = (statement.match?(/\ADROP DATABASE IF EXISTS #{login}\b/) && existed) ||
            statement.match?(/\AALTER DATABASE #{login} RENAME\b/)
    if drops
      found << ["live", "#{actor} drops the database of an app live on it"] if app && app["state"] == "live" && live_uses_database?(app)
      if actor&.kind == :waive && !whole_app && !own_or_waived?(@made_by[login], actor)
        found << ["creator", "#{actor} drops a database made by #{@made_by[login] || "no deploy worker seen"}"]
      end
      found << ["been live", "#{actor} drops the database of an app that has been live"] if waive_of_live
    end
    if (verifier = statement[/PASSWORD '([^']+)'/, 1]) && app && app["state"] == "live" && live_uses_database?(app)
      password = live_password(app)
      found << ["live", "#{actor} changes the password of the live app's login"] unless password && opens_with?(verifier, password)
    end
    made = statement.match(/\A(?:CREATE (ROLE|DATABASE) #{login}\b|ALTER DATABASE \w+ RENAME TO #{login}\b)/)
    if made && actor&.kind == :deploy && @done[actor.grant_id]
      found << ["done", "#{actor} makes the #{made[1]&.downcase || "database"} after its Waive was done"]
    end
    if statement.start_with?("CREATE DATABASE")
      unless statement.match?(/\ACREATE DATABASE (?!#{login}\b)\w+ ALLOW_CONNECTIONS false\z/)
        found << ["sealed", "#{actor} makes a database that is not sealed under a name of its own"]
      end
      ended = (actor&.kind == :deploy && @done[actor.grant_id]) || @removed[login.delete_prefix("app_")]
      if ended && @pause_seconds <= Hosting::Deployer::WORKER_SECONDS
        found << ["landed", "#{actor} makes a database after its removal was done"]
      end
    end
    if statement.match?(/\ADROP ROLE IF EXISTS #{login}\b/) && @world.database.roles.key?(login) && actor&.kind == :waive
      unless whole_app || own_or_waived?(@login_made_by[login], actor)
        found << ["creator", "#{actor} drops a login made by #{@login_made_by[login] || "no deploy worker seen"}"]
      end
      found << ["been live", "#{actor} drops the login of an app that has been live"] if waive_of_live
    end
    found
  end

  # Whether a Waive (actor) may drop what maker made: its own grant's,
  # or a grant's whose own Waive is done.
  def own_or_waived?(maker, actor)
    !maker.nil? && (maker.grant_id == actor.grant_id || @done[maker.grant_id] == true)
  end

  # Whether an app that has been live may be removed whole: its removal
  # was asked for, or the one grant whose deploy ever switched is waived
  # (revoked), as the harness saw the switches, whatever the app records.
  def removal_allowed?(app_id)
    return true if @removal_asked[app_id]
    grants = @live_grants[app_id]
    grants.length == 1 && @world.store.grant(grants.first)&.fetch("revoked", nil) == true
  end

  def after(statement, login, found)
    found.each { |invariant, message| violation(invariant, message) }
    actor = Interleaving.actor
    @world.database.databases.each do |name, owner|
      next unless name.start_with?("making_")
      violation("sealed", "#{name} is #{owner}'s") unless owner == Fakes::Database::ADMIN
      violation("sealed", "#{name} allows connections") if @world.database.connectable?(name)
    end
    published = statement.match?(/\A(CREATE DATABASE #{login}\b|ALTER DATABASE \w+ RENAME TO #{login}\b)/)
    @made_by[login] = actor if published && actor&.kind == :deploy
    @login_made_by[login] = actor if statement.match?(/\ACREATE ROLE #{login}\b/) && actor&.kind == :deploy
    @login_made_by.delete(login) if statement.match?(/\ADROP ROLE IF EXISTS #{login}\b/)
    @made_by.delete(login) if statement.match?(/\A(DROP DATABASE IF EXISTS #{login}\b|ALTER DATABASE #{login} RENAME)/)
    verifier = statement[/PASSWORD '([^']+)'/, 1]
    @verifiers[login] = verifier if verifier
    @verifiers.delete(login) if statement.match?(/\ADROP ROLE IF EXISTS #{login}\b/)
  end

  def violation(invariant, message)
    @violations << "#{invariant}: #{message}"
  end

  def app_of(login)
    @world.store.app(login.delete_prefix("app_"))
  end

  def live_uses_database?(app)
    app.dig("manifest", "database") == true
  end

  def live_password(app)
    function = @world.functions.functions[Hosting::Deployer.function_name(app["app_id"])]
    url = function && function.dig(:versions, app["live_version"], :environment, "DATABASE_URL")
    url && URI.parse(url).password
  end

  def opens_with?(verifier, password)
    salt, stored = verifier.match(%r{\ASCRAM-SHA-256\$4096:([A-Za-z0-9+/=]+)\$([A-Za-z0-9+/=]+):}).captures
    Hosting::Scram.keys(password, salt.unpack1("m0"))[:stored_key] == stored.unpack1("m0")
  end
end
