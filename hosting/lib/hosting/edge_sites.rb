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
    # location, with a margin: a site's previous files go only after two
    # looks this far apart found the store not naming them (delete_retired).
    SETTLE = 60
    # Looks at the key value store, a pause of SETTLE apart, before
    # delete_retired leaves a site's previous files for later.
    RETIRE_LOOKS = 4
    # Set on a name entry by every publication before it writes the edge
    # (Store#claim_edge_publish): the epoch second until which that write
    # may still land. It is taken only while the entry names the prefix to
    # be published, so once a redeploy or a Waive moved the entry away
    # from a prefix, no new publication of it can begin; and delete_retired
    # counts no look while a claim may still land.
    CLAIM = "edge_publish_until".freeze
    # How long a publication may take from its claim to its write's
    # answer: one ETag read and one write of the key value store, each
    # tried at most a few times (aws/edge.rb).
    CLAIM_SECONDS = 30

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
    # the entry without a sync. claim: prefix -> whether the entry still
    # names it, after claiming its publication (Store#claim_edge_publish).
    def sync(edge, old, entry, reread:, mark:, log:, claim:)
      return unless edge
      if publishable?(entry)
        publish(edge, entry, reread: reread, mark: mark, log: log, claim: claim)
      elsif maybe_published?(old) || maybe_published?(entry)
        withdraw(edge, entry["name"], entry[STALE] == true, mark: mark)
      end
    end

    # Each publish of a prefix is claimed first, only while the entry still
    # names it (CLAIM): a caller that read the entry earlier, such as the
    # hourly mend, publishes nothing the entry has moved away from. After
    # each publish, or a claim refused, the entry is read again. When it is
    # no longer publishable (a Make private landed meanwhile) the name is
    # withdrawn; when its target moved (a redeploy switched it, and this
    # publish of the old prefix landed after the redeploy's own), the new
    # target is published.
    def publish(edge, entry, reread:, mark:, log:, claim:)
      name = entry["name"]
      ATTEMPTS.times do
        target = entry["target"]
        published = false
        begin
          if claim.call(target)
            edge.put(name, target)
            published = true
          end
        rescue StandardError => e
          log.call({ "event" => "edge_publish_failed", "name" => name, "error" => e.class.name })
          return
        end
        entry = reread.call
        return withdraw(edge, name, !entry.nil? && entry[STALE] == true, mark: mark) unless publishable?(entry)
        return if published && entry["target"] == target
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

    # Deletes a site's previous files, which a redeploy or a Waive moved
    # the app away from, once no edge location can serve them. Until the
    # edge moved, a shared site's files are read through it, uncached
    # requests included, so a publish that failed must not leave the edge
    # naming files that are gone. The key value store itself is asked: the
    # files go only after two looks SETTLE apart both found it not naming
    # them under the app's name, so every edge location has had SETTLE to
    # follow it. A look that finds it naming them syncs the entry once
    # more; a look that fails counts as naming them. A look while a
    # publication's claim on the entry may still land (CLAIM) does not
    # count either: that publication may have read the entry before it
    # moved, and its write could land after the files went. No claim of
    # this prefix can begin once the entry moved away from it, so the
    # first counted look comes after every write of it that could still
    # land. Files still named after RETIRE_LOOKS are kept, and false is
    # returned for a later try (the hourly sweep, after the hourly mend).
    # With no edge (a function that never writes a name entry), nothing can
    # serve them.
    def delete_retired(deps, name, prefix)
      edge = deps.store.edge
      clear = 0
      resynced = false
      RETIRE_LOOKS.times do |look|
        if edge.nil?
          deps.sites.delete_prefix(prefix)
          return true
        elsif names?(deps, edge, name, prefix)
          clear = 0
          resync(deps, name) unless resynced
          resynced = true
        elsif deps.store.edge_claimed?(name)
          clear = 0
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
    # now (resync, Store#resync_edge). The scan may be stale by then: a
    # redeploy or a Waive may have moved the entry and retired the prefix
    # the scan read, so nothing is published from the scan itself.
    # Returns the names found.
    def reconcile(edge, entries, resync:)
      wanted = entries.select { |entry| publishable?(entry) }.to_h { |entry| [entry["name"], entry["target"]] }
      held = edge.list
      withdrawn = held.keys - wanted.keys
      published = wanted.keys.reject { |name| held[name] == wanted[name] }
      (withdrawn + published).each { |name| resync.call(name) }
      { "withdrawn" => withdrawn.length, "published" => published.length }
    end
  end
end
