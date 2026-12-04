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
#             that is not the app's (a stale CREATE DATABASE makes nothing
#             anyone can reach);
#   creator:  a Waive of a grant drops only a database, or a login, a
#             deploy worker of that grant made, so at most one grant, its
#             maker, is ever treated as the owner of each;
#   crash:    no actor raises anything but RemovalUnfinished, the one
#             failure a removal leaves for its next run (finding 8 of the
#             review of #299: a teardown that always raised passed);
#   finished: once every lease has passed and each unfinished removal has
#             been run again, as Lambda's retry and the hourly sweep do,
#             every removal is done and every deploy has ended
#             (finish_and_check).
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

  # What must hold once both have finished: the live app's database and
  # login are there and its live version's password opens it.
  def check_final
    app = @world.store.all_apps.first or return
    return unless app["state"] == "live" && live_uses_database?(app)
    login = Hosting::AppDatabase.login(app["app_id"])
    database = @world.database
    violation("live", "the live app's database is gone") unless database.databases.key?(login)
    violation("live", "the live app's login is gone") unless database.roles.key?(login)
    password = live_password(app)
    violation("live", "the live version's password does not open the login") unless password && opens?(login, password)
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
    database.define_singleton_method(:execute) do |sql|
      helper.send(:around, "sql #{sql[0, 60]}") do
        helper.send(:observe_sql, sql) { execute.call(sql) }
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
    if @depth.zero? && @fiber && Fiber.current == @fiber
      @calls += 1
      @labels << label
      Fiber.yield(:paused) if @calls == @pause_at
    end
    @depth += 1
    begin
      yield
    ensure
      @depth -= 1
    end
  end

  def observe_write(name, args, options)
    return unless @depth == 1
    writes = name == :write_all ? args.first : [{ key: args[1], set: options[:set] || {} }]
    writes.each do |write|
      key = write[:key] || write[:item]
      next unless key.is_a?(Hash) && key["sk"] == "GRANT" && write.fetch(:set, {})["removal"] == "done"
      @done[key["pk"].delete_prefix("GRANT#")] = true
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
    found = []
    drops = (statement.match?(/\ADROP DATABASE IF EXISTS #{login}\b/) && existed) ||
            statement.match?(/\AALTER DATABASE #{login} RENAME\b/)
    if drops
      found << ["live", "#{actor} drops the database of an app live on it"] if app && app["state"] == "live" && live_uses_database?(app)
      if actor&.kind == :waive && @made_by[login]&.grant_id != actor.grant_id
        found << ["creator", "#{actor} drops a database made by #{@made_by[login] || "no deploy worker seen"}"]
      end
    end
    if (verifier = statement[/PASSWORD '([^']+)'/, 1]) && app && app["state"] == "live" && live_uses_database?(app)
      password = live_password(app)
      found << ["live", "#{actor} changes the password of the live app's login"] unless password && opens_with?(verifier, password)
    end
    made = statement.match(/\A(?:CREATE (ROLE|DATABASE) #{login}\b|ALTER DATABASE \w+ RENAME TO #{login}\z)/)
    if made && actor&.kind == :deploy && @done[actor.grant_id]
      found << ["done", "#{actor} makes the #{made[1]&.downcase || "database"} after its Waive was done"]
    end
    if statement.start_with?("CREATE DATABASE") && !statement.match?(/\ACREATE DATABASE (?!#{login}\b)\w+ OWNER \w+ ALLOW_CONNECTIONS false\z/)
      found << ["sealed", "#{actor} makes a database that is not sealed under a name of its own"]
    end
    if statement.match?(/\ADROP ROLE IF EXISTS #{login}\b/) && @world.database.roles.key?(login) &&
       actor&.kind == :waive && @login_made_by[login]&.grant_id != actor.grant_id
      found << ["creator", "#{actor} drops a login made by #{@login_made_by[login] || "no deploy worker seen"}"]
    end
    found
  end

  def after(statement, login, found)
    found.each { |invariant, message| violation(invariant, message) }
    actor = Interleaving.actor
    published = statement.match?(/\A(CREATE DATABASE #{login}\b|ALTER DATABASE \w+ RENAME TO #{login}\z)/)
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

  def opens?(login, password)
    verifier = @verifiers[login]
    verifier && opens_with?(verifier, password)
  end

  def opens_with?(verifier, password)
    salt, stored = verifier.match(%r{\ASCRAM-SHA-256\$4096:([A-Za-z0-9+/=]+)\$([A-Za-z0-9+/=]+):}).captures
    Hosting::Scram.keys(password, salt.unpack1("m0"))[:stored_key] == stored.unpack1("m0")
  end
end
