module Hosting
  # The edge's copy of the name table (gate 1; ADR 0030, Routing and the
  # gate). CloudFront's viewer function reads an app's name from a key
  # value store and, when the name is there, serves the request from the
  # sites bucket under the prefix it holds, through CloudFront's cache;
  # anything else goes to the router. A name is there only while its entry
  # is live, static, shared, of an active account and not made private by
  # an admin.
  #
  # Every write of a name entry (Store#update_name, Store#write_share)
  # syncs the edge from the entry as it was and as written. It publishes when the new entry is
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
    # location, with a margin: a site's previous files go only after two
    # looks this far apart found the store not naming them (delete_retired).
    SETTLE = 60
    # Looks at the key value store, a pause of SETTLE apart, before
    # delete_retired leaves a site's previous files for later.
    RETIRE_LOOKS = 4
    # The fence every write of the key value store is held to. Each write
    # names the store's ETag, which any write changes, and is checked
    # against the name entry after that ETag is read: the entry must still
    # be publishable with the prefix written (publish). A withdrawal and a
    # retirement each change the ETag once the entry has moved
    # (Edge#invalidate), so a write that passed its check before then
    # fails on its stale ETag, and its next attempt checks the entry again
    # and stops. A completed withdrawal or retirement therefore wins over
    # every write still in flight.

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
    # the entry without a sync. reread: the entry as it is now, a strongly
    # consistent read. Returns publish's outcome, :withdrawn, or nil when
    # nothing was to be done.
    def sync(edge, old, entry, reread:, mark:, log:)
      return unless edge
      if publishable?(entry)
        publish(edge, entry, reread: reread, mark: mark, log: log)
      elsif maybe_published?(old) || maybe_published?(entry)
        withdraw(edge, entry["name"], entry[STALE] == true, mark: mark)
      end
    end

    # Every write is fenced (see above): it lands only while the entry,
    # read after the store's ETag, is publishable with this prefix. A
    # caller that read the entry earlier, such as the hourly mend,
    # publishes nothing the entry has moved away from or been withdrawn
    # from. After each attempt the entry is read again. When it is no
    # longer publishable (a Make private landed meanwhile) the name is
    # withdrawn; when its target moved, the new target is published.
    # Returns :published, :withdrawn, :failed (logged) or :unsettled.
    def publish(edge, entry, reread:, mark:, log:)
      name = entry["name"]
      ATTEMPTS.times do
        target = entry["target"]
        begin
          written = edge.put(name, target, fence: lambda {
            now = reread.call
            publishable?(now) && now["target"] == target
          }) == :written
        rescue StandardError => e
          log.call({ "event" => "edge_publish_failed", "name" => name, "error" => e.class.name })
          return :failed
        end
        entry = reread.call
        return withdraw(edge, name, !entry.nil? && entry[STALE] == true, mark: mark) unless publishable?(entry)
        return :published if written && entry["target"] == target
      end
      log.call({ "event" => "edge_publish_unsettled", "name" => name })
      :unsettled
    end

    # stale: the entry carries STALE, which a withdrawal that succeeds
    # clears. Two failures are left to the hourly reconcile: when both the
    # delete and the mark fail, a retried call no longer knows the name may
    # be at the edge; and when the read after a successful publish raises,
    # a Make private that landed meanwhile is not followed by a withdrawal.
    # Either way the site can stay at the edge until that reconcile.
    #
    # The withdrawal first changes the store's ETag (Edge#invalidate), and
    # only then deletes the name: a write of the name already past its
    # fence then fails, whether or not the name was there, and checks the
    # entry again; one that landed before is deleted.
    def withdraw(edge, name, stale, mark:)
      begin
        edge.invalidate
        edge.delete(name)
      rescue StandardError
        mark.call(true)
        raise
      end
      mark.call(false) if stale
      :withdrawn
    end

    # Deletes a site's previous files, which a redeploy or a Waive moved
    # the app away from, once no edge location can serve them. Until the
    # edge moved, a shared site's files are read through it, uncached
    # requests included, so a publish that failed must not leave the edge
    # naming files that are gone. The key value store itself is asked: the
    # files go only after two looks SETTLE apart both found it not naming
    # them under the app's name, so every edge location has had SETTLE to
    # follow it. A look that finds it naming them syncs the entry once
    # more; a look that fails counts as naming them. Before the first look
    # the store's ETag is changed (Edge#invalidate): the entry has already
    # moved away from the prefix, so a write of it still in flight fails,
    # and its next attempt's fence stops it; a write that landed before is
    # seen by the looks. If that change fails, the files are kept. Files
    # still named after RETIRE_LOOKS are kept, and false is returned for a
    # later try (the hourly sweep, after the hourly mend). With no edge (a
    # function that never writes a name entry), nothing can serve them.
    def delete_retired(deps, name, prefix)
      edge = deps.store.edge
      if edge.nil?
        deps.sites.delete_prefix(prefix)
        return true
      end
      begin
        edge.invalidate
      rescue StandardError => e
        deps.log.call({ "event" => "edge_list_failed", "name" => name, "error" => e.class.name })
        return false
      end
      clear = 0
      resynced = false
      RETIRE_LOOKS.times do |look|
        if names?(deps, edge, name, prefix)
          clear = 0
          resync(deps, name) unless resynced
          resynced = true
        else
          clear += 1
          if clear == 2
            deps.sites.delete_prefix(prefix)
            return true
          end
        end
        deps.sleeper.call(SETTLE) if look < RETIRE_LOOKS - 1
      end
      false
    end

    def names?(deps, edge, name, prefix)
      edge.list[name] == prefix
    rescue StandardError => e
      deps.log.call({ "event" => "edge_list_failed", "name" => name, "error" => e.class.name })
      true
    end

    def resync(deps, name)
      deps.store.resync_edge(name)
    rescue StandardError => e
      deps.log.call({ "event" => "edge_publish_failed", "name" => name, "error" => e.class.name })
    end

    # Makes the whole edge match the name table: finds what is missing,
    # moved or should not be there from a scan of the table (entries) and
    # a list of the edge, then mends each such name from its entry as it is
    # now (resync, Store#resync_edge), so nothing is published from the
    # scan itself. Counts only what was done; a name whose mend failed is
    # counted as failed, and after the rest the call raises, so the hourly
    # job's failure alarm sees it.
    def reconcile(edge, entries, resync:)
      wanted = entries.select { |entry| publishable?(entry) }.to_h { |entry| [entry["name"], entry["target"]] }
      held = edge.list
      amiss = (held.keys - wanted.keys) + wanted.keys.reject { |name| held[name] == wanted[name] }
      outcomes = amiss.map do |name|
        resync.call(name)
      rescue StandardError
        :failed
      end
      failed = outcomes.count { |outcome| %i[failed unsettled].include?(outcome) }
      raise "the edge mend failed for #{failed} of #{amiss.length} names" if failed.positive?
      { "withdrawn" => outcomes.count(:withdrawn), "published" => outcomes.count(:published) }
    end
  end
end
