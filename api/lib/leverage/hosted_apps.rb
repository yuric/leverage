module Leverage
  # Hosted apps on the server (PRD FR-170 to FR-188, FR-205; api/contract
  # decisions.md, Hosted apps and its re-review): the outward action Deploy
  # a live app (kind deploy), the helper requests that carry it out
  # (snapshot_work, build_image, deploy_app, set_share, rename_app,
  # remove_app, read_app_name), the
  # three holds they open (snapshot_failed, build_unavailable,
  # deploy_failed) and what the log says about a live app.
  #
  # The helper answers a hosted request through its own calls, never
  # through report_request_result; a request that has finished, failed or
  # been superseded is no longer named by any of them. Requests are
  # finished as failed (withdrawn) when a retry supersedes them, and when
  # rework, a waive, an edit or a cancel ends what they were for.
  module HostedApps
    DEPLOY = "deploy".freeze
    SNAPSHOT = "snapshot_work".freeze
    BUILD = "build_image".freeze
    DEPLOY_APP = "deploy_app".freeze
    SET_SHARE = "set_share".freeze
    REMOVE_APP = "remove_app".freeze
    RENAME_APP = "rename_app".freeze
    READ_APP_NAME = "read_app_name".freeze
    IMAGE_UNAVAILABLE = "approved_image_unavailable".freeze
    # The requests the helper answers through its own hosted calls.
    WORK_KINDS = [ SNAPSHOT, BUILD, DEPLOY_APP ].freeze
    # The owner's changes to an app, answered through report_request_result.
    CHANGE_KINDS = [ SET_SHARE, REMOVE_APP, RENAME_APP ].freeze
    # The changes whose change sequence the hosting service holds later ones
    # to: Share and rename share one sequence space (FR-187, FR-205).
    # The changes a new helper token fails, opening Live app change failed;
    # a removal is queued again instead (issue_helper_token).
    RESTARTED_CHANGES = [ SET_SHARE, RENAME_APP ].freeze
    SEQUENCED_KINDS = { SET_SHARE => "share_sequence", RENAME_APP => "rename_sequence" }.freeze
    # The requests whose silence the timer measures (timers.json).
    TIMED_KINDS = (WORK_KINDS + CHANGE_KINDS).freeze
    UNFINISHED = %w[queued picked_up].freeze
    # The hold each request kind opens when it fails or falls silent.
    HOLD_OF = { SNAPSHOT => "snapshot_failed", BUILD => "build_unavailable", DEPLOY_APP => "deploy_failed" }.freeze
    HOLD_REASONS = HOLD_OF.values.freeze
    # A deploy that no longer runs: nothing is asked of the helper for it.
    ENDED = %w[waived revoked done].freeze
    # hosted_request_timeout (timers.json): no progress for this long.
    SILENCE = 120
    # A helper that has reported within this long is running (FR-173, the
    # window the usage reads use).
    HELPER_WITHIN = 90
    # The receipt's signed_at may be this much earlier than the start the
    # server recorded: the two clocks differ (decisions.md, the grant).
    SKEW = 300
    SHORT_NAME = /\A[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?\z/

    module_function

    def deploy?(action) = action&.kind == DEPLOY

    # The helper's calls are its own: anyone else is refused forbidden.
    def helper_refusal(ctx) = ("forbidden" unless ctx.request.caller_kind == "helper")

    # The actor a helper's call writes as: the app, naming the helper.
    def as_caller(ctx) = { actor_kind: ctx.actor.first, actor_id: ctx.actor.last }

    # The task's Deploy a live app that is still open (not waived, revoked
    # or done), or nil.
    def open_deploy(task)
      Actions.for_task(task).where(kind: DEPLOY).where.not(state: ENDED).first
    end

    # FR-170: only a task from the Imaginarium may carry a deploy, and at
    # most one, and only while the server has a receipt key (FR-178). The
    # catalog does not yet say which entries are deployable (a later step
    # of the build order), so every gallery entry may.
    def check_actions!(actions, imaginarium:)
      deploys = Array(actions).count { |action| action.is_a?(Hash) && action["kind"] == DEPLOY }
      return if deploys.zero?
      raise Transitions::Invalid, "A task has at most one Deploy a live app." if deploys > 1
      raise Transitions::Invalid, "Only a task from a deployable Imaginarium entry may deploy a live app." unless imaginarium
      return if DeployReceipts.usable_key?

      raise Transitions::Invalid, NO_RECEIPT_KEY
    end

    # FR-170, FR-178: with no receipt key configured no receipt could be
    # recorded, so no app could be shown live or removed from its card.
    NO_RECEIPT_KEY = "Deploy a live app can't be added: this server has no hosting service receipt key " \
                     "(LEVERAGE_HOSTING_KEYS), so it could not record the app or take it down.".freeze

    # Until the owner decides what removing a deploy from its contract does
    # to an app it may have reserved (docs/IMPLEMENTATION.md, question 57),
    # Edit contract and Complete contract are refused when the new
    # contract has no Deploy a live app while the task's deploy may hold a
    # place on the hosting service or has a teardown still out: that
    # action is the only one the place is bound to (hosting-api.md, push
    # grants), so dropping it would leave nothing that could take it down.
    DEPLOY_STILL_BOUND = "Deploy a live app can't be removed from this contract now: the hosting service may still hold " \
                         "a place for its app, or is taking the app down. Keep it in the contract, or cancel the task " \
                         "to take the app down.".freeze

    # The hosting service binds a task's app to the action of its first
    # push grant, for good: any other action of the task is refused
    # binding_mismatch, or app_removed once the app was taken down
    # (hosting-api.md, push grants). A deploy added after one that held a
    # place was dropped could therefore never run.
    DEPLOY_NOT_AGAIN = "Deploy a live app can't be added to this task again: the hosting service keeps this task's app " \
                       "bound to the deploy that was removed from its contract. Add a new task to deploy the app.".freeze

    # The refusal Edit contract and Complete contract give a contract with
    # actions inputs, or nil: one that drops a deploy still bound to the
    # hosting service (question 57, meanwhile), or one that adds a deploy
    # no push grant could ever be given for.
    def contract_refusal(task, inputs)
      deploy = Array(inputs).any? { |input| input.is_a?(Hash) && input["kind"] == DEPLOY }
      action = Actions.for_task(task).find_by(kind: DEPLOY)
      if changes_started_action?(task, inputs)
        return Transitions::Refusal.new(code: "invalid_state",
          reason: "Keep the kind, description and position of actions already started or finished in this task.")
      end
      if deploy
        return if action || !bound_before?(task)

        return Transitions::Refusal.new(code: "invalid_state", reason: DEPLOY_NOT_AGAIN)
      end
      return unless action && (reserved_place?(task, action) || teardown_pending?(task, action))

      Transitions::Refusal.new(code: "invalid_state", reason: DEPLOY_STILL_BOUND)
    end

    # A replacement contract keeps actions whose outward effect may already
    # have happened. Actions.create_for retains their rows by position.
    def changes_started_action?(task, inputs)
      actions = Actions.for_task(task).where.not(kind: DEPLOY)
      stopped = Actions.stopped_after_start(task.workspace_id, task.id).select(:id)
      actions.where(state: %w[started done]).or(actions.where(id: stopped)).any? do |action|
        input = Array(inputs)[action.position - 1]
        !input.is_a?(Hash) || input["kind"] != action.kind || input["description"] != action.description
      end
    end

    # Image recovery cannot answer an owner decision on work another
    # action may have performed, even if its approval has been overturned.
    def image_rework_blockers(workspace_id, task_ids)
      holds = Hold.where(workspace_id: workspace_id, task_id: task_ids, closed_at: nil)
      stopped_ids = Actions.stopped_after_start(workspace_id, task_ids).select(:id)
      holds.where(reason: "action_unconfirmed").or(holds.where(reason: "action_stopped", action_id: stopped_ids))
    end

    # Whether the hosting service is known to hold a binding of the task:
    # the helper's result of a removal of the task's app says it found one
    # (app_found). A pickup alone is no evidence (the helper checks the
    # manifest before it asks for a push grant), nor is a result from an
    # earlier helper that does not say.
    def bound_before?(task)
      requests(task, REMOVE_APP).where(state: "finished").where("result->>'app_found' = 'true'").exists?
    end

    # FR-176: the owner's Approve and Stop on a deploy name the approval
    # item and the digest shown (SolutionBinding checks that they are the
    # current ones). One with no binding, as the Live app card of an
    # earlier Mac sends Stop, is refused with a reason that says where the
    # owner can answer: the numbered choices of Needs you, which every Mac
    # sends bound. One place for both commands.
    APPROVE_UNBOUND = "Approve on Deploy a live app must name the image it shows. Choose Approve on the deploy's " \
                      "approval in Needs you, or update the Leverage app.".freeze
    STOP_UNBOUND = "Stop on Deploy a live app must name the image it shows. Choose Stop on the deploy's approval in " \
                   "Needs you, or update the Leverage app.".freeze
    UNBOUND = { "approve_action" => APPROVE_UNBOUND, "stop_action" => STOP_UNBOUND }.freeze

    def unbound_refusal(ctx, action)
      request = ctx.request
      return unless deploy?(action) && request.caller_kind == "owner" && request.params["binding"].blank?

      Transitions::Refusal.new(code: "invalid_state", reason: UNBOUND.fetch(request.command))
    end

    def helper_running?(workspace_id, at)
      Helper.where(workspace_id: workspace_id, last_reported_at: (at - HELPER_WITHIN)..at).exists?
    end

    # --- requests ---------------------------------------------------------

    def requests(task, kind)
      HelperRequest.where(workspace_id: task.workspace_id, kind: kind).where("params->>'task_id' = ?", task.id)
    end

    def unfinished(task, kind, action: nil)
      scope = requests(task, kind).where(state: UNFINISHED)
      action ? scope.where("params->>'action_id' = ?", action.id) : scope
    end

    # The unfinished request of kind that id names, for the action, or nil.
    def named(task, kind, id, action: nil)
      id.is_a?(String) && unfinished(task, kind, action: action).find_by(id: id)
    end

    # FR-205: a change of an app (CHANGE_KINDS) withdraws the action's
    # unfinished read_app_name requests, as a new read does. A read is no
    # change and never waits for one; a name it reads while a change is
    # made could be the name from before that change, so a read the helper
    # still holds can no longer be reported (record_name_read).
    def queue(ctx, kind, params)
      if CHANGE_KINDS.include?(kind)
        HelperRequest.where(workspace_id: params.fetch("workspace_id"), kind: READ_APP_NAME, state: UNFINISHED)
          .where("params->>'task_id' = ? AND params->>'action_id' = ?", params.fetch("task_id"), params.fetch("action_id"))
          .order(:requested_at, :id).each { |read| finish(ctx, read, state: "failed") }
      end
      SeatRuns.queue(ctx, kind, credential_id: nil, params: params)
    end

    # Finishes a request: finished with a result, or failed with none
    # (withdrawn, superseded or refused).
    def finish(ctx, request, state: "finished", result: nil)
      request.update!(state: state, finished_at: ctx.at, result: result, updated_at: ctx.at)
    end

    # Finishes as failed every unfinished request of kinds for the task
    # (or one action).
    def withdraw(ctx, task, kinds = WORK_KINDS, action: nil)
      Array(kinds).each do |kind|
        unfinished(task, kind, action: action).order(:requested_at, :id).each { |request| finish(ctx, request, state: "failed") }
      end
    end

    # FR-172: a work reference names a local folder when it is an absolute
    # path or one under the home folder; a web address, a repository or
    # nothing is not one. The helper checks that the folder exists.
    def local_folder?(reference)
      text = reference.to_s.strip
      !text.include?("://") && text.match?(%r{\A(/|~/)\S})
    end

    # FR-173: Submit asks for the snapshot of the round's work folder: the
    # request, or the snapshot_failed hold that says why there is none.
    def ask_snapshot(ctx, task, action)
      withdraw(ctx, task, SNAPSHOT)
      cause = if !helper_running?(task.workspace_id, ctx.at) then "no_helper_running"
      elsif !local_folder?(task.work_reference) then "work_reference_not_a_folder"
      end
      return hold(ctx, task, "snapshot_failed", action, cause: cause) if cause

      queue(ctx, SNAPSHOT, { "task_id" => task.id, "action_id" => action.id, "work_reference" => task.work_reference.strip })
    end

    # Retry snapshot asks again, unless the work reference still names no
    # local folder.
    def queue_snapshot(ctx, task, action)
      withdraw(ctx, task, SNAPSHOT)
      return hold(ctx, task, "snapshot_failed", action, cause: "work_reference_not_a_folder") unless local_folder?(task.work_reference)

      queue(ctx, SNAPSHOT, { "task_id" => task.id, "action_id" => action.id, "work_reference" => task.work_reference.strip })
    end

    # FR-174: the passing review asks for the image, built from the
    # snapshot recorded at Submit.
    def queue_build(ctx, task, action)
      withdraw(ctx, task, BUILD, action: action)
      queue(ctx, BUILD, { "task_id" => task.id, "action_id" => action.id, "snapshot_hash" => snapshot_hash(task),
                          "catalog_entry" => catalog_entry(task) })
    end

    # FR-177: the approved digest goes online, asked of the helper only
    # while the task has no open hold, and never twice at once. The request
    # names the snapshot the image was built from, whose manifest the
    # helper reads and checks before it pushes.
    def queue_deploy(ctx, task, action)
      return if Holds.held?(task) || unfinished(task, DEPLOY_APP, action: action).exists?

      queue(ctx, DEPLOY_APP, { "task_id" => task.id, "action_id" => action.id, "workspace_id" => task.workspace_id,
                               "image_digest" => action.image_digest, "snapshot_hash" => image_snapshot_hash(action),
                               "catalog_entry" => catalog_entry(task) })
    end

    # When the last hold on a task closes: an approved deploy not yet
    # started, or a started one the owner chose to retry, is asked for
    # again (FR-177, the re-review's N7).
    def after_holds_lifted(ctx, task)
      return unless task.state == "finishing"

      action = Actions.for_task(task).find_by(kind: DEPLOY, state: %w[approved started])
      return unless action && (action.state == "approved" || retried?(action))

      queue_deploy(ctx, task, action)
    end

    # FR-180, FR-187: a teardown. scope deploy takes down only what the
    # deploy of grant_id created; scope app the whole app.
    def queue_removal(ctx, task, action, scope:, grant_id: nil)
      queue(ctx, REMOVE_APP, { "task_id" => task.id, "action_id" => action.id, "workspace_id" => task.workspace_id,
                               "scope" => scope, "grant_id" => grant_id })
    end

    def queue_share(ctx, task, action, shared)
      queue(ctx, SET_SHARE, { "task_id" => task.id, "action_id" => action.id, "workspace_id" => task.workspace_id,
                              "shared" => shared, "share_sequence" => share_sequence(ctx, task, action) })
    end

    # FR-205: Rename app asks the helper to rename the app with the prefix
    # the owner typed, under a change sequence from Share's sequence space.
    def queue_rename(ctx, task, action, prefix)
      queue(ctx, RENAME_APP, { "task_id" => task.id, "action_id" => action.id, "workspace_id" => task.workspace_id,
                               "prefix" => prefix, "rename_sequence" => share_sequence(ctx, task, action) })
    end

    # FR-205: the card read an address other than the one recorded, so the
    # helper is asked to read the app's name. A read is no change: nothing
    # waits on it, and a new one takes the place of one still unfinished.
    def queue_name_read(ctx, task, action)
      withdraw(ctx, task, READ_APP_NAME, action: action)
      queue(ctx, READ_APP_NAME, { "task_id" => task.id, "action_id" => action.id, "workspace_id" => task.workspace_id })
    end

    # FR-187, FR-205: the change sequence of a new Share or rename of the
    # action's app, which the hosting service keeps and holds later changes
    # to, so an older one that arrives after a newer one never lands. The
    # request's time in microseconds, or one more than the largest sequence
    # of the action's set_share and rename_app requests in this database
    # when that is not smaller. Read under the workspace lock, it is
    # greater than every sequence this database has given the action, also
    # when the clock stepped back. Sequences given after a backup that was
    # then restored are not in this database: a new one passes them only
    # once the clock has passed them, which holds when they were their
    # requests' times. A microsecond count stays below 2^53, so the JSON
    # number is exact.
    def share_sequence(ctx, task, action)
      last = SEQUENCED_KINDS.filter_map do |kind, field|
        requests(task, kind).where("params->>'action_id' = ?", action.id).maximum(Arel.sql("(params->>'#{field}')::bigint"))
      end.max
      [ (ctx.at.to_r * 1_000_000).to_i, last.to_i + 1 ].max
    end

    # --- renaming (FR-205, HA-28) -------------------------------------------

    # Renaming stays off until the owner turns it on (HA-28): this server
    # accepts Rename app, and its card offers Rename, only while its
    # LEVERAGE_RENAMES_ENABLED setting is "true" (docs/DEPLOY.md). The
    # hosting service's RENAMES_ENABLED gates the rename itself.
    def renames_enabled? = ENV.fetch("LEVERAGE_RENAMES_ENABLED", nil) == "true"

    RENAMING_OFF = "Renaming apps is off on this server, so nothing was done.".freeze

    # FR-205, HA-28: a rename_app request while renaming is off. Its step is
    # refused, so the helper asks the hosting service for nothing more, and
    # a result it reports, on time or late, is taken as failed and records
    # no rename: such a result comes from a call made while renaming was
    # on, and Leverage records no rename while it is off. A result on time,
    # or a late done with no newer change of the action, then opens Live
    # app change failed as a rename's failure on time does, also once the
    # timeout's item was closed; a late failure is the helper's word that
    # it stopped (acknowledge_change). Should the
    # hosting service have renamed the app all the same, the card's read
    # shows the address and Read app name records it (record_name_read).
    def rename_off?(request) = request.kind == RENAME_APP && !renames_enabled?

    # HA-28: a prefix of 1 to 42 lowercase letters, digits and single
    # hyphens, starting and ending with a letter or digit, holding no
    # blocked word as a person reads it: in lower case, with i and l read
    # as one letter (in the blocked words too), the hyphens dropped, each
    # 0, 1, 3, 4, 5, 7 and 8 read as the letter it resembles, o, l, e, a,
    # s, t and b, or dropped, each one either way whatever the others are
    # read as, and the other digits dropped. rn reads as m and vv as w:
    # each blocked word is searched for in every spelling these allow and
    # the prefix is read as it is written, so "ageoflevern" is refused. One
    # of LEVERAGE_NAMES is refused anywhere in the prefix read whole; one
    # of SIGN_IN_WORDS only as a whole part
    # between hyphens, each part read the same way; one of BRANDS at the
    # start of a part (only an admin, on the admin page, may allow one).
    # The hosting service (hosting/lib/hosting/ids.rb) and the Mac app hold
    # the same rule, and api/contract/app_names.json the cases all three
    # are tested against.
    PREFIX = /\A[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?\z/
    LEVERAGE_NAMES = %w[leverage ageoflever].freeze
    SIGN_IN_WORDS = %w[login signin verify account secure wallet bank].freeze
    BRANDS = %w[paypal apple google microsoft amazon stripe].freeze
    BLOCKED_WORDS = (LEVERAGE_NAMES + SIGN_IN_WORDS + BRANDS).freeze
    ONE_LIKE = %w[i l].freeze
    EITHER_DIGITS = %w[0134578 oleastb].freeze
    LETTER_PAIRS = { "m" => %w[m rn], "w" => %w[w vv] }.freeze

    def spellings(word)
      word.tr(*ONE_LIKE).chars.reduce([ "" ]) do |heads, char|
        heads.product(LETTER_PAIRS.fetch(char, [ char ])).map(&:join)
      end
    end

    # A blocked word as a read prefix may hold it: any of its spellings,
    # each of its letters that a digit of EITHER_DIGITS resembles also
    # written as that digit, and any of those digits, dropped, before,
    # between and after its letters.
    def word_pattern(word)
      digits, letters = EITHER_DIGITS
      dropped = "[#{digits}]*"
      either = letters.chars.zip(digits.chars).to_h { |letter, digit| [ letter, "[#{letter}#{digit}]" ] }
      spelled = spellings(word).map { |spelling| spelling.chars.map { |char| either.fetch(char, char) }.join(dropped) }
      "#{dropped}(?:#{spelled.join('|')})#{dropped}"
    end

    BLOCKED_ANYWHERE = BLOCKED_WORDS.to_h { |word| [ word, /#{word_pattern(word)}/ ] }.freeze
    BLOCKED_PART = BLOCKED_WORDS.to_h { |word| [ word, /\A#{word_pattern(word)}\z/ ] }.freeze
    BLOCKED_PART_START = BLOCKED_WORDS.to_h { |word| [ word, /\A#{word_pattern(word)}/ ] }.freeze

    # A prefix as a person may read it, its EITHER_DIGITS still to be read
    # (word_pattern).
    def name_read(text)
      text.delete("-").tr(*ONE_LIKE).delete("0-9", "^#{EITHER_DIGITS.first}")
    end

    # The check that refuses a prefix, as app_names.json names it ("form",
    # "leverage", "sign_in" or "brand"), and the word it found; nil when
    # the prefix is allowed.
    def prefix_refusal_and_word(prefix)
      return [ "form", nil ] unless prefix.is_a?(String) && PREFIX.match?(prefix) && !prefix.include?("--")
      whole = name_read(prefix)
      parts = prefix.split("-").map { |part| name_read(part) }
      if (word = LEVERAGE_NAMES.find { |blocked| BLOCKED_ANYWHERE[blocked].match?(whole) })
        [ "leverage", word ]
      elsif (word = SIGN_IN_WORDS.find { |blocked| parts.any? { |part| BLOCKED_PART[blocked].match?(part) } })
        [ "sign_in", word ]
      elsif (word = BRANDS.find { |blocked| parts.any? { |part| BLOCKED_PART_START[blocked].match?(part) } })
        [ "brand", word ]
      end
    end

    def prefix_refusal(prefix) = prefix_refusal_and_word(prefix)&.first

    def prefix_problem(prefix)
      refusal, word = prefix_refusal_and_word(prefix)
      case refusal
      when "form"
        "The name must be 1 to 42 lowercase letters, digits and single hyphens, starting and ending with a letter or digit."
      when "leverage" then "The name can't contain \"#{word}\"."
      when "sign_in" then "The name can't have \"#{word}\" as a part between hyphens."
      when "brand" then "No part of the name can start with \"#{word}\"."
      end
    end

    # The prefix of a name the hosting service made: the name without its
    # hyphen and its 4 to 11 drawn characters, four for a rename and up to
    # eleven for a new app (HA-30, Hosting::Ids.prefix_of).
    def prefix_of(name) = name.sub(/-[a-z0-9]{4,11}\z/, "")

    # An app's address as the helper reports it from the hosting service: a
    # web address with a host only, as the app.renamed payload takes it.
    ADDRESS = %r{\Ahttps?://[^\s/?#@]{1,253}/?\z}

    # FR-205: records a name the helper read from the hosting service, as a
    # rename's result or a read's: an address other than the one recorded
    # becomes the app's, and app.renamed names it with the earlier one and
    # who renamed it. Nothing is written for the address already recorded,
    # for no live app, or for an address that is not one.
    def record_name(ctx, task, action, result, renamed_by:)
      address = result.is_a?(Hash) ? result["app_address"] : nil
      return unless address.is_a?(String) && address.length <= 300 && ADDRESS.match?(address)
      return if !live_app?(action) || address == action.app_address

      previous = action.app_address
      action.update!(app_address: address)
      ctx.emit("app.renamed", task: task, subject: action,
        payload: { address: address, previous_address: previous, renamed_by: renamed_by }, **as_caller(ctx))
    end

    # The helper's result of a read_app_name request. A read is ignored
    # when a change of the action was asked for after it: the name it read
    # may be the one from before that change (queue withdraws such a read,
    # so this holds also for a read that was not withdrawn). Otherwise the
    # owner renamed the app when one of the action's rename_app requests
    # asked for the prefix of the name read and may have been made by the
    # hosting service although it was never recorded
    # (owner_rename_unrecorded?), and no rename of the action asked for
    # after it was recorded done; otherwise an admin did (HA-28). A rename
    # recorded done, or one the helper reported not made, is not the read's.
    def record_name_read(ctx, request)
      task, action = change_target(request)
      return unless action && request.state == "finished"

      of_action = ->(kinds) { requests(task, kinds).where("params->>'action_id' = ?", action.id) }
      return if of_action.call(CHANGE_KINDS).where("requested_at > ?", request.requested_at).exists?

      name = request.result["app_name"].to_s
      prefix = prefix_of(name)
      owners = of_action.call(RENAME_APP).where("params->>'prefix' = ?", prefix).where(state: "failed")
      last_done = of_action.call(RENAME_APP).where(state: "finished").maximum(:requested_at)
      owners = owners.where("requested_at > ?", last_done) if last_done
      owner = owners.any? { |rename| owner_rename_unrecorded?(rename, name) }
      record_name(ctx, task, action, request.result, renamed_by: owner ? "owner" : "admin")
    end

    # A failed rename_app request whose rename may still have been made:
    # its step was accepted, which the helper reports as its last step
    # before it calls the hosting service (report_request_progress), and
    # either it reported the rename made with this name and the result was
    # taken as failed, because renaming was off by then (rename_off?) or
    # because the timer had ended it and a newer change of the action was
    # asked for (late_change_accepted?), or its outcome is not known: a new
    # helper token interrupted it, before or after the timer ended it, or
    # the helper reported it failed without saying that the hosting service
    # did not rename the app (rename_not_made), as when its calls went
    # unanswered through the last retry, or a retry was refused or no longer
    # wanted after an earlier call was sent. One the helper says was not
    # made (no call sent, or the first refused outright, such as 409
    # admin_private) is not the read's, nor is one whose step was never
    # accepted, which was never sent. One the timer ended after its step,
    # with no word since (no result), is never the read's either: Read app
    # name waits for that word (CHANGE_UNACKNOWLEDGED), and this does not
    # lean on that gate alone.
    def owner_rename_unrecorded?(rename, name)
      return false if rename.progress.empty? || rename.result.nil?

      result = rename.result.to_h
      return result["app_name"] == name if result["outcome"] == "finished"

      result["rename_not_made"] != true
    end

    # The catalog entry a build or deploy names, or nil for a task not from
    # the gallery (decisions.md, the task and the catalog entry).
    def catalog_entry(task)
      id = task.imaginarium_entry_id
      return unless id

      # The hosting service refuses a new app whose short name a rename's
      # prefix would be refused for (prefix_problem), so such an id is named
      # "app" instead of failing every deploy; so is an id not in the task's
      # published catalog revision (HA-30).
      version = task.imaginarium_catalog_version
      short = id.downcase.gsub(/[^a-z0-9-]+/, "-")[0, 42].gsub(/\A-+|-+\z/, "")
      known = short.match?(SHORT_NAME) && prefix_problem(short).nil? && ImaginariumCatalog.includes_entry?(version, id)
      { "id" => id, "version" => version, "short_name" => (short if known) || "app" }
    end

    # --- the snapshot -------------------------------------------------------

    def round_review(task) = Review.find_by(workspace_id: task.workspace_id, task_id: task.id, round: task.round)

    def snapshot_hash(task) = round_review(task)&.snapshot_hash

    # The snapshot hash Record image digest recorded with the action's
    # current image (FR-174).
    def image_snapshot_hash(action)
      Event.where(workspace_id: action.workspace_id, type: "action.image_recorded", subject_id: action.id)
        .order(:seq).last&.payload&.fetch("snapshot_hash", nil)
    end

    # --- starts, grants and the app ----------------------------------------

    def starts(action)
      Event.where(workspace_id: action.workspace_id, type: "action.started", subject_id: action.id).order(:seq)
    end

    # Whether the owner chose Retry deploy after the action's last start
    # (FR-180): a deploy_failed hold on it closed by the owner since.
    def retried?(action)
      last = starts(action).last
      return false unless last

      holds = Hold.where(workspace_id: action.workspace_id, task_id: action.task_id, reason: "deploy_failed",
        action_id: action.id).select(:id)
      Event.where(workspace_id: action.workspace_id, type: "hold.closed", subject_id: holds, actor_kind: "owner")
        .where("seq > ?", last.seq).exists?
    end

    # The deploy_start guard of the action.
    def start_guard(action)
      case action.state
      when "awaiting_build", "requested" then "deploy_not_approved"
      when "approved" then "deploy_not_started"
      when "started" then retried?(action) ? "deploy_retried" : "deploy_in_progress"
      end
    end

    # The grants the action's earlier starts recorded, before its last.
    def earlier_grants(action) = starts(action).to_a[0...-1].map { |event| event.payload["grant_id"] }.compact

    def replacing_image?(hold)
      return false unless hold

      InboxItem.where(hold_id: hold.id, kind: "deploy_failed", state: "open").where("facts->>'cause' = ?", IMAGE_UNAVAILABLE).exists?
    end

    # FR-178: the receipt check, as the receipt_check guard: receipt_valid,
    # receipt_stale, receipt_invalid, or deploy_not_open for a receipt that
    # names an action that is not a Deploy a live app, or one waived,
    # revoked or done already: that one is refused and opens no hold.
    def receipt_guard(action, task, receipt, at:)
      return "deploy_not_open" unless open_for_receipt?(action)

      receipt = receipt.to_h.transform_keys(&:to_s)
      return "receipt_stale" if starts(action).where.not(round: task.round).where("payload->>'grant_id' = ?", receipt["grant_id"]).exists?
      return "receipt_stale" if earlier_grants(action).include?(receipt["grant_id"]) && receipt["grant_id"] != action.grant_id

      receipt_valid?(action, task, receipt) ? "receipt_valid" : "receipt_invalid"
    end

    def open_for_receipt?(action) = deploy?(action) && !ENDED.include?(action.state)

    def receipt_valid?(action, task, receipt)
      last = starts(action).last
      signed_at = Time.iso8601(receipt["signed_at"].to_s)
      action.state == "started" && last && action.grant_id.present? &&
        receipt["grant_id"] == action.grant_id && receipt["image_digest"] == action.image_digest &&
        receipt["action_id"] == action.id && receipt["task_id"] == task.id && receipt["workspace_id"] == task.workspace_id &&
        signed_at >= last.effective_at - SKEW && DeployReceipts.signature_valid?(receipt)
    rescue ArgumentError
      false
    end

    # FR-187: a receipt named the app and no app.removed followed it.
    def live_app?(action) = live_app_ids(action.workspace_id, [ action ]).include?(action.id)

    # live_app? for many actions of one workspace in one read (FR-085's
    # export): the IDs of those whose app is live.
    def live_app_ids(workspace_id, actions)
      ids = actions.select { |action| deploy?(action) && action.app_address.present? }.map(&:id)
      return Set.new if ids.empty?

      last = Event.where(workspace_id: workspace_id, subject_id: ids)
        .where("(type = 'action.reported_done' AND actor_kind = 'app') OR type = 'app.removed'")
        .group(:subject_id, :type).maximum(:seq)
      ids.select do |id|
        receipt = last[[ id, "action.reported_done" ]]
        removed = last[[ id, "app.removed" ]]
        receipt.present? && (removed.nil? || removed < receipt)
      end.to_set
    end

    # FR-178, FR-187: a started deploy held with deploy_failed whose
    # receipt was never accepted may have left an app the hosting service
    # created; Remove app takes down what that deploy created (scope
    # deploy, its grant) until a removal since its last start is recorded.
    def unrecorded_app?(action)
      return false unless deploy?(action) && action.state == "started" && action.grant_id.present? && !live_app?(action)
      hold = Actions.holds_for(action, "deploy_failed").first
      return false unless hold && !replacing_image?(hold)

      last = starts(action).last
      removed = Event.where(workspace_id: action.workspace_id, subject_id: action.id, type: "app.removed").maximum(:seq)
      last.present? && (removed.nil? || removed < last.seq)
    end

    # Gate 10: a deploy waived or cancelled whose teardown (tear_down)
    # failed or fell silent: its Live app change failed item for a removal
    # is open and no removal is being made. Remove app asks for the same
    # teardown again (teardown_scope).
    def failed_teardown?(action)
      return false unless deploy?(action) && %w[waived revoked].include?(action.state)
      return false unless change_items(action).any? { |item| item.facts["change"] == "remove" }

      !HelperRequest.where(workspace_id: action.workspace_id, kind: REMOVE_APP, state: UNFINISHED)
        .where("params->>'action_id' = ?", action.id).exists?
    end

    # The guard Set app share and Remove app answer to.
    def app_guard(action)
      return "app_live" if live_app?(action)
      return "app_unrecorded" if unrecorded_app?(action)

      failed_teardown?(action) ? "teardown_failed" : "no_live_app"
    end

    # The guards of Set app share and Remove app for the action.
    def app_guards(action)
      deploy?(action) ? [ "deploy_action", app_guard(action) ] : [ "not_deploy_action" ]
    end

    # Whether the state table accepts command (set_app_share or
    # remove_app) on the action now, from the guards the commands
    # themselves are refused by.
    def accepts?(command, task, action)
      Transitions::Entry.new(command).state_refusal(task.state, app_guards(action)).nil?
    end

    # What the card offers (gate 11): the Share toggle, which asks for the
    # opposite of what the app is, and Remove app, each exactly when the
    # server would accept it from this card. Neither while a change is
    # being made; on a cancelled task no Share on.
    def share_offered?(task, action, shared:, pending:)
      changeable?(action, pending) && accepts?("set_app_share", task, action) && (shared || task.state != "cancelled")
    end

    # No change is being made, and none the timer ended may still be.
    def changeable?(action, pending) = pending.nil? && !change_unacknowledged?(action)

    # FR-187: whether the app's sharing is not known. The last Share the
    # owner asked for did not end in a recorded success: it failed, the
    # timer ended it, or the helper still makes it. The hosting service
    # may have made that change all the same (a result lost after Share
    # on), so what the log says the app is (shared?) is not confirmed.
    def share_unconfirmed?(task, action)
      last = requests(task, SET_SHARE).where("params->>'action_id' = ?", action.id).order(:requested_at, :id).last
      live_app?(action) && last.present? && last.state != "finished"
    end

    # The card's Make private: Share off whatever the card shows, offered
    # wherever Set app share is accepted (Finishing, Done, Cancelled) while
    # the sharing is not confirmed, and on a cancelled task's app whenever
    # the toggle is not, so a cancelled task's app can always be made
    # private, also when the hosting service says it is shared and the log
    # does not.
    def make_private_offered?(task, action, shared:, pending:, unconfirmed:)
      changeable?(action, pending) && accepts?("set_app_share", task, action) &&
        (unconfirmed || (task.state == "cancelled" && !shared))
    end

    def remove_offered?(task, action, pending:) = changeable?(action, pending) && accepts?("remove_app", task, action)

    # FR-205: Rename is offered where Rename app is accepted, which is where
    # Share off is, while no change is being made, and never while renaming
    # is off.
    def rename_offered?(task, action, pending:)
      renames_enabled? && changeable?(action, pending) && accepts?("rename_app", task, action)
    end

    # --- what Set app share and Remove app refuse beyond the state table ------

    # FR-181, FR-187: asking for a change writes no event, so two cards
    # drawn from the same revision could each queue one. While the helper
    # still makes a change of the action, another is refused.
    CHANGE_PENDING = "The app is already being changed, so nothing was done. Wait for that change to end, then look " \
                     "at the card again.".freeze
    # FR-187: Cancel leaves an app a receipt recorded online. Its card
    # then offers what makes it less public (Share off, Remove app) and
    # never Share on (docs/IMPLEMENTATION.md, question 60).
    NO_SHARE_ON_CANCELLED = "This task is cancelled, so its app can't be shared. Share off and Remove app still " \
                            "work.".freeze
    # FR-187: the timer ended a change a helper had taken up, and that
    # helper has not said its work on it stopped. It may still be about to
    # ask the hosting service for it, so no other change is queued behind
    # it: a Share on must not land after a later Make private.
    CHANGE_UNACKNOWLEDGED = "The helper has not yet said that the earlier change stopped, so nothing was done. Keep " \
                            "Leverage open on this Mac, then look at the card again.".freeze
    # The changes the timer ended (failed, no result) after a helper took
    # them up, with no word from that helper since. Taken up means the
    # helper said so itself, naming the request: it reported a step
    # (report_request_progress), which it does before it may ask the
    # hosting service for anything, and only a completed report lets that
    # call go out. A poll that picked the request up does not count: its
    # answer may never have reached the helper, which then knows no id,
    # reports no step and asks the hosting service for nothing, so such a
    # request is let go at its timeout like one no helper took.
    def unacknowledged_changes(workspace_id)
      HelperRequest.where(workspace_id: workspace_id, kind: CHANGE_KINDS, state: "failed", result: nil)
        .where.not(finished_at: nil).where("progress <> '[]'::jsonb")
    end

    # The helper's late result, done or failed, or a new helper token,
    # which ends the old helper's calls, acknowledges such a change
    # (acknowledge_change).
    def change_unacknowledged?(action)
      unacknowledged_changes(action.workspace_id).where("params->>'action_id' = ?", action.id).exists?
    end

    # A new helper token: no earlier helper can report or be told anything
    # more, so every change the timer ended is acknowledged with result.
    def acknowledge_changes(ctx, result)
      unacknowledged_changes(ctx.workspace.id).order(:requested_at, :id).each { |request| acknowledge_change(ctx, request, result) }
    end

    # The word that the helper's work on a change the timer ended has
    # stopped, kept as the request's result. When the card was waiting for
    # it, Live app change failed opens again in place of the timer's: the
    # card offers the change again from here, and those events are what
    # an open card in an otherwise idle workspace reads it again for. Not
    # when a newer change of the action was asked for since (Cancel asks
    # for a waived deploy's failed teardown again without waiting): that
    # one's own result says what the app is, and its item, if it failed,
    # is the one that offers Try again. A late done that reaches here has
    # such a newer change. A scoped removal still settles its own timeout.
    # If a sibling already settled the timeout, no failure reopens it.
    def acknowledge_change(ctx, request, result)
      request.update!(result: result, updated_at: ctx.at)
      task, action = change_target(request)
      return unless action

      # A newer change decides the app's state. The late helper can still
      # settle its own timeout, including an older helper that gave no
      # app_left. A sibling's confirmed removal may have settled it first.
      items = change_items(action).select do |item|
        if item.facts["request_id"]
          item.facts["request_id"] == request.id
        elsif request.kind == REMOVE_APP
          failed_removal_scope(item, action) == removal_scope(request)
        else
          item.facts["change"] == change_of(request)
        end
      end
      if result["outcome"] == "finished" && request.kind == REMOVE_APP
        items.each { |item| resolve_change_item(ctx, task, item, nil) }
      elsif request.progress.any? && !newer_change?(request) && items.any?
        record_change(ctx, request, finished: false)
      end
    end

    # The refusal of a Set app share or Remove app the state table
    # accepts, or nil. Read under the workspace lock every command takes,
    # so of two requests at once the second sees the first's helper
    # request. One place for both commands, and what the card offers
    # follows it (share_offered?, make_private_offered?, remove_offered?).
    def change_refusal(ctx, task, action)
      request = ctx.request
      reason = if request.command == "rename_app" && !renames_enabled?
        RENAMING_OFF
      elsif pending_change(task, action)
        CHANGE_PENDING
      elsif change_unacknowledged?(action)
        CHANGE_UNACKNOWLEDGED
      elsif request.command == "set_app_share" && request.params["shared"] == true && task.state == "cancelled"
        NO_SHARE_ON_CANCELLED
      end
      reason && Transitions::Refusal.new(code: "invalid_state", reason: reason)
    end

    # FR-180: a deploy that ends (Waive, Cancel) asks the helper to take
    # down what it created: removal, read before the action ends.
    def tear_down(ctx, task, action, removal = teardown_of(task, action))
      queue_removal(ctx, task, action, **removal) if removal
    end

    # Cancel resolves every open item. Before that, cover the deploy it
    # revokes and each outstanding failed teardown. A recorded live app
    # stays online on Cancel; only an earlier grant can still need teardown.
    def cancel_teardowns(ctx, task)
      action = Actions.for_task(task).find_by(kind: DEPLOY)
      return unless action

      scopes = failed_teardowns(action).map(&:last)
      if live_app?(action)
        scopes.select! { |scope| scope[:scope] == "deploy" && scope[:grant_id] != action.grant_id }
      end
      removal = teardown_of(task, action)
      scopes << removal if removal
      queued = unfinished(task, REMOVE_APP, action: action).map { |r| removal_scope(r) }
      (scopes.uniq - queued).each { |scope| queue_removal(ctx, task, action, **scope) }
    end

    # A recorded Start limits teardown to its grant, including after a
    # replacement round begins. Without a recorded Start, a picked-up
    # request may still hold the app's reservation.
    def teardown_of(task, action)
      return if !deploy?(action) || ENDED.include?(action.state)
      # Start action records this grant. It still owns the teardown after
      # rework has returned the action to contracted (FR-180).
      return { scope: "deploy", grant_id: action.grant_id } if action.grant_id.present?

      { scope: "app" } if reserved_place?(task, action)
    end

    def reserved_place?(task, action)
      !ENDED.include?(action.state) &&
        requests(task, DEPLOY_APP).where("params->>'action_id' = ?", action.id).where.not(picked_up_at: nil).exists?
    end

    # A waived deploy whose teardown is still queued or running, or failed
    # with no removal since: its row must stay for the result and Try
    # again (FR-180, FR-187).
    def teardown_pending?(task, action)
      action.state == "waived" && (unfinished(task, REMOVE_APP, action: action).exists? || failed_teardown?(action))
    end

    # The removal Remove app asks for again after a teardown failed: by the
    # grant when a start recorded one, else the whole app.
    def teardown_scope(action)
      action.grant_id.present? ? { scope: "deploy", grant_id: action.grant_id } : { scope: "app" }
    end

    # Legacy items predate request_id and used the action's grant. New
    # items retain the exact request that the selected solution retries.
    def failed_teardowns(action)
      change_items(action).filter_map do |item|
        scope = failed_removal_scope(item, action)
        [ item, scope ] if scope
      end
    end

    def failed_removal_scope(item, action)
      return unless item.facts["change"] == "remove"
      return teardown_scope(action) unless item.facts["request_id"]

      removal = removal_request(item)
      removal_scope(removal) if removal && removal.params["action_id"] == action.id
    end

    def removal_scope(request)
      { scope: request.params.fetch("scope"), grant_id: request.params["grant_id"] }.compact
    end

    # The card and its revision-only command use the same target. A bound
    # Needs you solution always selects the item the owner picked.
    def teardown_retry(action, item_id: nil)
      failures = failed_teardowns(action)
      return failures.find { |item, _scope| item.id == item_id } if item_id

      failures.find { |_item, scope| scope[:grant_id] == action.grant_id } || failures.first
    end

    # --- Set app share and Remove app results (FR-187) -----------------------

    CHANGE_FAILED = "app_change_failed".freeze
    SHARE_CHANGES = %w[share_on share_off].freeze

    # The change a set_share or remove_app request asks for.
    def change_of(request)
      return "remove" if request.kind == REMOVE_APP
      return "rename" if request.kind == RENAME_APP

      request.params["shared"] == true ? "share_on" : "share_off"
    end

    # The change the helper is still making for the action, or nil.
    def pending_change(task, action)
      request = unfinished(task, CHANGE_KINDS, action: action).order(:requested_at, :id).last
      request && change_of(request)
    end

    # The helper's result of a set_share or remove_app request: done writes
    # app.share_set or app.removed, as the app, and resolves the Live app
    # change failed items it answers; failed opens that item, naming the
    # change and the request (facts request_id), in place of the open ones
    # it follows (replaced_by?). An item for a removal is bound through
    # its request to the grant that removal takes down, so the word on
    # one grant's removal never answers another grant's failed teardown,
    # which alone offers Try again (failed_teardown?).
    def record_change(ctx, request, finished:)
      task, action = change_target(request)
      return unless action

      change = change_of(request)
      open = change_items(action)
      if finished
        event = if change == "rename"
          record_name(ctx, task, action, request.result, renamed_by: "owner")
        elsif change != "remove"
          ctx.emit("app.share_set", task: task, subject: action, payload: { shared: change == "share_on" }, **as_caller(ctx))
        elsif !superseded_removal?(request, action)
          ctx.emit("app.removed", task: task, subject: action, payload: {}, **as_caller(ctx))
        end
        answered = if change == "rename"
          open.select { |item| item.facts["change"] == "rename" }
        elsif change != "remove"
          open.select { |item| SHARE_CHANGES.include?(item.facts["change"]) }
        elsif request.params["scope"] == "app" || request.result["app_left"] == "removed" || request.result["app_found"] == false
          open
        else
          open.select { |item| failed_removal_scope(item, action) == removal_scope(request) }
        end
        answered.each { |item| resolve_change_item(ctx, task, item, event) }
      else
        open.select { |item| replaced_by?(item, request, action) }.each { |item| resolve_change_item(ctx, task, item, nil) }
        item = InboxItem.create!(workspace_id: task.workspace_id, kind: CHANGE_FAILED, about_kind: "task", about_id: task.id,
          facts: { "action_id" => action.id, "change" => change, "request_id" => request.id }, opened_at: ctx.at,
          choices: change_choices(request, action))
        ctx.emit("inbox.opened", task: task, subject: item, payload: { kind: CHANGE_FAILED }, **as_caller(ctx))
      end
    end

    # The task and the action a set_share or remove_app request names.
    def change_target(request)
      task = Task.find_by(workspace_id: request.workspace_id, id: request.params["task_id"])
      [ task, task && Action.find_by(workspace_id: request.workspace_id, id: request.params["action_id"], task_id: task.id) ]
    end

    # The request a removal failure names. Historical items have no reference.
    def removal_request(item)
      id = item.facts["request_id"]
      HelperRequest.find_by(workspace_id: item.workspace_id, id: id, kind: REMOVE_APP) if id && item.facts["change"] == "remove"
    end

    # A newer failure for the action takes the place of an open item,
    # except that a grant's removal item stays open through failures of
    # Share or another grant's removal: neither addresses that teardown.
    def replaced_by?(item, request, action)
      bound = failed_removal_scope(item, action)&.fetch(:grant_id, nil)
      return true unless bound
      return false unless request.kind == REMOVE_APP

      grant = request.params["grant_id"].presence
      grant.nil? || bound == grant
    end

    # A removal of one deploy (scope deploy) names the grant it takes
    # down. When the action has started again since, under another grant,
    # and the helper reports that the removal left the app there
    # (app_left live or reserved, from the hosting service's answer), it
    # took down the earlier deploy only: the app the card shows, the later
    # grant's, is not removed, whichever of that grant's receipt and this
    # result arrives first (FR-187). A result that does not say what was
    # left (an earlier helper's) is read as before.
    APP_LEFT = %w[live reserved].freeze

    def scoped_app_left?(request)
      request.kind == REMOVE_APP && request.params["scope"] == "deploy" && APP_LEFT.include?(request.result&.fetch("app_left", nil))
    end

    def superseded_removal?(request, action)
      return false unless scoped_app_left?(request)

      grant = request.params["grant_id"]
      grant.present? && action.grant_id.present? && grant != action.grant_id
    end

    # A teardown that a Waive or a Cancel queued (the action no longer
    # open) offers Try again, which is Remove app (gate 10); the card offers
    # every other change again.
    def change_choices(request, action)
      teardown = request.kind == REMOVE_APP && %w[waived revoked].include?(action.state)
      teardown ? %w[try_again open_task other] : %w[open_task other]
    end

    # A set_share or remove_app request the helper fell silent on ends as
    # failed, with no result, as if the helper had reported it so: Live app
    # change failed opens, as the timer, and the card stops showing it as
    # being made. Nothing else ends a set_share or remove_app request with
    # no result (a new helper token fails a set_share request with one and
    # queues a remove_app request again).
    def time_out_change(ctx, request, due_at)
      Timers.as_timer(ctx, "hosted_request_timeout", due_at) do |timer_ctx|
        finish(timer_ctx, request, state: "failed")
        record_change(timer_ctx, request, finished: false)
      end
    end

    # The helper may still make a change after the timer ended its request
    # (M7). Its late result is taken, once: it says the helper's work on
    # the request has stopped (change_unacknowledged?). A late done is
    # also recorded, so the log follows what the hosting service did,
    # while no newer Share or Remove app of the action was asked for, whose
    # own result then decides what the app is (late_change_accepted?). A
    # late failure, or a done with a newer change, is kept as that word
    # (acknowledge_change).
    def late_change?(request)
      CHANGE_KINDS.include?(request.kind) && request.state == "failed" && request.result.nil? && request.finished_at.present?
    end

    def late_change_accepted?(request) = late_change?(request) && !newer_change?(request)

    def newer_change?(request)
      peers = HelperRequest.where(workspace_id: request.workspace_id, kind: CHANGE_KINDS).where.not(id: request.id)
        .where("params->>'action_id' = ?", request.params["action_id"])
      return true if peers.where("requested_at > ?", request.requested_at).exists?

      # Cancel queues its grant retries together, at one instant. Distinct
      # grants in that batch do not supersede one another.
      simultaneous = peers.where(requested_at: request.requested_at)
      if request.kind == REMOVE_APP && request.params["scope"] == "deploy"
        simultaneous = simultaneous.where("kind <> ? OR params->>'scope' IS DISTINCT FROM 'deploy' OR params->>'grant_id' = ?",
          REMOVE_APP, request.params["grant_id"])
      end
      simultaneous.exists?
    end

    def change_items(action)
      InboxItem.where(workspace_id: action.workspace_id, kind: CHANGE_FAILED, state: "open").where("facts->>'action_id' = ?", action.id)
        .order(:opened_at, :id).to_a
    end

    def resolve_change_item(ctx, task, item, cause)
      item.update!(state: "resolved", resolved_by_kind: ctx.actor.first, resolved_by_id: ctx.actor.last, resolved_at: ctx.at)
      ctx.emit("inbox.resolved", task: task, subject: item, cause_id: cause&.id, payload: { choice: nil }, **as_caller(ctx))
    end

    # --- the timer ----------------------------------------------------------

    # The task state and action states in which each request kind still
    # waits on the helper.
    WAITS = {
      SNAPSHOT => [ "in_review", %w[contracted] ],
      BUILD => [ "finishing", %w[awaiting_build] ],
      DEPLOY_APP => [ "finishing", %w[approved started] ]
    }.freeze
    # The command of the owner's that asks for each change.
    CHANGE_COMMANDS = { SET_SHARE => "set_app_share", REMOVE_APP => "remove_app", RENAME_APP => "rename_app" }.freeze

    # The task states a set_share or remove_app request can be outstanding
    # in, the same for both kinds: every state whose state-table row
    # accepts either command that asks for one, and every state a task
    # reaches from those by any accepted row, since nothing but its result
    # or the timer ends such a request (a Cancel leaves a Share queued in
    # Finishing outstanding). The acceptance rule and the timer read the
    # same rows, so a state in which a change can be queued, or left
    # waiting, is always one the timer covers (hosted_request_timeout has
    # a row for such a request in each, which the contract test checks).
    # A Waive or a Cancel queues a teardown only in a state Remove app
    # accepts too: In review, Finishing or Cancelled.
    def change_states(kind)
      CHANGE_COMMANDS.fetch(kind)
      @change_states ||= begin
        rows = Contract.state_machine.fetch("groups").flat_map { |group| group.fetch("rows") }
          .select { |row| row.fetch("refusal").nil? && row.fetch("from") }
        states = rows.select { |row| CHANGE_COMMANDS.value?(row.fetch("command")) }.map { |row| row.fetch("from") }.uniq
        loop do
          reached = rows.select { |row| states.include?(row.fetch("from")) }.filter_map { |row| row["to"] }
          break if (reached - states).empty?

          states |= reached
        end
        states.freeze
      end
    end

    # Recover the last request the helper restart interrupted, including
    # rows written before this release. Completed and held tasks need no
    # further lookup on each timer pass.
    def timeout_candidates(workspace_id)
      scope = HelperRequest.where(workspace_id: workspace_id)
      held_tasks = Hold.where(workspace_id: workspace_id, closed_at: nil).select(:task_id)
      waiting = Task.where(workspace_id: workspace_id, state: WAITS.values.map(&:first)).where.not(id: held_tasks)
      interrupted = scope.where(kind: WORK_KINDS, state: "failed", result: HelperRequest::INTERRUPTED_RESULT)
        .where("params->>'task_id' IN (?)", waiting.select("tasks.id::text"))
        .where(<<~SQL.squish)
          NOT EXISTS (
            SELECT 1 FROM helper_requests newer
            WHERE newer.workspace_id = helper_requests.workspace_id AND newer.kind = helper_requests.kind
              AND newer.params->>'task_id' = helper_requests.params->>'task_id'
              AND (newer.requested_at, newer.id) > (helper_requests.requested_at, helper_requests.id)
          )
        SQL
      scope.where(kind: TIMED_KINDS, state: UNFINISHED).or(interrupted)
    end

    # The requests hosted_request_timeout is due on at at, oldest due
    # first, each as [request, task, action, due_at]: waiting, with no
    # progress for SILENCE seconds, and either for an open deploy whose
    # task is in the state the request waits in and has no open hold, or a
    # set_share or remove_app request, which waits held or not in any
    # state its command is accepted in (change_states; gate 9).
    def due_requests(workspace_id, at, limit:)
      timeout_candidates(workspace_id)
        .where(updated_at: ..(at - SILENCE)).order(:updated_at, :id).filter_map do |request|
          task = Task.find_by(workspace_id: workspace_id, id: request.params["task_id"])
          action = task && Action.find_by(workspace_id: workspace_id, id: request.params["action_id"], task_id: task.id)
          next unless action
          if CHANGE_KINDS.include?(request.kind)
            next unless change_states(request.kind).include?(task.state)
          else
            state, action_states = WAITS.fetch(request.kind)
            next unless task.state == state && action_states.include?(action.state) && !Holds.held?(task)
          end

          [ request, task, action, request.updated_at + SILENCE ]
        end.first(limit)
    end

    # Holds the task of a request that fell silent, as the timer, at its
    # due time; a Share or Remove app ends in Live app change failed.
    def time_out(ctx, request, task, action, due_at)
      return time_out_change(ctx, request, due_at) if CHANGE_KINDS.include?(request.kind)

      cause = if request.kind == DEPLOY_APP && UNFINISHED.include?(request.state) && helper_running?(task.workspace_id, ctx.at)
        "hosting_unreachable"
      else
        "no_helper_running"
      end
      Timers.as_timer(ctx, "hosted_request_timeout", due_at) do |timer_ctx|
        hold(timer_ctx, task, HOLD_OF.fetch(request.kind), action, cause: cause)
      end
    end

    # --- the Live app card (FR-181) ----------------------------------------

    # What each owner button of the card does is decided when its command
    # runs (Remove app's scope, the build or deploy a Try again or a Waive
    # answers, the Share a toggle changes). The card therefore names the
    # revision it was drawn from: the seq of the last event about the
    # deploy, its own and its holds' (a start, a receipt, a share, a
    # removal, a hold opened or closed). An owner's card command on a task
    # with Deploy a live app must say what it was drawn from: the card
    # (live_app_revision), refused invalid_state with CARD_CHANGED when the
    # deploy has moved on since, or the Needs you item it answers
    # (binding, which SolutionBinding checks against the open item, its
    # revision and the values listed). One that names neither is refused
    # with CARD_UNSEEN and does nothing: no released Mac has had a live
    # app (no hosting service was deployed before this check), so nothing
    # is checked "against the state now". One place for every card command
    # (CARD_COMMANDS), before the command's own checks.
    CARD_CHANGED = "The Live app card changed after you chose this, so nothing was done. Look at the card again " \
                   "and choose.".freeze
    CARD_UNSEEN = "This request does not say which Live app card it was chosen on, so nothing was done. Update the " \
                  "Leverage app, then choose again.".freeze
    CARD_COMMANDS = { "approve_action" => :action, "stop_action" => :action, "waive_action" => :action,
                      "retry_build" => :action, "retry_deploy" => :action, "set_app_share" => :action,
                      "remove_app" => :action, "rename_app" => :action, "read_app_name" => :action,
                      "retry_snapshot" => :task, "return_for_rework" => :task }.freeze

    def card_revision(action)
      holds = Hold.where(workspace_id: action.workspace_id, task_id: action.task_id)
        .where("action_id = ? OR (action_id IS NULL AND reason = 'snapshot_failed')", action.id).pluck(:id)
      Event.where(workspace_id: action.workspace_id, subject_id: [ action.id, *holds ]).maximum(:seq) || 0
    end

    def card_refusal(ctx)
      request = ctx.request
      target = CARD_COMMANDS[request.command]
      return unless target && ctx.workspace

      action = if target == :action
        Action.find_by(workspace_id: ctx.workspace.id, id: request.params["id"])
      else
        Action.find_by(workspace_id: ctx.workspace.id, task_id: request.params["id"], kind: DEPLOY)
      end
      shown = request.params["live_app_revision"]
      reason = if shown.nil?
        CARD_UNSEEN if deploy?(action) && request.caller_kind == "owner" && request.params["binding"].blank?
      elsif !(deploy?(action) && card_revision(action) == shown)
        CARD_CHANGED
      end
      reason && Transitions::Refusal.new(code: "invalid_state", reason: reason)
    end

    STEPS = { "contracted" => "snapshot", "awaiting_build" => "build", "requested" => "waiting_for_approval",
              "approved" => "uploading", "started" => "deploying", "waived" => "waived", "revoked" => "cancelled",
              "stopped" => "failed" }.freeze

    # The task page's live_app: what the card shows, read from the action's
    # state, its holds, its requests' progress, the receipt and the app
    # events since it. nil for a task with no Deploy a live app.
    def card(task)
      action = Actions.for_task(task).find_by(kind: DEPLOY)
      return unless action

      hold = Hold.where(workspace_id: task.workspace_id, task_id: task.id, closed_at: nil, reason: HOLD_REASONS + [ "action_stopped" ])
        .order(:opened_at, :id).to_a.find { |open| open.action_id == action.id || open.action_id.nil? && open.reason == "snapshot_failed" }
      pending = pending_change(task, action)
      shared = shared?(action)
      unconfirmed = share_unconfirmed?(task, action)
      remove = remove_offered?(task, action, pending: pending)
      retry_item = teardown_retry(action)&.first if remove && app_guard(action) == "teardown_failed"
      { action_id: action.id, workspace_id: task.workspace_id, revision: card_revision(action), step: card_step(task, action, hold),
        helper_step: helper_step(task, action), cause: hold && cause_of(hold),
        address: action.app_address, shared: shared, share_unconfirmed: unconfirmed, pending: pending, awaiting_change_acknowledgment: change_unacknowledged?(action),
        share_offered: share_offered?(task, action, shared: shared, pending: pending),
        make_private_offered: make_private_offered?(task, action, shared: shared, pending: pending, unconfirmed: unconfirmed),
        remove_offered: remove, remove_retry_item_id: retry_item&.id,
        rename_offered: rename_offered?(task, action, pending: pending) }
    end

    def card_step(task, action, hold)
      return "failed" if hold
      return "not_started" if action.state == "contracted" && task.state != "in_review"
      return (live_app?(action) ? "live" : "removed") if action.state == "done"

      STEPS.fetch(action.state)
    end

    def helper_step(task, action)
      request = WORK_KINDS.filter_map { |kind| unfinished(task, kind, action: action).order(:updated_at).last }.max_by(&:updated_at)
      request&.progress&.last&.fetch("step", nil)
    end

    # A hosted hold's cause is its item's; a stop's, the hold's detail.
    def cause_of(hold)
      return hold.detail if hold.reason == "action_stopped"

      InboxItem.where(hold_id: hold.id).order(:opened_at).last&.facts&.fetch("cause", nil)
    end

    def shared?(action)
      receipt = Event.where(workspace_id: action.workspace_id, subject_id: action.id, type: "action.reported_done").maximum(:seq)
      return false unless receipt

      last = Event.where(workspace_id: action.workspace_id, subject_id: action.id, type: "app.share_set").where("seq > ?", receipt)
        .order(:seq).last
      last ? last.payload["shared"] == true : false
    end

    # --- holds --------------------------------------------------------------

    def open_hold(task, reason)
      Hold.find_by(workspace_id: task.workspace_id, task_id: task.id, reason: reason, closed_at: nil)
    end

    # Opens a hosted apps hold with its Needs you item, whose facts name the
    # action and the cause.
    # A snapshot_failed hold names its action in its facts only: In review
    # a contract edit may replace the action's definition (Actions.create_for)
    # before the hold closes.
    def hold(ctx, task, reason, action, cause:, **as)
      action_id = action.id unless reason == "snapshot_failed"
      Holds.open(ctx, task: task, reason: reason, action_id: action_id, facts: { action_id: action.id, cause: cause }, **as)
    end
  end
end
