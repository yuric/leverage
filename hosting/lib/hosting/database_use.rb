module Hosting
  # Which published versions of an app's function may serve, now or
  # later, and so must go on opening the app's database with the password
  # they hold (ADR 0035, item 8). The login's password is changed, and a
  # Waive drops the database or the login, only when none of them uses
  # the database.
  #
  # A version may serve when the app names it live; when a Waive of the
  # live deploy, or the repair of one found running another image, would
  # put it back (the deploy's previous_version, unless it was deleted,
  # previous_retired), and so on back along the deploys that were live;
  # and when a repair withdrew the route and has yet to put it back
  # (Store::WITHDRAWN_BY: the app then names no live version at all).
  # This reads more versions than a restore would take (Deployer.restorable_previous
  # refuses some): keeping a password or a database too long breaks
  # nothing.
  #
  # Each of those versions was switched to, so its deploy ran its
  # database step as the app's newest grant, under the lease, after every
  # earlier one: they all hold the password the login has now. A version
  # that never switched and is not the caller's own cannot serve later
  # either, since only the newest grant's deploy switches and its
  # database step comes first.
  module DatabaseUse
    module_function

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
    # login's password or drops anything, since that version may hold the
    # credential.
    def urls(deps, app, own: nil)
      name = Deployer.function_name(app["app_id"])
      (versions(deps.store, app) + [own]).compact.uniq.filter_map do |version|
        deps.functions.environment(name, qualifier: version)&.fetch("DATABASE_URL", nil)
      end
    end

    # Whether anything uses, or may come to use, the app's database and
    # login, a Waive of grant_id apart: a version that may serve holds a
    # DATABASE_URL, or a newer grant that was not waived asks for a
    # database, so its deploy may have run its database step already or
    # may yet.
    def used?(deps, app, grant_id)
      return true if urls(deps, app).any?
      latest = app["latest_grant_id"]
      return false if latest.nil? || latest == grant_id
      newer = deps.store.grant(latest)
      !newer.nil? && !newer["revoked"] && newer.dig("manifest", "database") == true
    end
  end
end
