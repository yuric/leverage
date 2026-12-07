module Hosting
  # Renaming a live app, by its owner from the Mac or by an admin from the
  # admin page (HA-28; hosting-api.md, "Rename a task's app" and "Rename an
  # app"). The new name is the prefix the person typed, a hyphen and four
  # random characters (Ids.app_name), so it is never a reserved name and is
  # never one any app had (Store#rename! writes it only if absent). The
  # old name is retired and never answered or given out again.
  class Renaming
    # Reads of the app, each followed by one rename transaction, before
    # the call is answered unavailable: a transaction is refused when the
    # app, its name entry or its account changed after the read, or when
    # the drawn name is taken.
    TRIES = 3
    BUSY_RETRY = "1".freeze

    def initialize(deps)
      @deps = deps
      @store = deps.store
    end

    # The owner's rename. sequence: the Leverage API's change sequence of
    # this rename, from Share's sequence space (FR-187). A rename whose
    # sequence the app has already applied, or one older than that,
    # changes nothing and answers the app as it is: a retry never draws a
    # second name, and an older rename that arrives late never lands. A
    # sequence the app applied with another prefix is no retry
    # (rename_mismatch).
    def owner(app, prefix, sequence)
      run(app, prefix, by: "owner", owner: true, sequence: sequence) do |current|
        applied = current[Store::RENAME_SEQUENCE]
        made?(current, Store::RENAME_SEQUENCE, sequence, prefix) || (applied.is_a?(Numeric) && applied >= sequence)
      end
    end

    # An admin's rename. rename_id: the account service's ID of this
    # rename; a rename the app has had with the same ID, its last or an
    # earlier one, is answered with the app as it is, so a repeated
    # submission never draws a second name. An ID the app had with
    # another prefix is no retry (rename_mismatch). allow_brand: the admin
    # allowed a brand in the prefix, so a draw is not refused for it.
    def admin(app, prefix, rename_id, allow_brand: false)
      run(app, prefix, by: "admin", owner: false, rename_id: rename_id, allow_brand: allow_brand) do |current|
        made?(current, Store::RENAME_ID, rename_id, prefix)
      end
    end

    private

    def run(app, prefix, by:, owner:, sequence: nil, rename_id: nil, allow_brand: false, &applied)
      TRIES.times do
        if applied.call(app)
          @store.resync_rename(app)
          return app
        end
        refuse!(app, owner)
        entry = @store.name(app["name"])
        raise Error.new(503, "unavailable", "the app has no name entry", headers: { "retry-after" => BUSY_RETRY }) unless entry
        name = Ids.app_name(prefix, @deps.random, check_words: true, allow_brand: allow_brand)
        renamed = @store.rename!(app, entry, name, by: by, owner: owner, sequence: sequence, rename_id: rename_id,
                                                  allow_brand: allow_brand)
        raise Error.new(409, "app_busy") if renamed == :busy
        return renamed
      rescue ConditionFailed, Busy
        app = @store.app(app["app_id"]) or raise Error.new(404, "not_found")
      end
      raise Error.new(503, "unavailable", "the app kept changing while it was renamed", headers: { "retry-after" => BUSY_RETRY })
    end

    # Whether the app had a rename with this retry key, from the keys it
    # keeps (Store::RENAME_KEYS); rename_mismatch when that rename gave a
    # name of another prefix.
    def made?(app, attr, value, prefix)
      made = (app[Store::RENAME_KEYS] || []).find { |key| key[attr] == value } or return false
      return true if Ids.prefix_of(made["name"]) == prefix
      raise Error.new(409, "rename_mismatch", "this rename's #{attr} was used with another prefix")
    end

    def refuse!(app, owner)
      raise Error.new(409, "app_removed") if %w[removing removed].include?(app["state"])
      raise Error.new(409, "app_not_live") unless app["state"] == "live"
      raise Error.new(409, "rename_limit_reached") if app[Store::RENAMES].to_i >= Store::RENAME_LIMIT
      raise Error.new(409, "admin_private") if owner && (app["admin_private"] == true || @store.admin_hold?(app["account_id"]))
      case @store.account(app["account_id"])["state"]
      when "disabled" then raise Error.new(403, "account_locked")
      when "tearing_down", "torn_down" then raise Error.new(403, "account_deleted")
      end
    end
  end
end
