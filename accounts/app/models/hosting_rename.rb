# An admin's rename of an app (FR-206, HA-28; hosting-api.md, "Rename an
# app"). One row per app: the rename waiting for the hosting service, or the
# last one's outcome, which the app's admin page shows. Written once the
# change is recorded and tried at once from the web task; while the app is
# busy, the hosting service cannot answer or forbids the call, the worker
# sends it again with the same rename_id, with backoff and no sooner than
# Retry-After asks, until the app is renamed, the rename is refused, the
# app has been renamed since it was asked for (superseded), or it has
# waited GIVE_UP_AFTER (gave_up).
class HostingRename < ApplicationRecord
  # The line report_backlog writes. It is logged, not alarmed: a rename
  # that cannot be sent is given up after GIVE_UP_AFTER and shown on the
  # app's admin page.
  BACKLOG_METRIC = "hosting_rename_oldest_seconds".freeze
  # How long a rename may wait for the hosting service before it is given
  # up: long enough for a deploy to end and an outage to pass.
  GIVE_UP_AFTER = 24.hours
  # The longest prefix the hosting service takes (HA-28).
  PREFIX_LIMIT = 42

  scope :pending, -> { where(state: "pending") }

  # The rename to write for this submission, under the app's row lock:
  # [:resubmitted, row] for a rename_id already written (a repeated
  # submission, neither recorded nor written again), [:waiting, row] while
  # another rename of the app waits, or [:queued, row], having replaced the
  # app's last outcome. The block runs before the write, in its
  # transaction: the caller records the change there (FR-103). allow_brand:
  # the admin allowed a part of the prefix to start with a brand (HA-28).
  def self.queue(app_id, prefix, rename_id, from_name, allow_brand: false)
    transaction do
      if (same = find_by(rename_id: rename_id))
        next [:resubmitted, same]
      end
      row = lock.find_by(app_id: app_id)
      next [:waiting, row] if row&.state == "pending"

      yield
      row ||= new(app_id: app_id)
      row.update!(rename_id: rename_id, prefix: prefix, from_name: from_name, allow_brand: allow_brand, state: "pending",
        outcome: nil, last_error: nil, attempts: 0, available_at: Time.current, created_at: Time.current, finished_at: nil)
      [:queued, row]
    end
  rescue ActiveRecord::RecordNotUnique
    # Another submission for the app, or of this ID, wrote first.
    retry
  end

  # The web task's try of a waiting rename: [:renamed, name], [:refused,
  # code], [:superseded, name] or [:later, reason]. One the worker holds at
  # the moment is left to it.
  def self.deliver_now(rename_id, admin)
    transaction do
      rename = pending.where(rename_id: rename_id).lock("FOR UPDATE SKIP LOCKED").first
      next [:later, "delivering"] unless rename

      rename.deliver(admin)
    end
  end

  # Nothing is sent while renaming is off here (Hosting.renames_enabled?).
  def self.deliver_next
    return false unless Hosting.renames_enabled?

    admin = Hosting::Admin.client
    return false unless admin

    transaction do
      rename = pending.where("available_at <= ?", Time.current).order(:available_at, :id).lock("FOR UPDATE SKIP LOCKED").first
      next false unless rename

      rename.deliver(admin)
      true
    end
  end

  # One JSON line with how long the oldest waiting rename has waited, in
  # whole seconds, and how many wait; the worker writes it once a minute.
  def self.report_backlog(io = $stdout)
    waiting, oldest = pending.pick(Arel.sql("COUNT(*)"), Arel.sql("MIN(created_at)"))
    wait = oldest ? [(Time.current - oldest).floor, 0].max : 0
    io.puts(JSON.generate({ metric: BACKLOG_METRIC, value: wait, pending: waiting }))
    io.flush
  end

  # The app's name the rename gives, but for its four characters.
  def target = "#{prefix}-…"

  def deliver(admin)
    return finish("gave_up", last_error) if created_at <= GIVE_UP_AFTER.ago

    app = admin.app(app_id)
    return finish("refused", "not_found") unless app
    # Renamed since it was asked for: by this rename, whose answer was
    # lost, or by another, over which this one must not land.
    if app["name"] != from_name
      return finish("done", app["name"]) if app["name"].to_s.sub(/-[a-z0-9]{4,11}\z/, "") == prefix

      return finish("superseded", app["name"])
    end

    outcome, detail = admin.rename(app_id, prefix, rename_id, allow_brand: allow_brand)
    case outcome
    when :renamed then finish("done", detail["name"])
    when :refused then finish("refused", detail)
    else retry_later(detail)
    end
  rescue Hosting::Unavailable => error
    retry_later([nil, "unavailable"])
    [:later, error.class.name]
  end

  private

  def finish(state, outcome)
    Rails.logger.warn("Hosting rename of #{app_id} #{state} (#{outcome})") unless state == "done"
    update!(state: state, outcome: outcome.to_s[0, 63].presence, finished_at: Time.current)
    [state == "done" ? :renamed : state.to_sym, outcome]
  end

  # detail: [the seconds Retry-After asks for, the error code].
  def retry_later(detail)
    retry_after, code = detail
    wait = [HostingRequest.backoff(attempts), retry_after.to_i].max
    update!(attempts: attempts + 1, available_at: wait.seconds.from_now, last_error: code.to_s[0, 63].presence)
    [:later, code]
  end
end
