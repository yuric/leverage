module Hosting
  # The edge's copy of the name table (gate 1; ADR 0030, Routing and the
  # gate). CloudFront's viewer function reads an app's name from a key
  # value store and, when the name is there, serves the request from the
  # sites bucket under the prefix it holds, through CloudFront's cache;
  # anything else goes to the router. A name is there only while its entry
  # is live, static, shared, of an active account and not made private by
  # an admin.
  #
  # Every write of a name entry (Store#update_name) syncs the edge from the
  # entry as it was and as written. It publishes when the new entry is
  # publishable, and withdraws only when the old one was, or when an
  # earlier withdrawal of the name failed: a write that cannot have
  # changed the edge, such as a private deploy, or Lock or Make private of
  # an app that was not shared, makes no call to the key value store. A
  # withdrawal that fails marks the entry (STALE) and raises, so the call
  # that made the app private fails and, tried again, withdraws it; a
  # publish that fails is logged and the site stays on the router,
  # uncached. The hourly figures reconcile the whole store with the name
  # table, which mends either. While the budget's stop holds, nothing is
  # published (Store#stopped?).
  module EdgeSites
    # Set on a name entry whose withdrawal failed, until one succeeds.
    STALE = "edge_withdrawal_pending".freeze
    # Publishes of one sync before it leaves the rest to the hourly mend.
    ATTEMPTS = 5

    module_function

    def publishable?(entry)
      !entry.nil? && entry["state"] == "live" && entry["kind"] == "static" && entry["shared"] == true &&
        entry["account_state"] == "active" && entry["admin_private"] != true &&
        entry["target"].is_a?(String) && !entry["target"].empty?
    end

    # Whether the edge may hold the entry's name.
    def maybe_published?(entry)
      publishable?(entry) || (!entry.nil? && entry[STALE] == true)
    end

    # Makes the edge match one entry, from its versions before (old) and
    # after (entry) the write. mark: sets (true) or clears (false) STALE on
    # the entry without a sync.
    def sync(edge, old, entry, reread:, stopped:, mark:, log:)
      return unless edge
      if publishable?(entry) && !stopped.call
        publish(edge, entry, reread: reread, mark: mark, log: log)
      elsif maybe_published?(old) || maybe_published?(entry)
        withdraw(edge, entry["name"], entry[STALE] == true, mark: mark)
      end
    end

    # After each publish the entry is read again. When it is no longer
    # publishable (a Make private landed meanwhile) the name is withdrawn;
    # when its target moved (a redeploy switched it, and this publish of
    # the old prefix landed after the redeploy's own), the new target is
    # published.
    def publish(edge, entry, reread:, mark:, log:)
      name = entry["name"]
      ATTEMPTS.times do
        begin
          edge.put(entry["name"], entry["target"])
        rescue StandardError => e
          log.call({ "event" => "edge_publish_failed", "name" => entry["name"], "error" => e.class.name })
          return
        end
        published = entry["target"]
        entry = reread.call
        return withdraw(edge, name, !entry.nil? && entry[STALE] == true, mark: mark) unless publishable?(entry)
        return if entry["target"] == published
      end
      log.call({ "event" => "edge_publish_unsettled", "name" => name })
    end

    # stale: the entry carries STALE, which a withdrawal that succeeds
    # clears. Two failures are left to the hourly reconcile: when both the
    # delete and the mark fail, a retried call no longer knows the name may
    # be at the edge; and when the read after a successful publish raises,
    # a Make private that landed meanwhile is not followed by a withdrawal.
    # Either way the site can stay at the edge until that reconcile.
    def withdraw(edge, name, stale, mark:)
      begin
        edge.delete(name)
      rescue StandardError
        mark.call(true)
        raise
      end
      mark.call(false) if stale
    end

    # Makes the whole edge match the name table: publishes what is missing
    # or moved, withdraws what should not be there. Returns the changes.
    def reconcile(edge, entries)
      wanted = entries.select { |entry| publishable?(entry) }.to_h { |entry| [entry["name"], entry["target"]] }
      held = edge.list
      (held.keys - wanted.keys).each { |name| edge.delete(name) }
      wanted.each { |name, prefix| edge.put(name, prefix) unless held[name] == prefix }
      { "withdrawn" => (held.keys - wanted.keys).length, "published" => wanted.count { |name, prefix| held[name] != prefix } }
    end
  end
end
