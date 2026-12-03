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
    # clock: the time a deploy is judged stale by (DEPLOY_STALE_SECONDS).
    def initialize(kv, edge: nil, log: ->(_line) {}, clock: -> { Time.now.utc })
      @kv = kv
      @edge = edge
      @log = log
      @clock = clock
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

      write = place_write(account_id, limit)
      @kv.update(:records, write[:key], set: write[:set], add: write[:add], condition: write[:condition])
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

    def mark_account(account_id, state)
      @kv.update(:records, account_key(account_id), set: { "account_id" => account_id, "state" => state })
    end

    # --- Apps --------------------------------------------------------------

    def app(app_id)
      @kv.get(:records, app_key(app_id))
    end

    # Apps whose removal has not ended, for the hourly sweep.
    def removing_apps
      all_apps.select { |app| app["state"] == "removing" }
    end

    def app_for_task(account_id, workspace_id, task_id)
      binding = @kv.get(:records, task_key(account_id, workspace_id, task_id))
      binding && app(binding["app_id"])
    end

    def apps_for_account(account_id)
      @kv.query(:records, index: "by-account", key: { "gsi1pk" => "ACCOUNT##{account_id}" })
         .select { |item| item["sk"] == "APP" }
    end

    # The account's number of apps in the live state, counted on the
    # by-account index when asked (AD-4), within timeout seconds; nil when
    # the count did not finish in time. Nothing keeps a running count.
    def live_app_count(account_id, timeout:)
      @kv.count(:records, index: "by-account", key: { "gsi1pk" => "ACCOUNT##{account_id}" }, equals: { "state" => "live" },
                          timeout: timeout)
    end

    def all_apps
      @kv.scan(:records).select { |item| item["sk"] == "APP" }
    end

    # A new app (HA-18, HA-26): its place under the limit, its name, its
    # task's binding and the app itself, in one transaction, so no failure
    # or timeout leaves a place taken, a name claimed or a task bound
    # without the app. Returns :created, or why it was refused:
    # :task_bound (another call made the task's app), :limit (no place
    # left, or the account may not take one) or :name_taken.
    def create_app(app, name_entry, limit:)
      return :limit unless limit.positive?

      account_id = app["account_id"]
      @kv.write_all([
                     { update: :records, **place_write(account_id, limit) },
                     { put: :names, item: name_entry, condition: { absent: true } },
                     { put: :records, item: task_key(account_id, app["workspace_id"], app["task_id"]).merge("app_id" => app["app_id"]),
                       condition: { absent: true } },
                     { put: :records, item: app.merge(app_key(app["app_id"]), "gsi1pk" => "ACCOUNT##{account_id}",
                                                                              "gsi1sk" => "APP##{app["app_id"]}") }
                   ])
      :created
    rescue ConditionFailed => e
      return :task_bound if e.failed.include?(2)
      return :limit if e.failed.include?(0)
      return :name_taken if e.failed.include?(1)
      raise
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
      EdgeSites.sync(@edge, old, entry, reread: -> { @kv.get(:names, key) }, mark: ->(on) { mark_edge_stale(name, on) },
                                        log: @log, **edge_notes(name))
      entry
    end

    # Makes the edge match the entry as it is now, as a write of it would.
    def resync_edge(name)
      entry = @edge && name(name)
      return unless entry
      EdgeSites.sync(@edge, entry, entry, reread: -> { name(name) }, mark: ->(on) { mark_edge_stale(name, on) },
                                          log: @log, **edge_notes(name))
    end

    # Whether no edge location can still serve a site's files under the
    # prefix: the edge has named something else, or nothing, for
    # EdgeSites::SETTLE seconds. An entry the edge never held names
    # nothing.
    def edge_released?(name, prefix)
      entry = name(name)
      return true unless entry
      return false if entry["edge_target"] == prefix
      @clock.call.to_i - entry["edge_moved_at"].to_i >= EdgeSites::SETTLE
    end

    # What the edge was last set to, and when it was last touched: before
    # each change (touch) and after one succeeded (record). A note that
    # fails is logged; an old target left in place keeps files longer, not
    # shorter.
    def edge_notes(name)
      note = lambda do |set|
        @kv.update(:names, { "name" => name }, set: set.merge("edge_moved_at" => @clock.call.to_i), condition: { exists: true })
      rescue ConditionFailed
        nil
      rescue StandardError => e
        @log.call({ "event" => "edge_note_failed", "name" => name, "error" => e.class.name })
      end
      { touch: -> { note.call({}) }, record: ->(target) { note.call({ "edge_target" => target }) } }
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
      @edge && EdgeSites.reconcile(@edge, @kv.scan(:names), notes: ->(name) { edge_notes(name) })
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

    def update_grant(grant_id, set:, condition: {})
      @kv.update(:records, { "pk" => "GRANT##{grant_id}", "sk" => "GRANT" }, set: set, condition: { exists: true }.merge(condition))
    end

    # Grants whose Waive's removal is running, for the hourly sweep.
    def running_deploy_removals
      @kv.scan(:records).select { |item| item["sk"] == "GRANT" && item["removal"] == "running" }
    end

    # A newer grant supersedes every earlier one of the app, written only
    # while no deletion of its digest is under way (Images). Returns the
    # app; raises ConditionFailed while one is.
    def take_latest_grant(app_id, grant_id, digest)
      @kv.update_checked(:records, app_key(app_id), set: { "latest_grant_id" => grant_id },
                                                    checks: [[:records, image_key(app_id, digest),
                                                              { below: { "deleting_until" => @clock.call.to_i } }]])
      app(app_id)
    end

    # --- Images being deleted (Images) ---------------------------------------

    # A mark outlives a deletion whose function stopped for at most this.
    IMAGE_DELETE_SECONDS = 120

    # Marks the app's digest as being deleted, only while the app's newest
    # grant is latest_grant_id and the app is not live on the digest, in
    # one transaction; ConditionFailed otherwise.
    def begin_image_delete(app_id, digest, latest_grant_id)
      @kv.update_checked(:records, image_key(app_id, digest),
                         set: { "deleting_until" => @clock.call.to_i + IMAGE_DELETE_SECONDS },
                         checks: [[:records, app_key(app_id), { exists: true, equals: { "latest_grant_id" => latest_grant_id },
                                                                not_in: { "live_digest" => [digest] } }]])
    end

    def end_image_delete(app_id, digest)
      @kv.delete(:records, image_key(app_id, digest))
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

    # A deploy that is queued or running, and whose step started more than
    # this long ago, has no worker: no deploy worker runs longer than its
    # 900-second timeout (service.yaml), each step stamps step_started_at,
    # and 60 seconds cover the clocks of two functions. settle_deploy fails
    # such a deploy, for a read the caller may make and for the hourly
    # sweep (Jobs#sweep), so it ends whether or not anyone reads it, and a
    # late worker (a retry, or an event Lambda held back) does nothing.
    DEPLOY_STALE_SECONDS = 960
    UNFINISHED = %w[queued running].freeze

    # The deploy as stored: a read never changes it.
    def deploy(deploy_id)
      @kv.get(:records, deploy_key(deploy_id))
    end

    # The deploy, failed first if it has no worker left. Only for a caller
    # that may see it: its account's own read, or the sweep.
    def settle_deploy(deploy)
      stale?(deploy) ? fail_stale(deploy) : deploy
    end

    # Every deploy record, for the hourly sweep.
    def all_deploys
      @kv.scan(:records).select { |item| item["sk"] == "DEPLOY" }
    end

    # condition: in the store's condition language; the deploy worker's
    # writes of a step hold only while the deploy has not finished.
    def update_deploy(deploy_id, set: {}, condition: nil)
      @kv.update(:records, deploy_key(deploy_id), set: set, condition: condition)
    end

    # Ends a deploy as succeeded, with its receipt, only while it has not
    # failed, its app is still live on this deploy and its account may
    # still deploy, in one transaction: a take-down, a teardown, a lock or
    # a newer deploy that got there first leaves the deploy without a
    # receipt (ConditionFailed). Returns what was written, with no read
    # after it that could fail a deploy that has succeeded.
    def succeed_deploy(deploy, set:)
      live_on_it = { equals: { "state" => "live", "live_deploy_id" => deploy["deploy_id"] } }
      may_deploy = { not_in: { "state" => %w[disabled tearing_down torn_down] } }
      @kv.update_checked(:records, { "pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY" },
                         set: set, condition: { exists: true, not_in: { "state" => %w[failed] } },
                         checks: [[:records, app_key(deploy["app_id"]), live_on_it],
                                  [:records, account_key(deploy["account_id"]), may_deploy]])
      deploy.merge(set)
    end

    # Ends a deploy as failed unless it has already ended, so a stored
    # receipt is never left on a failed deploy. Returns the deploy as it is
    # stored.
    def fail_deploy(deploy_id, set:)
      @kv.update(:records, { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" },
                 set: set, condition: { not_in: { "state" => %w[succeeded failed] } })
    rescue ConditionFailed
      deploy(deploy_id)
    end

    # --- Site unpacks in flight (HA-24) ------------------------------------

    # One record per request to the site unpacker, which may be writing
    # files, kept beside the app (the same partition), with the time by
    # which that unpacker has certainly ended. It is written only while the
    # app is not being removed, in one transaction with that check: a
    # removal marks the app first and reads these records afterwards, so it
    # sees every unpacker that was ever started for the app
    # (Remover#clear_site). `request` tells two requests of one deploy
    # apart (the deploy worker delivered twice): each has its own record,
    # and the answer to one never ends the other's. Returns the record's ID.
    def begin_unpack(app_id, deploy_id, ends_by, request)
      wanted = { exists: true, not_in: { "state" => %w[removing removed] } }
      unpack_id = "#{deploy_id}##{request}"
      @kv.update_checked(:records, unpack_key(app_id, unpack_id),
                         set: { "unpack_id" => unpack_id, "deploy_id" => deploy_id, "until" => ends_by },
                         checks: [[:records, app_key(app_id), wanted]])
      unpack_id
    end

    # A nearer end for an unpack already recorded; never makes a record.
    def shorten_unpack(app_id, unpack_id, ends_by)
      @kv.update(:records, unpack_key(app_id, unpack_id), set: { "until" => ends_by }, condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    def end_unpack(app_id, unpack_id)
      @kv.delete(:records, unpack_key(app_id, unpack_id))
    end

    # A strongly consistent read of the table itself: a removal that read
    # an earlier state could miss a record written just before its mark
    # and end while that unpacker writes.
    def unpacks(app_id)
      @kv.query(:records, index: nil, key: { "pk" => "APP##{app_id}" }, consistent: true)
         .select { |item| item["sk"].start_with?("UNPACK#") }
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

    def deploy_key(deploy_id)
      { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" }
    end

    def stale?(deploy)
      deploy && UNFINISHED.include?(deploy["state"]) && deploy["step_started_at"] &&
        @clock.call - Time.iso8601(deploy["step_started_at"]) > DEPLOY_STALE_SECONDS
    end

    # Only if the deploy is still as it was read: a worker that stamped a
    # step since keeps it.
    def fail_stale(deploy)
      @log.call({ "event" => "deploy_stale", "deploy_id" => deploy["deploy_id"], "step" => deploy["step"] })
      update_deploy(deploy["deploy_id"], set: {
                      "state" => "failed", "failure" => { "code" => "internal", "message" => "the deploy stopped without finishing" },
                      "finished_at" => Time3339.format(@clock.call)
                    }, condition: { equals: deploy.slice("state", "step", "step_started_at") })
    rescue ConditionFailed
      @kv.get(:records, deploy_key(deploy["deploy_id"]))
    end

    # The account's place: one more, only under the limit and while the
    # account may take one.
    def place_write(account_id, limit)
      { key: account_key(account_id), set: { "account_id" => account_id }, add: { "places" => 1 },
        condition: { below: { "places" => limit }, not_in: { "state" => %w[disabled tearing_down torn_down] } } }
    end

    def account_key(account_id)
      { "pk" => "ACCOUNT##{account_id}", "sk" => "ACCOUNT" }
    end

    def app_key(app_id)
      { "pk" => "APP##{app_id}", "sk" => "APP" }
    end

    def image_key(app_id, digest)
      { "pk" => "APP##{app_id}", "sk" => "IMAGE##{digest}" }
    end

    def unpack_key(app_id, unpack_id)
      { "pk" => "APP##{app_id}", "sk" => "UNPACK##{unpack_id}" }
    end

    def task_key(account_id, workspace_id, task_id)
      { "pk" => "TASK##{account_id}##{workspace_id}##{task_id}", "sk" => "TASK" }
    end
  end
end
