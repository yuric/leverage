# An admin's rename of an app (FR-206, HA-28; hosting-api.md, "Rename an
# app"), written once the change is recorded and tried at once from the web
# task. While the app is busy or the hosting service cannot answer, the
# worker delivers it, with backoff and no sooner than Retry-After asks,
# until the hosting service renames the app or refuses the rename for good.
# rename_id is kept for every try, so the app is renamed once.
class HostingRename < ApplicationRecord
  # Writes the rename, or keeps the one already written with this ID (a
  # repeated submission). The prefix is the hosting service's to judge.
  def self.queue(app_id, prefix, rename_id)
    now = Time.current
    insert_all([{ app_id: app_id, prefix: prefix.to_s[0, 42], rename_id: rename_id, available_at: now, created_at: now }],
      unique_by: :rename_id)
  end

  # The web task's try: [:renamed, app], [:refused, code] or [:later,
  # reason]. A rename the worker holds at the moment is left to it.
  def self.deliver_now(rename_id, admin)
    transaction do
      rename = where(rename_id: rename_id).lock("FOR UPDATE SKIP LOCKED").first
      next [:later, "delivering"] unless rename

      rename.deliver(admin)
    end
  end

  def self.deliver_next
    admin = Hosting::Admin.client
    return false unless admin

    transaction do
      rename = where("available_at <= ?", Time.current).order(:available_at, :id).lock("FOR UPDATE SKIP LOCKED").first
      next false unless rename

      rename.deliver(admin)
      true
    end
  end

  # Gone once the hosting service has renamed the app or refused for good;
  # tried again later otherwise.
  def deliver(admin)
    outcome, detail = admin.rename(app_id, prefix, rename_id)
    case outcome
    when :renamed then destroy!
    when :refused
      Rails.logger.warn("Hosting rename of #{app_id} refused (#{detail}); dropped")
      destroy!
    else
      retry_later(detail)
    end
    [outcome, detail]
  rescue Hosting::Unavailable => error
    retry_later(nil)
    [:later, error.class.name]
  end

  private

  def retry_later(retry_after)
    wait = [HostingRequest.backoff(attempts), retry_after.to_i].max
    update!(attempts: attempts + 1, available_at: wait.seconds.from_now)
  end
end
