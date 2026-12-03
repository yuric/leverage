module Hosting
  # Deletes an image of an app only while nothing may still bring it live
  # (ADR 0030, Pushing and images). A redeploy's cleanup and a Waive delete
  # an image some time after they decided to; meanwhile a new grant may
  # name the same digest again (A, then B, then A once more), and a deploy
  # of it would find its image gone, or publish a version whose image goes
  # afterwards. So an image is deleted only when it is not the live one and
  # the app's newest grant cannot bring it live: that grant names another
  # digest, its deploy has ended, or it has none and can no longer start
  # one. The deletion is marked first, in one transaction with a check that
  # the newest grant is still the one read and the app is not live on the
  # digest; a grant for the digest is refused while the mark is there
  # (Store#take_latest_grant). Either the grant comes first and the mark is
  # refused, or the mark comes first and the grant waits for the delete.
  module Images
    # A grant with no deploy may still start one until it expires; this
    # covers the clocks of two functions.
    GRANT_MARGIN = 60

    module_function

    # Returns true when the image was deleted, false when it was kept.
    def delete_unused(deps, app_id, digest)
      store = deps.store
      app = store.app(app_id)
      return false if app.nil? || app["live_digest"] == digest
      latest = app["latest_grant_id"] && store.grant(app["latest_grant_id"])
      return false if latest && may_go_live?(deps, latest, digest)
      store.begin_image_delete(app_id, digest, app["latest_grant_id"])
      begin
        deps.registry.delete_image(app_id, digest)
      ensure
        store.end_image_delete(app_id, digest)
      end
      true
    rescue ConditionFailed
      false
    end

    def may_go_live?(deps, grant, digest)
      return false unless grant["image_digest"] == digest
      unless grant["deploy_id"]
        return deps.now <= Time.iso8601(grant["expires_at"]) + GRANT_MARGIN
      end
      deploy = deps.store.deploy(grant["deploy_id"])
      deploy.nil? || Store::UNFINISHED.include?(deploy["state"])
    end
  end
end
