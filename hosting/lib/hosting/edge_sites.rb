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
  # entry as written. A withdrawal that fails raises, so the call that made
  # the app private fails and is tried again; a publish that fails is
  # logged and the site stays on the router, uncached. The hourly figures
  # reconcile the whole store with the name table, which mends either.
  # While the budget's stop holds, nothing is published (Store#stopped?).
  module EdgeSites
    module_function

    def publishable?(entry)
      !entry.nil? && entry["state"] == "live" && entry["kind"] == "static" && entry["shared"] == true &&
        entry["account_state"] == "active" && entry["admin_private"] != true &&
        entry["target"].is_a?(String) && !entry["target"].empty?
    end

    # Makes the edge match one entry. After a publish the entry is read
    # again, so a Share that raced a Make private never leaves the site out.
    def sync(edge, entry, reread:, stopped:, log:)
      return unless edge
      if publishable?(entry) && !stopped.call
        begin
          edge.put(entry["name"], entry["target"])
        rescue StandardError => e
          log.call({ "event" => "edge_publish_failed", "name" => entry["name"], "error" => e.class.name })
          return
        end
        edge.delete(entry["name"]) unless publishable?(reread.call)
      elsif entry["kind"] == "static"
        # Only a static site is ever at the edge.
        edge.delete(entry["name"])
      end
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
