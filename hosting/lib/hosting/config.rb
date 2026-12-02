module Hosting
  # The settings each function reads from its environment
  # (infra/hosted-apps/service.yaml sets them).
  Config = Struct.new(
    :apps_domain, :abuse_address, :accounts_url, :deploy_function_name, :teardown_function_name, :unpack_function_name,
    :app_role_arn, :app_subnet_ids, :app_security_group_id, :cluster_endpoint,
    :receipt_keys, :accounts_web_role_arn, :accounts_worker_role_arn, :hosting_token_keys,
    keyword_init: true
  ) do
    def self.from_env(env = ENV)
      new(
        apps_domain: env["APPS_DOMAIN"],
        abuse_address: env["ABUSE_ADDRESS"],
        accounts_url: env["ACCOUNTS_URL"],
        deploy_function_name: env["DEPLOY_FUNCTION_NAME"],
        teardown_function_name: env["TEARDOWN_FUNCTION_NAME"],
        unpack_function_name: env["UNPACK_FUNCTION_NAME"],
        app_role_arn: env["APP_ROLE_ARN"],
        app_subnet_ids: env["APP_SUBNET_IDS"].to_s.split(",").map(&:strip).reject(&:empty?),
        app_security_group_id: env["APP_SECURITY_GROUP_ID"],
        cluster_endpoint: env["CLUSTER_ENDPOINT"],
        receipt_keys: env["RECEIPT_KEYS"] ? JSON.parse(env["RECEIPT_KEYS"]) : [],
        accounts_web_role_arn: env["ACCOUNTS_WEB_ROLE_ARN"],
        accounts_worker_role_arn: env["ACCOUNTS_WORKER_ROLE_ARN"],
        # The account service's hosting token public keys, at most two
        # (hosting-api.md, "Mac calls"). With none, every call that needs a
        # token answers 503 unavailable.
        hosting_token_keys: env["HOSTING_TOKEN_KEYS"] ? JSON.parse(env["HOSTING_TOKEN_KEYS"]) : []
      )
    end

    def current_key
      receipt_keys.find { |key| key["status"] == "current" } or raise "RECEIPT_KEYS names no current key"
    end

    def address(name)
      "https://#{name}.#{apps_domain}"
    end
  end

  # What the domain code is given: the store, the adapters, the clock and
  # the settings. Tests build it from fakes (test/support/world.rb).
  Deps = Struct.new(
    :config, :store, :accounts, :registry, :functions, :database, :signer, :sites,
    :logs, :metrics, :log, :clock, :random, :sleeper,
    keyword_init: true
  ) do
    def now
      clock.call
    end
  end

  module Time3339
    module_function

    def format(time)
      time.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end
  end
end
