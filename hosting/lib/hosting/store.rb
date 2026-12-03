module Hosting
  # The hosting service's records, the name table and the figures, in three
  # DynamoDB tables (ADR 0030, Hosting service). The key-value adapter
  # (lib/hosting/aws/dynamo.rb, or a fake) knows the tables; this class
  # knows the items.
  #
  # Conditions are a small language both adapters implement, every part
  # ANDed: absent: true (no item), exists: true, equals: {attr => value},
  # below: {attr => n} (attr missing or less than n), not_in: {attr =>
  # [values]} (attr missing or none of them).
  class Store
    KEYS = { names: %w[name], records: %w[pk sk], figures: %w[app_id day] }.freeze
    PLACE_HOLDING = %w[reserved live].freeze
    STOP = { "pk" => "STOP", "sk" => "STOP" }.freeze

    # edge: the key value store CloudFront's viewer function reads
    # (EdgeSites), or nil where a function never writes a name entry.
    def initialize(kv, edge: nil, log: ->(_line) {})
      @kv = kv
      @edge = edge
      @log = log
    end

    attr_reader :kv

    # --- Accounts ----------------------------------------------------------

    def account(account_id)
      { "account_id" => account_id, "state" => "active", "state_version" => 0, "places" => 0 }
        .merge(@kv.get(:records, account_key(account_id)) || {})
    end

    # HA-18: take a place under the limit, atomically, so two grants at once
    # cannot both pass it.
    def reserve_place(account_id, limit)
      # An account with no record yet passes `below`, so a limit of 0
      # (Hosted apps off, FR-196) is refused here.
      return false unless limit.positive?

      @kv.update(:records, account_key(account_id),
                 set: { "account_id" => account_id }, add: { "places" => 1 },
                 condition: { below: { "places" => limit }, not_in: { "state" => %w[disabled tearing_down torn_down] } })
      true
    rescue ConditionFailed
      false
    end

    def release_place(account_id)
      @kv.update(:records, account_key(account_id), add: { "places" => -1 }, condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    # Applies a state only if its version is newer (hosting-api.md, "Set an
    # account's state"). Returns the account as it now is.
    def set_account_state(account_id, state, version)
      @kv.update(:records, account_key(account_id),
                 set: { "account_id" => account_id, "state" => state, "state_version" => version },
                 condition: { below: { "state_version" => version }, not_in: { "state" => %w[tearing_down torn_down] } })
    rescue ConditionFailed
      account(account_id)
    end

    # An admin's Make private holds the whole account until Allow share
    # (AD-7): while it is set, no app of the account may be shared.
    def set_admin_hold(account_id, held)
      @kv.update(:records, account_key(account_id), set: { "account_id" => account_id, "admin_hold" => held })
    end

    # The condition, on the account record, that no admin hold is set.
    def unheld(account_id)
      [:records, account_key(account_id), { not_in: { "admin_hold" => [true] } }]
    end

    def admin_hold?(account_id)
      account(account_id)["admin_hold"] == true
    end

    # Each account's number of apps in the live state, from one batch read
    # of the account records: 0 for an account with no record. Accounts the
    # read left unread are left out.
    def live_counts(account_ids)
      items, unread = @kv.batch_get(:records, account_ids.map { |account_id| account_key(account_id) })
      found = items.to_h { |item| [item["pk"].delete_prefix("ACCOUNT#"), item["live_apps"].to_i] }
      skipped = unread.map { |key| key["pk"].delete_prefix("ACCOUNT#") }
      (account_ids - skipped).to_h { |account_id| [account_id, [found[account_id].to_i, 0].max] }
    end

    # The app's first switch to a live version counts it on its account's
    # live_apps; leaving live (removing) uncounts it. The app's own
    # counted_live flag moves in the same transaction, so a repeated step
    # moves the count once, and an app that is no longer live is never
    # counted. Returns whether the count moved.
    def count_live(app_id, account_id)
      move_live_count(app_id, account_id, 1, true, { equals: { "state" => "live" }, not_in: { "counted_live" => [true] } })
    end

    def uncount_live(app_id, account_id)
      move_live_count(app_id, account_id, -1, false, { equals: { "counted_live" => true } })
    end

    def mark_account(account_id, state)
      @kv.update(:records, account_key(account_id), set: { "account_id" => account_id, "state" => state })
    end

    # --- Apps --------------------------------------------------------------

    def app(app_id)
      @kv.get(:records, { "pk" => "APP##{app_id}", "sk" => "APP" })
    end

    def app_for_task(account_id, workspace_id, task_id)
      binding = @kv.get(:records, task_key(account_id, workspace_id, task_id))
      binding && app(binding["app_id"])
    end

    def apps_for_account(account_id)
      @kv.query(:records, index: "by-account", key: { "gsi1pk" => "ACCOUNT##{account_id}" })
         .select { |item| item["sk"] == "APP" }
    end

    def all_apps
      @kv.scan(:records).select { |item| item["sk"] == "APP" }
    end

    # Binds the task to the app, then writes the app. Returns false when
    # another call bound the task first.
    def create_app(app)
      @kv.put(:records, task_key(app["account_id"], app["workspace_id"], app["task_id"])
        .merge("app_id" => app["app_id"]), condition: { absent: true })
      @kv.put(:records, app.merge("pk" => "APP##{app["app_id"]}", "sk" => "APP",
                                  "gsi1pk" => "ACCOUNT##{app["account_id"]}", "gsi1sk" => "APP##{app["app_id"]}"))
      true
    rescue ConditionFailed
      false
    end

    def update_app(app_id, set: {}, remove: [], condition: nil)
      @kv.update(:records, { "pk" => "APP##{app_id}", "sk" => "APP" }, set: set, remove: remove, condition: condition)
    end

    # Writes the app only while its condition holds and its account is not
    # held by an admin, in one transaction. Returns the app as it now is.
    def update_app_unless_held(app, set:, condition:)
      @kv.update_checked(:records, { "pk" => "APP##{app["app_id"]}", "sk" => "APP" }, set: set, condition: condition,
                                                                                    checks: [unheld(app["account_id"])])
      app(app["app_id"])
    end

    # --- Names (HA-26) -----------------------------------------------------

    def claim_name(entry)
      @kv.put(:names, entry, condition: { absent: true })
      true
    rescue ConditionFailed
      false
    end

    def name(name)
      @kv.get(:names, { "name" => name })
    end

    # Every write of an entry syncs the edge from the entry as it was and
    # as written (EdgeSites). The write returns the entry as it was; the
    # entry as written is that with the write applied, as the table applies
    # it, so knowing both costs no read.
    def update_name(name, set: {}, add: {}, condition: nil)
      key = { "name" => name }
      old = @kv.update(:names, key, set: set, add: add, condition: condition, returning: :old)
      entry = Store.applied(old || key, set: set, add: add)
      EdgeSites.sync(@edge, old, entry, reread: -> { @kv.get(:names, key) },
                                        mark: ->(on) { mark_edge_stale(name, on) }, log: @log)
      entry
    end

    # An update's SET and ADD on an item, as DynamoDB applies them: ADD to
    # a missing number starts from 0.
    def self.applied(item, set:, add:)
      result = item.merge(set)
      add.each { |attr, n| result[attr] = (result[attr] || 0) + n }
      result
    end

    # Sets or clears EdgeSites::STALE, with no sync of its own.
    def mark_edge_stale(name, on)
      change = on ? { set: { EdgeSites::STALE => true } } : { remove: [EdgeSites::STALE] }
      @kv.update(:names, { "name" => name }, **change, condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    def names_for_account(account_id)
      @kv.query(:names, index: "by-account", key: { "account_id" => account_id })
    end

    # The hourly mend of the edge from the whole name table.
    def reconcile_edge
      @edge && EdgeSites.reconcile(@edge, @kv.scan(:names))
    end

    # --- The budget's stop (gate 1, HA-13) ---------------------------------

    # Written by the budget's stop and removed only by the owner (infra
    # README, Budget stop): while it is there the control API refuses new
    # apps and new deploys. Live apps keep serving.
    def stop_new_apps!
      @kv.put(:records, STOP.merge("stopped" => true))
    end

    def new_apps_stopped?
      !@kv.get(:records, STOP).nil?
    end

    # --- Grants and deploys ------------------------------------------------

    def put_grant(grant)
      @kv.put(:records, grant.merge("pk" => "GRANT##{grant["grant_id"]}", "sk" => "GRANT"))
    end

    def update_grant(grant_id, set:)
      @kv.update(:records, { "pk" => "GRANT##{grant_id}", "sk" => "GRANT" }, set: set, condition: { exists: true })
    end

    def grant(grant_id)
      @kv.get(:records, { "pk" => "GRANT##{grant_id}", "sk" => "GRANT" })
    end

    # One deploy per grant: the grant takes the deploy's ID only if it has
    # none. Returns the deploy the grant is bound to.
    def bind_deploy(grant_id, deploy)
      @kv.update(:records, { "pk" => "GRANT##{grant_id}", "sk" => "GRANT" },
                 set: { "deploy_id" => deploy["deploy_id"] }, condition: { exists: true, equals: { "deploy_id" => nil } })
      @kv.put(:records, deploy.merge("pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY"))
      deploy
    rescue ConditionFailed
      deploy(grant(grant_id)["deploy_id"])
    end

    def deploy(deploy_id)
      @kv.get(:records, { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" })
    end

    def update_deploy(deploy_id, set: {})
      @kv.update(:records, { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" }, set: set)
    end

    # --- Figures (HA-20) ---------------------------------------------------

    def put_day(app_id, day, counts)
      @kv.put(:figures, counts.merge("app_id" => app_id, "day" => day))
    end

    def days(app_id)
      @kv.query(:figures, index: nil, key: { "app_id" => app_id }).sort_by { |item| item["day"] }
    end

    def delete_figures(app_id)
      days(app_id).each { |item| @kv.delete(:figures, { "app_id" => app_id, "day" => item["day"] }) }
    end

    # --- The weekly visitor salt -------------------------------------------

    def salt(week)
      @kv.get(:records, { "pk" => "SALT", "sk" => week })
    end

    def put_salt(week, value, ttl)
      @kv.put(:records, { "pk" => "SALT", "sk" => week, "salt" => value, "ttl" => ttl }, condition: { absent: true })
    rescue ConditionFailed
      nil
    end

    private

    def account_key(account_id)
      { "pk" => "ACCOUNT##{account_id}", "sk" => "ACCOUNT" }
    end

    LIVE_COUNT_ATTEMPTS = 3

    # A transaction that meets another on the same items is tried again a
    # few times; if it still cannot be written, the count is left as it is
    # and the miss is logged.
    def move_live_count(app_id, account_id, delta, counted, condition)
      LIVE_COUNT_ATTEMPTS.times do
        @kv.transact([
                       { table: :records, key: { "pk" => "APP##{app_id}", "sk" => "APP" }, set: { "counted_live" => counted },
                         condition: condition },
                       { table: :records, key: account_key(account_id), set: { "account_id" => account_id },
                         add: { "live_apps" => delta } }
                     ])
        return true
      rescue ConditionFailed
        return false
      rescue Busy
        next
      end
      @log.call({ "event" => "live_count_busy", "app_id" => app_id, "delta" => delta })
      false
    end

    def task_key(account_id, workspace_id, task_id)
      { "pk" => "TASK##{account_id}##{workspace_id}##{task_id}", "sk" => "TASK" }
    end
  end
end
