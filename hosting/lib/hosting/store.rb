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
    # The count of web app places promised (create_app).
    WEB_APP_PLACES = { "pk" => "WEB_APP_PLACES", "sk" => "WEB_APP_PLACES" }.freeze
    # On a reserved app whose route was withdrawn after an earlier deploy
    # had gone live (withdraw_route!).
    LIVE_BEFORE = "live_before".freeze

    # edge: the key value store CloudFront's viewer function reads
    # (EdgeSites), or nil where a function never writes a name entry.
    # clock: the time a deploy is judged stale by (DEPLOY_STALE_SECONDS).
    def initialize(kv, edge: nil, log: ->(_line) {}, clock: -> { Time.now.utc })
      @kv = kv
      @edge = edge
      @log = log
      @clock = clock
    end

    attr_reader :kv, :edge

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
    # without the app. A web app also takes one of the service's web app
    # places (web_places, Config#web_app_places) in the same transaction,
    # and is marked as holding it ("web_place"), so the count of promised
    # places is never read apart from the write that changes it. Returns
    # :created, or why it was refused: :task_bound (another call made the
    # task's app), :limit (no place left, or the account may not take
    # one), :web_places_full (no web app place left), :uncounted (the
    # count item does not exist yet, reconcile_web_places makes it) or
    # :name_taken.
    def create_app(app, name_entry, limit:, web_places: 0)
      return :limit unless limit.positive?

      web = app["stack"] == "web_app"
      return :web_places_full if web && !web_places.positive?

      account_id = app["account_id"]
      app = app.merge("web_place" => true) if web
      writes = [
        { update: :records, **place_write(account_id, limit) },
        { put: :names, item: name_entry, condition: { absent: true } },
        { put: :records, item: task_key(account_id, app["workspace_id"], app["task_id"]).merge("app_id" => app["app_id"]),
          condition: { absent: true } },
        { put: :records, item: app.merge(app_key(app["app_id"]), "gsi1pk" => "ACCOUNT##{account_id}",
                                                                 "gsi1sk" => "APP##{app["app_id"]}") }
      ]
      writes << counter_write(1, below: web_places) if web
      @kv.write_all(writes)
      :created
    rescue ConditionFailed => e
      return :task_bound if e.failed.include?(2)
      return :limit if e.failed.include?(0)
      return (web_places_counted? ? :web_places_full : :uncounted) if e.failed.include?(4)
      return :name_taken if e.failed.include?(1)
      raise
    end

    # The web app places promised: one for each web app made and not yet
    # removed.
    def web_app_places_taken
      @kv.get(:records, WEB_APP_PLACES).to_h.fetch("places", 0)
    end

    def web_places_counted?
      !@kv.get(:records, WEB_APP_PLACES).nil?
    end

    # A move of the count, only while its item exists: an ADD on an absent
    # item would make one that counts only this move. Until the item is
    # made (reconcile_web_places) every move is refused, and admission
    # fails closed.
    def counter_write(change, below: nil)
      condition = { exists: true }
      condition[:below] = { "places" => below } if below
      { update: :records, key: WEB_APP_PLACES, add: { "places" => change }, condition: condition }
    end

    # The end of an app's removal (Remover#run): the app becomes removed,
    # its account's place comes back and, while it holds one, its web app
    # place too, in one transaction, only while the app is still removing
    # with the mark it was read with. A lost answer leaves all of it or
    # none, so a retry that finds the app removed has nothing to give back,
    # and one that finds it removing gives back what is still held. While
    # the count item does not exist the app keeps its mark, so the count
    # made from the marks includes it and the hourly mend gives it back.
    def finish_removal(app, removed_at:, counted: true)
      web = counted && app["web_place"] == true
      set = { "state" => "removed", "shared" => false, "removed_at" => removed_at }
      set["web_place"] = false if web
      writes = [
        { update: :records, key: app_key(app["app_id"]), set: set,
          condition: { equals: { "state" => "removing", "web_place" => app["web_place"] } } },
        { update: :records, key: account_key(app["account_id"]), add: { "places" => -1 } }
      ]
      writes << counter_write(-1) if web
      @kv.write_all(writes)
    rescue ConditionFailed => e
      raise unless web && e.failed == [2] && !web_places_counted?
      finish_removal(app, removed_at: removed_at, counted: false)
    end

    # A reserved app's first grant may never have completed (its
    # repository or its credentials failed, and the owner waived the
    # action, so nothing asks again). Past this long after the app was
    # made, the grant call has certainly ended (the control function's
    # timeout is 29 seconds).
    ABANDONED_AFTER = 3600

    # The hourly mend of the web app places (Jobs#figures): each web app's
    # mark is made to say whether it holds a place, with the count moved
    # by the same transaction, each only while the app is still as read.
    # So a build that kept no count (an upgrade or a rollback) is caught
    # up with, and an app made, granted or removed meanwhile keeps what
    # its own write gave it. A web app not removed holds a place, except a
    # reserved one whose first grant never completed (no grant, made
    # ABANDONED_AFTER ago); a removed one holds none.
    #
    # When the count item does not exist (a new service, or one upgraded
    # from a build that kept none) it is made first, only while still
    # absent, from the apps that hold a place by their mark. No mark moves
    # while it is absent: every write that moves one also moves the count
    # and is refused, except a removal's, which keeps its mark. Returns the
    # counts of places taken and given back, and whether the item was made.
    def reconcile_web_places(now)
      apps = all_apps.select { |app| app["stack"] == "web_app" }
      created = create_web_places_count(apps)
      taken = released = 0
      apps.each do |app|
        change = web_place_change(app, now)
        next unless change
        begin
          # Each attribute is named, absent ones too: a grant that completes
          # after the scan gives the app a latest_grant_id, and the release
          # must then be refused (equals with nil is attribute_not_exists).
          @kv.write_all([
                          { update: :records, key: app_key(app["app_id"]), set: { "web_place" => change.positive? },
                            condition: { equals: { "state" => app["state"], "latest_grant_id" => app["latest_grant_id"],
                                                   "web_place" => app["web_place"] } } },
                          counter_write(change)
                        ])
          change.positive? ? taken += 1 : released += 1
        rescue ConditionFailed, Busy
          nil
        end
      end
      { "taken" => taken, "released" => released, "created" => created }
    end

    def create_web_places_count(apps)
      return false if web_places_counted?
      places = apps.count { |app| app["web_place"] == true }
      @kv.put(:records, WEB_APP_PLACES.merge("places" => places), condition: { absent: true })
      true
    rescue ConditionFailed
      false
    end

    # +1, -1 or nil for one web app (reconcile_web_places).
    def web_place_change(app, now)
      held = app["web_place"] == true
      abandoned = app["state"] == "reserved" && app["latest_grant_id"].nil? &&
                  Time.iso8601(app["created_at"]) < now - ABANDONED_AFTER
      if app["state"] == "removed" || abandoned
        -1 if held
      elsif app["web_place"].nil?
        1
      end
    end

    # A web app whose mark says it holds no place takes one again, for a
    # later grant of its task: under the places when its place was given
    # back (false), and beyond them for an app a build that kept no count
    # made (no mark), which holds its reservation already. Only while the
    # app is not being removed and still has the mark read. Returns
    # :taken; :full; :uncounted while the count item does not exist; or
    # :changed when the app changed meanwhile. A write refused because
    # another call (a retry of the same grant) took the place first finds
    # the app holding it, and is :taken too.
    def take_web_place(app, places)
      if app["web_place"] == false
        return :full unless places.positive?
        counter = counter_write(1, below: places)
      else
        counter = counter_write(1)
      end
      @kv.write_all([
                      { update: :records, key: app_key(app["app_id"]), set: { "web_place" => true },
                        condition: { equals: { "web_place" => app["web_place"] }, not_in: { "state" => %w[removing removed] } } },
                      counter
                    ])
      :taken
    rescue ConditionFailed => e
      now = self.app(app["app_id"])
      return :taken if now && now["web_place"] == true && !%w[removing removed].include?(now["state"])
      return :uncounted unless web_places_counted?
      e.failed.include?(1) ? :full : :changed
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
      sync_edge(name, old, entry)
      entry
    end

    # The switch of a deploy (Deployer#step_switch): the route, the app's
    # live fields and the deploy's switched mark, in one transaction, only
    # while the name is the app's and not removed, the app is not being
    # removed and its newest grant is the deploy's, that grant is not
    # revoked (a Waive, Remover#remove_deploy) and the deploy has not
    # ended. Either all of it is written or none: no failure leaves the
    # route on a version the app's record does not name. replaced: the
    # deploy's previous_* fields, from the app as read; the switch holds
    # only while the app is still live on the deploy read (live_deploy_id),
    # so what the deploy records as replaced is what it replaced. The edge
    # is synced afterwards. Returns the deploy as switched; ConditionFailed
    # otherwise.
    #
    # deadline: the time after which the switch must not begin
    # (Deployer::DEADLINE). It is checked before each call, and the
    # transaction waits no longer than the time left: PastDeadline, with
    # nothing written, when none is left. A transaction that DynamoDB
    # answers after its timeout may still have been written; the deploy
    # then fails with the switch made, as any failure after it does.
    def switch!(deploy, app_name, route:, app_set:, replaced: {}, live_deploy_id: nil, deadline: nil)
      app_id = deploy["app_id"]
      time_left(deadline)
      old = name(app_name)
      @kv.write_all([
                     { update: :names, key: { "name" => app_name }, set: route,
                       condition: { equals: { "app_id" => app_id }, not_in: { "state" => %w[removed] } } },
                     { update: :records, key: app_key(app_id), set: app_set,
                       condition: { exists: true, equals: { "latest_grant_id" => deploy["grant_id"], "live_deploy_id" => live_deploy_id },
                                    not_in: { "state" => %w[removing removed] } } },
                     { update: :records, key: deploy_key(deploy["deploy_id"]), set: replaced.merge("switched" => true),
                       condition: { exists: true, equals: { "switched" => nil }, not_in: { "state" => %w[succeeded failed] } } },
                     { check: :records, key: grant_key(deploy["grant_id"]), condition: { exists: true, not_in: { "revoked" => [true] } } }
                   ], timeout: time_left(deadline))
      sync_written(app_name, old)
      deploy.merge(replaced, "switched" => true)
    rescue PastDeadline
      raise
    rescue StandardError
      # Refused, or no answer (a timeout or a lost connection), after
      # which the transaction may have committed. The deploy is read back;
      # when its switched mark is there, the switch happened (this call's,
      # or an earlier one of the deploy: the mark is written only once,
      # so what it replaced is never overwritten), and the edge is mended
      # from the name entry as it is now. Otherwise the error stands.
      read = deploy(deploy["deploy_id"])
      raise unless read && read["switched"]
      resync_edge(app_name)
      read
    end

    # The shortest time a call is started with (the adapter's own floor,
    # AwsAdapters::Dynamo::SHORTEST_TIMEOUT).
    SHORTEST_CALL = 0.01

    # Seconds left before deadline, or nil with none; PastDeadline when
    # too little is left to start a call.
    def time_left(deadline)
      return nil unless deadline
      left = deadline - @clock.call
      raise PastDeadline, "the deadline has passed" if left < SHORTEST_CALL
      left
    end

    # A Waive of the deploy that answers (Remover#restore_previous!), or a
    # repair of one found running another image
    # (Deployer#repair_wrong_image!): the route and the app's live fields
    # go back to what the deploy replaced, previous being the deploy that
    # made it (Deployer.restorable_previous), in one transaction, only
    # while the app is live on this deploy, what it replaced has not been
    # deleted since (previous_retired, Deployer#clean_up!), the previous
    # deploy was never found running another image and its grant is not
    # revoked (a Waive of it, whose removal deletes its version). The live
    # deploy is always previous's own ID, never a null: the next switch
    # asks for the app's live deploy as read. The edge is synced
    # afterwards. ConditionFailed otherwise.
    def restore!(app, deploy, previous)
      app_id = app["app_id"]
      static = !deploy["previous_site_prefix"].nil?
      route = { "state" => "live", "kind" => static ? "static" : "function",
                "target" => static ? deploy["previous_site_prefix"] : deploy["previous_version"] }
      live = { "live_version" => deploy["previous_version"], "live_site_prefix" => deploy["previous_site_prefix"],
               "live_digest" => deploy["previous_digest"], "deployed_at" => deploy["previous_deployed_at"],
               "manifest" => deploy["previous_manifest"] }
      old = name(app["name"])
      @kv.write_all([
                     { update: :names, key: { "name" => app["name"] }, set: route,
                       condition: { equals: { "app_id" => app_id, "state" => "live" } } },
                     { update: :records, key: app_key(app_id), set: live.compact.merge("live_deploy_id" => previous.fetch("deploy_id")),
                       remove: live.select { |_, value| value.nil? }.keys,
                       condition: { equals: { "state" => "live", "live_deploy_id" => deploy["deploy_id"] } } },
                     { check: :records, key: deploy_key(deploy["deploy_id"]), condition: { not_in: { "previous_retired" => [true] } } },
                     { check: :records, key: deploy_key(previous["deploy_id"]),
                       condition: { exists: true, not_in: { "wrong_image" => [true] } } },
                     { check: :records, key: grant_key(previous["grant_id"]), condition: { exists: true, not_in: { "revoked" => [true] } } }
                   ])
      sync_written(app["name"], old)
    end

    # A Waive's removal marks the live deploy's replaced version as being
    # deleted (previous_retired) only while the app is still live on that
    # deploy, as it read it, in one transaction: a restore that put the
    # waived version back after its read refuses the mark, and the removal
    # deletes nothing (Remover#run_deploy_removal). ConditionFailed
    # otherwise.
    def retire_previous!(app_id, live_deploy_id)
      @kv.update_checked(:records, deploy_key(live_deploy_id), set: { "previous_retired" => true }, condition: { exists: true },
                                                               checks: [[:records, app_key(app_id),
                                                                         { equals: { "state" => "live", "live_deploy_id" => live_deploy_id } }]])
    end

    # A deploy found, after its switch, to serve a version that runs
    # another image, with no verified version to put back
    # (Deployer#stop_serving_wrong_image!): the route is withdrawn and the
    # app goes back to reserved with no live fields, in one transaction,
    # only while the app is live on this deploy, so a later deploy's switch
    # is never undone. The router then answers the name as no app (HA-7:
    # nothing but an approved digest runs). ConditionFailed otherwise.
    #
    # A reserved app is otherwise one that never went live, and a Waive of
    # such an app's deploy takes the whole app (Remover#remove_deploy). So
    # when the withdrawn deploy replaced an earlier live one, or the app
    # was live before already, the app keeps LIVE_BEFORE: the function and
    # database are not this deploy's alone, and a Waive stays scoped to
    # its deploy (HA-11).
    def withdraw_route!(app, deploy)
      old = name(app["name"])
      replaced = deploy.values_at("previous_deploy_id", "previous_version", "previous_site_prefix").any?
      set = { "state" => "reserved" }
      set[LIVE_BEFORE] = true if replaced || app[LIVE_BEFORE]
      @kv.write_all([
                     { update: :names, key: { "name" => app["name"] }, set: { "state" => "reserved" },
                       condition: { equals: { "app_id" => app["app_id"], "state" => "live" } } },
                     # Removed, not set to null: a null attribute still
                     # exists, and the next switch asks for no live deploy
                     # with attribute_not_exists (AwsAdapters::Dynamo).
                     { update: :records, key: app_key(app["app_id"]), set: set,
                       remove: %w[live_version live_site_prefix live_digest live_deploy_id deployed_at],
                       condition: { equals: { "state" => "live", "live_deploy_id" => deploy["deploy_id"] } } }
                   ])
      sync_written(app["name"], old)
    end

    # Makes the edge match the entry as it is now, as a write of it would.
    # held: the edge may hold the name whatever the entry says (the hourly
    # mend found it there), so a name not to be published is withdrawn,
    # and one with no entry at all is deleted. Returns the sync's outcome
    # (EdgeSites.sync).
    def resync_edge(name, held: false)
      return unless @edge
      entry = name(name)
      if entry.nil?
        return unless held
        @edge.invalidate
        @edge.delete(name)
        return :withdrawn
      end
      sync_edge(name, held ? { "name" => name, EdgeSites::STALE => true } : entry, entry)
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

    # The hourly mend of the edge from the whole name table; each name it
    # finds amiss is mended from its entry as it is then.
    def reconcile_edge
      @edge && EdgeSites.reconcile(@edge, @kv.scan(:names), resync: ->(name) { resync_edge(name, held: true) })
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
      @kv.update(:records, grant_key(grant_id), set: set, condition: { exists: true }.merge(condition))
    end

    # A Waive's first write: the grant's deploy may no longer switch
    # (switch!) or store a receipt (succeed_deploy), and its image may go
    # (Images).
    def revoke_grant(grant_id)
      update_grant(grant_id, set: { "revoked" => true })
    end

    # Grants whose Waive's removal is running, for the hourly sweep.
    def running_deploy_removals
      @kv.scan(:records).select { |item| item["sk"] == "GRANT" && item["removal"] == "running" }
    end

    # A newer grant supersedes every earlier one of the app, in one
    # transaction with checks that the app is not being removed, its
    # account may deploy, and no deletion of the digest's image may still
    # land (Images). Returns the app; ConditionFailed otherwise, whose
    # failed indexes say which: 0 the app, 1 the image, 2 the account.
    # web: a web app's grant also needs the app to hold its web app place,
    # so a grant and the hourly mend's release of an abandoned place
    # (reconcile_web_places, which needs no grant) never both land.
    def take_latest_grant(app_id, grant_id, digest, account_id, web: false)
      app_condition = { exists: true, not_in: { "state" => %w[removing removed] } }
      app_condition[:equals] = { "web_place" => true } if web
      @kv.write_all([
                     { update: :records, key: app_key(app_id), set: { "latest_grant_id" => grant_id },
                       condition: app_condition },
                     { check: :records, key: image_key(app_id, digest), condition: { below: { "deleting_until" => @clock.call.to_i } } },
                     { check: :records, key: account_key(account_id),
                       condition: { not_in: { "state" => %w[disabled tearing_down torn_down] } } }
                   ])
      app(app_id)
    end

    # --- Images being deleted (Images) ---------------------------------------

    # A mark lasts as long as the longest function that deletes an image
    # may still be running (the deploy and teardown workers' 900 seconds,
    # service.yaml) and the clocks of two functions: a deletion whose
    # function stopped can no longer land once its mark has expired.
    IMAGE_DELETE_SECONDS = 960

    # Marks the app's digest as being deleted by owner, only while no
    # other deletion holds the mark, the app's newest grant is
    # latest_grant_id, its live deploy is live_deploy_id (whose rollback
    # the caller read) and the app is not live on the digest, in one
    # transaction; ConditionFailed otherwise.
    def begin_image_delete(app_id, digest, latest_grant_id, owner, live_deploy_id: nil)
      now = @clock.call.to_i
      @kv.update_checked(:records, image_key(app_id, digest),
                         set: { "deleting_until" => now + IMAGE_DELETE_SECONDS, "owner" => owner },
                         condition: { below: { "deleting_until" => now } },
                         checks: [[:records, app_key(app_id), { exists: true, equals: { "latest_grant_id" => latest_grant_id,
                                                                                         "live_deploy_id" => live_deploy_id },
                                                                not_in: { "live_digest" => [digest] } }]])
    end

    # Whether another deletion of the digest holds its mark now.
    def image_delete_busy?(app_id, digest)
      @kv.get(:records, image_key(app_id, digest)).to_h["deleting_until"].to_i > @clock.call.to_i
    end

    # Ends owner's mark once its deletion has been answered; another
    # owner's mark is left alone.
    def end_image_delete(app_id, digest, owner)
      @kv.update(:records, image_key(app_id, digest), set: { "deleting_until" => 0 },
                                                      condition: { equals: { "owner" => owner } })
    rescue ConditionFailed
      nil
    end

    def grant(grant_id)
      @kv.get(:records, grant_key(grant_id))
    end

    # One deploy per grant: the grant takes the deploy's ID only if it has
    # none, and the deploy is written in the same transaction, so a grant
    # never names a deploy that is not there. Returns the deploy the grant
    # is bound to. Grants carry no expiry: a Waive names the grant, however
    # long after its issuance (hosting-api.md, Remove app).
    def bind_deploy(grant_id, deploy)
      @kv.write_all([
                      { update: :records, key: grant_key(grant_id), set: { "deploy_id" => deploy["deploy_id"] },
                        condition: { exists: true, equals: { "deploy_id" => nil } } },
                      { put: :records, item: deploy.merge(deploy_key(deploy["deploy_id"])),
                        condition: { absent: true } }
                    ])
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
    # The claim of a deploy's publication (Deployer#record_version): the
    # deploy's update, only while its grant is there and not revoked, in
    # one write. A Waive that read the grant before a start bound it
    # revokes the grant without failing the deploy; no version is
    # published after that.
    def claim_publication(deploy, set:, condition:)
      @kv.update_checked(:records, deploy_key(deploy["deploy_id"]), set: set, condition: condition,
                                                                    checks: [[:records, grant_key(deploy["grant_id"]),
                                                                              { exists: true, not_in: { "revoked" => [true] } }]])
    end

    def update_deploy(deploy_id, set: {}, remove: [], condition: nil)
      @kv.update(:records, deploy_key(deploy_id), set: set, remove: remove, condition: condition)
    end

    # Ends a deploy as succeeded, with its receipt, only while it has not
    # failed, its app is still live on this deploy, its account may still
    # deploy and its grant was not revoked, in one transaction: a
    # take-down, a teardown, a lock, a newer deploy or a Waive that got
    # there first leaves the deploy without a receipt (ConditionFailed). Returns what was written, with no read
    # after it that could fail a deploy that has succeeded.
    def succeed_deploy(deploy, set:)
      live_on_it = { equals: { "state" => "live", "live_deploy_id" => deploy["deploy_id"] } }
      may_deploy = { not_in: { "state" => %w[disabled tearing_down torn_down] } }
      @kv.update_checked(:records, { "pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY" },
                         set: set, condition: { exists: true, not_in: { "state" => %w[failed] } },
                         checks: [[:records, app_key(deploy["app_id"]), live_on_it],
                                  [:records, account_key(deploy["account_id"]), may_deploy],
                                  [:records, grant_key(deploy["grant_id"]), { not_in: { "revoked" => [true] } }]])
      deploy.merge(set)
    end

    # Ends a deploy as failed unless it has already ended, so a stored
    # receipt is never left on a failed deploy. Returns the deploy as it is
    # stored.
    #
    # unswitched: only while the deploy has not switched, for a failure of
    # a deploy its worker last read unswitched: a switch whose answer was
    # lost may have committed since (Deployer#settle_failure).
    def fail_deploy(deploy_id, set:, unswitched: false)
      condition = { not_in: { "state" => %w[succeeded failed] } }
      condition[:equals] = { "switched" => nil } if unswitched
      @kv.update(:records, { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" }, set: set, condition: condition)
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
    #
    # The same transaction checks that the deploy has not ended and its
    # grant is not revoked: a Waive revokes the grant and fails the deploy
    # before its removal reads these records (Remover#run_deploy_removal),
    # so no unpack it does not see can begin after it.
    def begin_unpack(app_id, deploy_id, grant_id, ends_by, request)
      wanted = { exists: true, not_in: { "state" => %w[removing removed] } }
      unpack_id = "#{deploy_id}##{request}"
      @kv.update_checked(:records, unpack_key(app_id, unpack_id),
                         set: { "unpack_id" => unpack_id, "deploy_id" => deploy_id, "until" => ends_by },
                         checks: [[:records, app_key(app_id), wanted],
                                  [:records, deploy_key(deploy_id), { not_in: { "state" => %w[succeeded failed] } }],
                                  [:records, grant_key(grant_id), { not_in: { "revoked" => [true] } }]])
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

    # --- Repositories being made (HA-24) ----------------------------------

    # A push grant's making of the app's image repository, recorded as the
    # unpacks are: written only while the app is not being removed, in one
    # transaction with that check, with the time by which the call that
    # makes it has certainly ended. A removal marks the app first, reads
    # these records afterwards, and deletes the repository once more after
    # every one has ended (Remover#clear_repository).
    def begin_repository_use(app_id, use_id, ends_by)
      @kv.update_checked(:records, repository_key(app_id, use_id), set: { "use_id" => use_id, "until" => ends_by },
                                                                  checks: [[:records, app_key(app_id),
                                                                            { exists: true, not_in: { "state" => %w[removing removed] } }]])
    end

    # Ends a use with an update, not a delete: the control function's role
    # may not delete items (roles.yaml). An ended use has ended now, and
    # the table's TTL removes it a day later.
    def end_repository_use(app_id, use_id)
      now = @clock.call
      @kv.update(:records, repository_key(app_id, use_id), set: { "until" => Time3339.format(now), "ttl" => now.to_i + 86_400 },
                                                           condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    # Strongly consistent, as unpacks.
    def repository_uses(app_id)
      @kv.query(:records, index: nil, key: { "pk" => "APP##{app_id}" }, consistent: true)
         .select { |item| item["sk"].start_with?("REPO#") }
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

    # Syncs the edge from a name entry as it was before a transaction and
    # as it is now. The transaction has been written, so a failure here is
    # logged and left to the next sync or the hourly mend: a withdrawal
    # that fails has marked the entry (EdgeSites).
    def sync_written(name, old)
      return unless @edge
      sync_edge(name, old, @kv.get(:names, { "name" => name }))
    rescue StandardError => e
      @log.call({ "event" => "edge_publish_failed", "name" => name, "error" => e.class.name })
    end

    # Makes the edge match a name entry, from its versions before (old)
    # and now (entry); every write is fenced by a read of the entry
    # (EdgeSites).
    def sync_edge(name, old, entry)
      key = { "name" => name }
      EdgeSites.sync(@edge, old, entry, reread: -> { @kv.get(:names, key) }, mark: ->(on) { mark_edge_stale(name, on) },
                                        log: @log)
    end

    def grant_key(grant_id)
      { "pk" => "GRANT##{grant_id}", "sk" => "GRANT" }
    end

    def repository_key(app_id, use_id)
      { "pk" => "APP##{app_id}", "sk" => "REPO##{use_id}" }
    end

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
