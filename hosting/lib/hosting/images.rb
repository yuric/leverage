module Hosting
  # Deletes an image of an app only while nothing may still bring it live
  # (ADR 0030, Pushing and images; HA-29). A redeploy's cleanup, a Waive and
  # the hourly pass delete an image some time after they decided to;
  # meanwhile a new grant may name the same digest again (A, then B, then A
  # once more), and a deploy of it would find its image gone, or publish a
  # version whose image goes afterwards. So an image is deleted only when
  # all of these hold:
  #
  # - it is not the live one;
  # - no Waive and no pending repair could put it back (restorable_digests);
  # - the app's newest grant cannot bring it live: that grant names another
  #   digest, its deploy has ended, or it has none and can no longer start
  #   one.
  #
  # The deletion is marked first, in one transaction with a check that the
  # app is as it was read: the same newest grant, live on the same deploy
  # or withdrawn by the same one, and not live on the digest
  # (Store#begin_image_delete). What a Waive or a repair may put back is
  # fixed by the deploy the app is live on or was withdrawn from, and only
  # shrinks (previous_retired), so an app that passes the check keeps the
  # same images or fewer. A grant for the digest is refused while the mark
  # is there (Store#take_latest_grant). Either the grant comes first and the
  # mark is refused, or the mark comes first and the grant waits for the
  # delete.
  #
  # The mark has one owner: a second deletion of the same digest (two
  # workers) is refused while it is held, and only its owner ends it, once
  # the deletion has been answered. A deletion that raised, or whose
  # function stopped, leaves the mark until it expires
  # (Store::IMAGE_DELETE_SECONDS), after which that deletion can no
  # longer land.
  module Images
    # A grant with no deploy may still start one until it expires; this
    # covers the clocks of two functions.
    GRANT_MARGIN = 60
    DIGEST = /\A[0-9a-f]{64}\z/

    module_function

    # Returns :deleted, :kept (something may still bring it live: the live
    # deploy, a version a Waive or a pending repair would put back, or the
    # newest grant), :busy (another deletion holds the mark; it is not
    # known to have landed, so the caller tries again later), or :refused
    # (the registry answered that it did not delete the image, which is
    # logged; the hourly pass hands it over again).
    def delete_unused(deps, app_id, digest)
      store = deps.store
      app = store.app(app_id)
      return :kept if app.nil? || app["live_digest"] == digest
      return :kept if restorable_digests(store, app).include?(digest)
      latest = app["latest_grant_id"] && store.grant(app["latest_grant_id"])
      return :kept if latest && may_go_live?(deps, latest, digest)
      owner = deps.random.bytes(8).unpack1("H*")
      begin
        store.begin_image_delete(app_id, digest, app["latest_grant_id"], owner,
                                 live_deploy_id: app["live_deploy_id"], withdrawn_by: app[Store::WITHDRAWN_BY])
      rescue ConditionFailed
        return store.image_delete_busy?(app_id, digest) ? :busy : :kept
      end
      refused = deps.registry.delete_image(app_id, digest)
      store.end_image_delete(app_id, digest, owner)
      return :deleted unless refused.is_a?(String)
      deps.log.call({ "event" => "image_delete_refused", "app_id" => app_id, "digest" => digest, "code" => refused })
      :refused
    end

    # The digests a Waive, or a repair that withdrew the route and has yet
    # to put a version back, may still make live: what the app's live
    # deploy replaced, unless that was deleted (previous_retired), what
    # the deploy before it replaced, and so on back along the deploys that
    # were live, as DatabaseUse.versions reads the versions. An app whose
    # route a repair withdrew names no live deploy; the walk then starts
    # from the withdrawn one (Store::WITHDRAWN_BY). This keeps more than a
    # restore would take (Deployer.restorable_previous refuses some):
    # keeping an image too long breaks nothing.
    def restorable_digests(store, app)
      found = []
      seen = []
      deploy_id = app["live_deploy_id"] || app[Store::WITHDRAWN_BY]
      while deploy_id && !seen.include?(deploy_id)
        seen << deploy_id
        deploy = store.deploy(deploy_id)
        break if deploy.nil? || deploy["previous_retired"]
        found << deploy["previous_digest"]
        deploy_id = Deployer.previous_id(store, deploy)
      end
      found.compact.uniq
    end

    # Every digest of the app that delete_unused keeps, as of the app
    # given: the hourly pass hands a worker only the others
    # (Jobs#prune_images). delete_unused reads the app again and decides.
    def held_digests(deps, app)
      latest = app["latest_grant_id"] && deps.store.grant(app["latest_grant_id"])
      pending = latest && may_go_live?(deps, latest, latest["image_digest"]) ? latest["image_digest"] : nil
      ([app["live_digest"], pending] + restorable_digests(deps.store, app)).compact.uniq
    end

    # The digests the hourly figures found in the app's repository beside
    # the ones held (HA-29), each deleted through delete_unused, which
    # reads the app again: one that something may bring live by then is
    # kept. Anything that is not a digest is left out. Run by the teardown
    # worker, which is handed the digests and so never lists a repository.
    # Returns the number deleted.
    def prune(deps, app_id, digests)
      wanted = Array(digests).grep(String).select { |digest| DIGEST.match?(digest) }.uniq
      deleted = wanted.count { |digest| delete_unused(deps, app_id, digest) == :deleted }
      deps.log.call({ "event" => "images_pruned", "app_id" => app_id, "deleted" => deleted }) if deleted.positive?
      deleted
    end

    # A revoked grant (a Waive) can no longer switch (Store#switch!).
    def may_go_live?(deps, grant, digest)
      return false unless grant["image_digest"] == digest && grant["revoked"] != true
      unless grant["deploy_id"]
        return deps.now <= Time.iso8601(grant["expires_at"]) + GRANT_MARGIN
      end
      deploy = deps.store.deploy(grant["deploy_id"])
      deploy.nil? || Store::UNFINISHED.include?(deploy["state"])
    end
  end
end
