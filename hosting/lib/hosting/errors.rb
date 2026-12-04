module Hosting
  # A refusal with the status and code of docs/hosted-apps/hosting-api.md,
  # "Error codes". The message is plain words for logs.
  class Error < StandardError
    attr_reader :status, :code, :headers

    def initialize(status, code, message = nil, headers: {})
      @status = status
      @code = code
      @headers = headers
      super(message || code.tr("_", " "))
    end

    def body
      { "error" => { "code" => code, "message" => status >= 500 ? "The hosting service could not do this." : message } }
    end
  end

  # A conditional write whose condition did not hold. failed: in a
  # transaction, the places of the writes whose condition failed.
  class ConditionFailed < StandardError
    attr_reader :failed

    def initialize(message = "the condition did not hold", failed: [])
      @failed = failed
      super(message)
    end
  end

  # A transaction that met another on the same items: worth trying again.
  class Busy < StandardError; end

  # An app record of a format this release does not work on
  # (Store::FORMAT): none, as a release before ADR 0035 wrote it, or a
  # newer one. Nothing is done with it.
  class UnsupportedFormat < StandardError; end

  # A removal that cannot end yet: a site unpacker of the app may still be
  # writing (Remover#clear_site). The app stays removing, and the next run
  # of the removal goes on.
  class RemovalUnfinished < StandardError; end

  # An invoke the router or the deployer stopped waiting for.
  class InvokeTimeout < StandardError; end

  # An invoke Lambda refused for want of concurrency: it never ran. A kind
  # of InvokeTimeout, as the router answers both alike (HA-17); the deploy
  # worker logs which it was (Deployer#unpack_site).
  class InvokeThrottled < InvokeTimeout; end

  # A function, or a version of it, that Lambda does not have (its
  # ResourceNotFoundException): deleted, or never made. The router reads
  # the route again (Router#call); a deploy never puts it back.
  class VersionNotFound < StandardError; end

  # Lambda answered a function's or a version's configuration without
  # its environment, with Environment.Error instead (it could not read
  # it). Never taken for an environment without variables: whoever asked
  # stops (DatabaseUse).
  class EnvironmentUnreadable < StandardError; end

  # The version that serves an app changed each time its versions'
  # credentials were read (DatabaseUse): whoever asked stops.
  class ConsumersChanged < StandardError; end

  # A deploy's switch that would have begun after the deploy's deadline
  # (Deployer::DEADLINE): nothing was written (Store#switch!).
  class PastDeadline < StandardError; end

  # A publication whose function changed after its own update and before
  # its version (another deploy's update of the same function): Lambda
  # made no version (Functions#publish).
  class PublishConflict < StandardError; end

  # A second delivery of the deploy worker that met the first one's
  # publication (Deployer#record_version): it stops without touching the
  # deploy, which the first delivery goes on with.
  class DuplicateWorker < StandardError; end

  # A deploy step that cannot go on; code is a failure code of the deploy
  # object.
  class DeployFailure < StandardError
    attr_reader :code

    def initialize(code, message = nil)
      @code = code
      super(message || code.tr("_", " "))
    end
  end
end
