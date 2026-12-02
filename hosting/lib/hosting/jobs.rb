module Hosting
  # The scheduled jobs: the weekly warm invoke, the hourly figures, the
  # minute's database guard and the weekly visitor salt (ADR 0030, Waking
  # and warm invokes, Database and Figures; HA-12, HA-17, HA-20).
  class Jobs
    SALT_DAYS = 8
    FIGURE_DAYS = 2

    # The ISO week a visitor key's salt belongs to.
    def self.week(time)
      time.utc.strftime("%G-W%V")
    end

    def initialize(deps)
      @deps = deps
      @store = deps.store
    end

    # Every live app with a function, once a week, without waiting: the
    # event never reaches the database (HA-2), so the cluster stays paused.
    def warm
      apps = @store.all_apps.select { |app| app["state"] == "live" && app["stack"] == "web_app" && app["live_version"] }
      apps.each do |app|
        @deps.functions.invoke_async(Deployer.function_name(app["app_id"]), AppEvents::WARM, qualifier: app["live_version"])
      end
      apps.length
    end

    # A salt for this week and the next, each kept 8 days, so no visitor key
    # can be linked across weeks once its salt is gone (HA-20).
    def rotate_salt
      now = @deps.now
      [now, now + (7 * 86_400)].each do |time|
        @store.put_salt(self.class.week(time), [@deps.random.bytes(32)].pack("m0"), (time + (SALT_DAYS * 86_400)).to_i)
      end
    end

    # Ends app statements over 60 seconds, only while the cluster is awake.
    def database_guard
      return 0 unless awake?
      AppDatabase.new(@deps.database).end_long_statements!
    end

    # The hourly fold of the router's lines into each app's figures, with
    # image sizes from the registry, and database sizes only while the
    # cluster is already awake (HA-12, HA-20).
    def figures
      now = @deps.now
      day_rows = @deps.logs.query(now - (FIGURE_DAYS * 86_400), now,
                                  "filter ispresent(app) | stats sum(view) as views, sum(woke) as wakeups, " \
                                  "sum(error) as errors by app, datefloor(@timestamp, 1d) as day")
      day_rows.each do |row|
        @store.put_day(row["app"], row["day"].to_s[0, 10], { "views" => row["views"].to_i, "wake_ups" => row["wakeups"].to_i,
                                                             "server_errors" => row["errors"].to_i })
      end
      week_rows = @deps.logs.query(now - (7 * 86_400), now,
                                   "filter ispresent(app) | stats count_distinct(visitor) as visitors, " \
                                   "max(@timestamp) as last_visit by app")
      weekly = week_rows.to_h { |row| [row["app"], row] }
      sizes = awake? ? AppDatabase.new(@deps.database).sizes : nil

      @store.all_apps.each do |app|
        next unless %w[live reserved].include?(app["state"])
        app_id = app["app_id"]
        since = (now.utc.to_date - 6).iso8601
        last7 = @store.days(app_id).select { |item| item["day"] >= since }
        row = weekly[app_id] || {}
        set = {
          "figures" => {
            "as_of" => Time3339.format(now),
            "views_7d" => last7.sum { |item| item["views"].to_i },
            "wake_ups_7d" => last7.sum { |item| item["wake_ups"].to_i },
            "server_errors_7d" => last7.sum { |item| item["server_errors"].to_i },
            "visitors_7d" => row["visitors"].to_i,
            "last_visit_at" => row["last_visit"] ? Time3339.format(Time.parse("#{row["last_visit"]} UTC")) : app.dig("figures", "last_visit_at")
          }
        }
        image = app["live_digest"] && @deps.registry.image(app_id, app["live_digest"])
        set["image_size_bytes"] = image[:size_bytes] if image
        if sizes&.key?(app_id)
          set["database_size_bytes"] = sizes[app_id]
          set.merge!(database_limit(app, sizes[app_id]))
        end
        @store.update_app(app_id, set: set)
      end
    end

    private

    # Over 1 GB a login may not connect; under it again, it may (HA-12).
    def database_limit(app, bytes)
      full = bytes > AppDatabase::SIZE_LIMIT
      return {} if full == (app["database_full"] == true)
      AppDatabase.new(@deps.database).connection_limit!(app["app_id"], full ? 0 : AppDatabase::CONNECTION_LIMIT)
      { "database_full" => full }
    end

    def awake?
      capacity = @deps.metrics.database_capacity
      !capacity.nil? && capacity.positive?
    end
  end
end

require "date"
