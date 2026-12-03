module Leverage
  # The one place the server reads what a provider is (PRD FR-060, FR-061,
  # FR-063; ADR 0022): its group and kind from the registry's
  # credential_providers, whether it carries out work, whether it allows a
  # single login and its display name from its provider descriptor
  # (contract/providers/<provider>.json), and what its harness can do from
  # the harness descriptor that accepts it (contract/harnesses/<harness>.json).
  # No other server code names a provider (scripts/check_provider_ids.py).
  #
  # Every check on a credential's kind asks one of three questions (FR-061):
  # is it a login (login?), does it carry out work (runs_work?), or how does
  # its harness run (installs_tool?, cannot_review?). Only the second
  # changes when a token carries out work.
  #
  # The files are read once for each registry Contract has loaded, so a
  # test that points Contract.root at a made-up copy is answered from it.
  module Providers
    # The facts read from one contract root.
    Table = Data.define(:registry, :entries, :descriptors, :harnesses, :harness_of)

    @mutex = Mutex.new
    @table = nil

    class << self
      # Every provider the registry lists, in registry order.
      def names = table.entries.keys

      def known?(provider) = table.entries.key?(provider)

      # The provider group of a credential_providers value: a login and an
      # API token of one vendor are one group, OpenRouter is its own. A
      # provider the registry does not list is its own group.
      def group(provider)
        table.entries[provider]&.fetch("provider_group") || provider
      end

      # The provider group, for a caller to which an unknown provider is an
      # error (the in-memory gating stand-in).
      def group!(provider)
        entry = table.entries[provider]
        raise ArgumentError, "unknown provider #{provider.inspect}" unless entry

        entry.fetch("provider_group")
      end

      # The credential kind the registry gives the provider ("login" or
      # "api_token"); nil for one it does not list.
      def kind(provider) = table.entries[provider]&.fetch("kind")

      # Is it a login: Sign in again, the handoff order and the
      # single-login rule ask this, and keep their meaning when tokens run.
      def login?(provider) = kind(provider) == "login"

      # Does it carry out work: its descriptor's runs_work. Who can take over
      # the work, a seat's credential and the reports on a running
      # credential ask this.
      def runs_work?(provider) = descriptor(provider)&.fetch("runs_work") == true

      # The providers that carry out work, in registry order.
      def working = names.select { |provider| runs_work?(provider) }

      # The providers whose credentials a seat's run can be placed on: they
      # carry out work and one harness accepts them (a token's by its wire
      # family, ADR 0024 item 5).
      def runnable = working.reject { |provider| harness_for(provider).nil? }

      # Whether a workspace holds at most one login of the provider (its
      # tool has one sign-in for the whole Mac).
      def single_login?(provider) = descriptor(provider)&.fetch("single_login") == true

      # The name the owner sees ("Gemini", "Claude API"); nil for a provider
      # the registry does not list.
      def display_name(provider) = descriptor(provider)&.fetch("display_name")

      # The harness that carries out a credential's work: for a login, the
      # one whose descriptor accepts it; for a token, the one whose accepted
      # wire families meet the provider's api.wire_families (ADR 0024 item
      # 5). nil for a provider none accepts, or more than one would.
      def harness_for(provider) = table.harness_of[provider]

      # The request and reply formats a token provider's chat endpoint
      # speaks (api.wire_families); empty for a login, a token provider whose
      # endpoint is not recorded, or an unknown provider.
      def wire_families(provider) = descriptor(provider)&.dig("api", "wire_families") || []

      # A harness's can_review fact. Raises KeyError for an unknown harness.
      def can_review?(harness) = table.harnesses.fetch(harness).fetch("can_review") == true

      # A harness's can_act fact: whether it can carry out an approved
      # outward action (FR-072). Raises KeyError for an unknown harness.
      def can_act?(harness) = table.harnesses.fetch(harness).fetch("can_act") == true

      # A harness's can_run_commands fact: whether a build on it can run
      # the commands its criteria are checked with (FR-072). Raises KeyError
      # for an unknown harness.
      def can_run_commands?(harness) = table.harnesses.fetch(harness).fetch("can_run_commands") == true

      # Whether the harness a credential of the provider runs on cannot
      # review (FR-063: Antigravity's, not a rule about Gemini). False for a
      # provider no harness accepts, which runs no review anyway.
      def cannot_review?(provider)
        harness = harness_for(provider)
        !harness.nil? && !can_review?(harness)
      end

      # Whether the provider's harness can carry out an approved outward
      # action; false for a provider no harness accepts (FR-072).
      def acts?(provider)
        harness = harness_for(provider)
        !harness.nil? && can_act?(harness)
      end

      # Whether the provider's harness can run commands; false for a
      # provider no harness accepts (FR-072).
      def runs_commands?(provider)
        harness = harness_for(provider)
        !harness.nil? && can_run_commands?(harness)
      end

      # How the reference runner isolates a mention reply or a
      # recommendation on a harness (FR-131): "verified" when its file and
      # shell tools can be turned off with recorded evidence, "best_effort"
      # when the owner accepts what its tool offers instead (owner's
      # decision of 2026-12-03, unverified), or nil when it runs neither.
      # Raises KeyError for an unknown harness.
      def reply_isolation_of(harness)
        descriptor = table.harnesses.fetch(harness)
        if descriptor.fetch("can_disable_file_and_shell_tools") == true then "verified"
        elsif descriptor.fetch("best_effort_isolation") == true then "best_effort"
        end
      end

      # The reply isolation of the provider's harness; nil for a provider
      # no harness accepts.
      def reply_isolation(provider)
        harness = harness_for(provider)
        harness && reply_isolation_of(harness)
      end

      # Whether a seat may run a mention reply or a recommendation (FR-131,
      # FR-139): a seat that connects on its own answers through its own
      # client; a seat the app runs only on a harness with reply isolation.
      def may_reply?(seat)
        seat.credential_id.nil? || !reply_isolation(seat_review_provider(seat)).nil?
      end

      # Whether a seat's reply runs with a flag meant to restrict its tools
      # (FR-131): its harness's reply_restricts_tools. A seat that connects on
      # its own answers in its own client and runs nothing Leverage starts,
      # so it counts as restricted here; Antigravity's reply does not.
      def reply_restricts_tools?(seat)
        return true if seat.credential_id.nil?

        harness = harness_for(seat_review_provider(seat))
        !harness.nil? && table.harnesses.fetch(harness).fetch("reply_restricts_tools") == true
      end

      # Whether the provider has a tool to install: a command-line harness
      # accepts it.
      def installs_tool?(provider)
        harness = harness_for(provider)
        !harness.nil? && table.harnesses.fetch(harness).fetch("runtime") == "cli_tool"
      end

      # The provider of the account a seat's review would run on, as a
      # claim asks it (Eligibility, milestone 4 plan RD-50): a seat that
      # connects on its own reviews on its own provider; a seat the app runs
      # on its run's credential, or its own provider when that is gone.
      def seat_review_provider(seat)
        return seat.provider unless seat.credential_id

        Credential.find_by(id: SeatRuns.run_credential_id(seat), workspace_id: seat.workspace_id)&.provider || seat.provider
      end

      # The same question as the provider rule asks it (Rules::ProviderRule,
      # RD-50): the provider of the run's credential whenever the seat names
      # one, else the seat's own provider.
      def run_review_provider(seat)
        credential_id = SeatRuns.run_credential_id(seat)
        return seat.provider unless credential_id

        Credential.where(workspace_id: seat.workspace_id, id: credential_id).pick(:provider) || seat.provider
      end

      private

      def descriptor(provider) = table.descriptors[provider]

      def table
        registry = Contract.registry
        current = @table
        return current if current&.registry.equal?(registry)

        @mutex.synchronize do
          @table = read(registry, Contract.root) unless @table&.registry.equal?(registry)
          @table
        end
      end

      def read(registry, root)
        entries = registry.fetch("credential_providers").to_h { |entry| [ entry.fetch("provider"), entry ] }
        descriptors = entries.keys.to_h { |provider| [ provider, Contract.load("providers/#{provider}.json") ] }
        harnesses = Dir.glob(root.join("harnesses", "*.json")).sort.to_h do |path|
          [ File.basename(path, ".json"), Contract.load("harnesses/#{File.basename(path)}") ]
        end
        Table.new(registry: registry, entries: entries.freeze, descriptors: descriptors.freeze, harnesses: harnesses.freeze,
          harness_of: harness_of(descriptors, harnesses).freeze)
      end

      # Each provider that exactly one harness accepts, by login or by a
      # shared wire family, with that harness's name.
      def harness_of(descriptors, harnesses)
        descriptors.each_with_object({}) do |(provider, descriptor), map|
          families = descriptor.dig("api", "wire_families") || []
          accepting = harnesses.select do |_, harness|
            harness.dig("accepts", "logins").include?(provider) ||
              harness.dig("accepts", "api_token_wire_families").intersect?(families)
          end
          map[provider] = accepting.keys.first if accepting.size == 1
        end
      end
    end
  end
end
