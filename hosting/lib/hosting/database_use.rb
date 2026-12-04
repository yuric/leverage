module Hosting
  # Which published versions of an app's function may serve, now or
  # later, and so must go on opening the app's database with the password
  # they hold (ADR 0035, item 8). The login's password is changed only
  # when none of them uses the database.
  #
  # A version may serve when the app names it live; when a Waive of the
  # live deploy, or the repair of one found running another image, would
  # put it back (the deploy's previous_version, unless it was deleted,
  # previous_retired), and so on back along the deploys that were live;
  # and when a repair withdrew the route and has yet to put it back
  # (Store::WITHDRAWN_BY: the app then names no live version at all).
  # This reads more versions than a restore would take (Deployer.restorable_previous
  # refuses some): keeping a password too long breaks nothing.
  #
  # Each of those versions was switched to, so its deploy ran its
  # database step as the app's newest grant, under the lease, after every
  # earlier one: they all hold the password the login has now. A version
  # that never switched and is not the caller's own cannot serve later
  # either, since only the newest grant's deploy switches and its
  # database step comes first.
  module DatabaseUse
    module_function

    READS = 3

    # The fields of an app that say which version serves.
    def serving(app)
      app.values_at("live_deploy_id", "live_version", Store::WITHDRAWN_BY)
    end

    # The versions that may serve, without the caller's own.
    def versions(store, app)
      found = [app["live_version"]]
      deploy_id = app["live_deploy_id"] || app[Store::WITHDRAWN_BY]
      seen = []
      while deploy_id && !seen.include?(deploy_id)
        seen << deploy_id
        deploy = store.deploy(deploy_id)
        break if deploy.nil? || deploy["previous_retired"] || deploy["previous_version"].nil?
        found << deploy["previous_version"]
        deploy_id = deploy["previous_deploy_id"]
      end
      found.compact.uniq
    end

    # The DATABASE_URL of each version that may serve and holds one, read
    # from the version itself. own: a version the caller published and
    # may still switch to (a deploy worker's second delivery).
    # A version whose environment Lambda could not read raises
    # (EnvironmentUnreadable): the caller stops before it changes the
    # login's password, since that version may hold the credential. So
    # does an app whose serving version kept changing (ConsumersChanged).
    def urls(deps, app, own: nil)
      name = Deployer.function_name(app["app_id"])
      READS.times do
        found = (versions(deps.store, app) + [own]).compact.uniq.filter_map do |version|
          deps.functions.environment(name, qualifier: version)&.fetch("DATABASE_URL", nil)
        end
        # Which version serves may have changed while they were read (a
        # Waive put an earlier one back, a repair withdrew the route):
        # then what was read is of an app that no longer is, and it is
        # read again.
        now = deps.store.app(app["app_id"])
        return found if now.nil? || serving(now) == serving(app)
        app = now
      end
      raise ConsumersChanged, "the version that serves #{app["app_id"]} kept changing"
    end
  end
end
