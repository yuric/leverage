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
  # table, which mends either. The budget's stop leaves the edge alone:
  # live apps keep serving (HA-13).
  module EdgeSites
    # Set on a name entry whose withdrawal failed, until one succeeds.
    STALE = "edge_withdrawal_pending".freeze
    # Publishes of one sync before it leaves the rest to the hourly mend.
    ATTEMPTS = 5
    # Seconds a change of the key value store takes to reach every edge
    # location, with a margin: a site's previous files go only this long
    # after the edge stopped naming them (delete_retired).
    SETTLE = 60
    # Looks at whether the edge still names a site's previous files, a
    # pause of SETTLE apart, before delete_retired leaves them for later.
    RETIRE_LOOKS = 3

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
    # touch and record note on the entry when the edge changes (Store,
    # edge_notes): touch before a change, record(target) after one
    # succeeded, nil for a withdrawal.
    def sync(edge, old, entry, reread:, mark:, log:, touch: -> {}, record: ->(_target) {})
      return unless edge
      if publishable?(entry)
        publish(edge, entry, reread: reread, mark: mark, log: log, touch: touch, record: record)
      elsif maybe_published?(old) || maybe_published?(entry)
        withdraw(edge, entry["name"], entry[STALE] == true, mark: mark, touch: touch, record: record)
      end
    end

    # After each publish the entry is read again. When it is no longer
    # publishable (a Make private landed meanwhile) the name is withdrawn;
    # when its target moved (a redeploy switched it, and this publish of
    # the old prefix landed after the redeploy's own), the new target is
    # published.
    def publish(edge, entry, reread:, mark:, log:, touch: -> {}, record: ->(_target) {})
      name = entry["name"]
      ATTEMPTS.times do
        begin
          touch.call
          edge.put(entry["name"], entry["target"])
        rescue StandardError => e
          log.call({ "event" => "edge_publish_failed", "name" => entry["name"], "error" => e.class.name })
          return
        end
        record.call(entry["target"])
        published = entry["target"]
        entry = reread.call
        unless publishable?(entry)
          return withdraw(edge, name, !entry.nil? && entry[STALE] == true, mark: mark, touch: touch, record: record)
        end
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
    def withdraw(edge, name, stale, mark:, touch: -> {}, record: ->(_target) {})
      begin
        touch.call
        edge.delete(name)
      rescue StandardError
        mark.call(true)
        raise
      end
      record.call(nil)
      mark.call(false) if stale
    end

    # Deletes a site's previous files, which a redeploy or a Waive moved
    # the app away from, once no edge location can serve them
    # (Store#edge_released?). Until the edge moved, a shared site's files
    # are read through it, uncached requests included, so a publish that
    # failed must not leave the edge naming files that are gone. When the
    # edge still names them, the entry is synced once more; files it still
    # names after RETIRE_LOOKS are kept, and false is returned for a later
    # try (the hourly sweep, after the hourly mend).
    def delete_retired(deps, name, prefix)
      RETIRE_LOOKS.times do |look|
        if deps.store.edge_released?(name, prefix)
          deps.sites.delete_prefix(prefix)
          return true
        end
        resync(deps, name) if look.zero?
        deps.sleeper.call(SETTLE) if look < RETIRE_LOOKS - 1
      end
      false
    end

    def resync(deps, name)
      deps.store.resync_edge(name)
    rescue StandardError => e
      deps.log.call({ "event" => "edge_publish_failed", "name" => name, "error" => e.class.name })
    end

    # Makes the whole edge match the name table: publishes what is missing
    # or moved, withdraws what should not be there. Returns the changes.
    # notes: name -> {touch:, record:}, as sync takes them.
    def reconcile(edge, entries, notes: ->(_name) { {} })
      wanted = entries.select { |entry| publishable?(entry) }.to_h { |entry| [entry["name"], entry["target"]] }
      held = edge.list
      change = lambda do |name, target|
        note = notes.call(name)
        note[:touch]&.call
        target ? edge.put(name, target) : edge.delete(name)
        note[:record]&.call(target)
      end
      (held.keys - wanted.keys).each { |name| change.call(name, nil) }
      wanted.each { |name, prefix| change.call(name, prefix) unless held[name] == prefix }
      { "withdrawn" => (held.keys - wanted.keys).length, "published" => wanted.count { |name, prefix| held[name] != prefix } }
    end
  end
end
