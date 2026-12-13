module Leverage
  module Transitions
    # The served commands, in the groups the state-table tests use.
    # An entry is the class
    # Leverage::Transitions::Entries::<Command>, in
    # transitions/entries/<command>.rb, resolved when first used.
    module Table
      # A command with no entry.
      class UnknownCommand < StandardError; end

      TASK_LOOP = %w[
        add_task complete_contract claim acknowledge_briefing acknowledge_review_briefing start_criterion pass_criterion
        submit claim_review release_review pass_review fail_review release heartbeat heartbeat_review cancel
        allow_another_round add_comment record_transcript
      ].freeze
      TIMERS = %w[
        builder_lease_expiry review_lease_expiry command_key_retention credential_hold_release seat_run_placement
        check_queue_timeout check_run_timeout contract_draft_job_queue_timeout contract_draft_job_run_timeout
        orchestrator_offline reviewer_eligibility question_job_queue_timeout question_job_run_timeout reclaim_wait usage_read_due agent_restart
        hosted_request_timeout mention_attempt_expiry
      ].freeze
      SIGN_IN = %w[create_owner sign_in sign_out issue_seat_token issue_landing_prompt].freeze
      ACCOUNTS = %w[
        issue_helper_token add_credential verify_credential install_tool connect_seat start_seat stop_seat remove_seat
        report_request_progress report_request_result report_run_started report_run_stopped
      ].freeze
      HANDOFF = %w[report_limit report_signed_out sign_in_again].freeze
      OWNER_CONTROLS = %w[promote edit_contract hold resume pause_seat resume_seat change_seat].freeze
      RULES = %w[add_rule save_rule enable_rule disable_rule revert_rule remove_rule install_shipped_rules].freeze
      CHECKS = %w[rerun_check override_check].freeze
      JOBS = %w[declare_capabilities draft_contract claim_job submit_job_result report_job_limit report_job_signed_out].freeze
      FINISHING = %w[
        request_action grant_action_lease approve_action stop_action start_action report_action_done waive_action
        mark_action_done offer_task_again return_for_rework overturn_approval
      ].freeze
      QUESTIONS = %w[ask_question request_access answer_question overturn_answer grant_access save_access_response mark_access_response_read].freeze
      PROJECTS = %w[
        report_cost create_project edit_brief pause_project resume_project set_project_build_commands change_budget change_task_priority
        change_task_project change_task_cap install_imaginarium_project
      ].freeze
      WORKSPACE = %w[add_inbox_note delete_content change_workspace_settings].freeze
      CREDENTIALS = %w[
        rename_credential set_spend_ceiling remove_credential reorder_credentials refresh_usage report_reading
      ].freeze
      CHAT = %w[post_chat_message start_mention reply_to_mention report_mention_cost fail_mention delete_chat_message withdraw_mention ask_mention_again
        reply_to_agent_mention dismiss_agent_mention set_delegate clear_delegate report_mention_limit report_mention_signed_out].freeze
      VIEWS = %w[create_label change_label remove_label set_task_labels save_view remove_view install_default_views].freeze
      TAGS = %w[add_tag change_tag remove_tag resolve_tag downgrade_tag offer_blocked_task_again remove_wait].freeze
      # Hosted apps (PRD FR-170 to FR-188): the helper's reports and the
      # owner's answers and controls; its timer is among TIMERS.
      HOSTED_APPS = %w[
        record_work_snapshot report_snapshot_failed retry_snapshot record_image_digest report_build_unavailable
        retry_build record_deploy_receipt report_deploy_failed retry_deploy set_app_share remove_app rename_app read_app_name
      ].freeze
      COMMANDS = (TASK_LOOP + TIMERS + SIGN_IN + ACCOUNTS + HANDOFF + OWNER_CONTROLS + RULES + CHECKS + JOBS +
        FINISHING + QUESTIONS + PROJECTS + WORKSPACE + CREDENTIALS + HOSTED_APPS + TAGS + CHAT + VIEWS).freeze

      @overrides = {}

      class << self
        def include?(command) = COMMANDS.include?(command.to_s)

        def class_name(command)
          "Leverage::Transitions::Entries::#{command.to_s.camelize}"
        end

        # The entry class of a command. Raises UnknownCommand for a command
        # with no entry.
        def entry_for(command)
          command = command.to_s
          raise UnknownCommand, "#{command} has no entry" unless include?(command)
          return @overrides.fetch(command) if @overrides.key?(command)

          class_name(command).constantize
        end

        # Tests only: answers these entries for these commands inside the
        # block, so the pipeline can be proven before the real entries exist.
        def with_entries(entries)
          unknown = entries.keys.map(&:to_s).reject { |command| include?(command) }
          raise UnknownCommand, "commands with no entry: #{unknown.join(", ")}" unless unknown.empty?

          saved = @overrides
          @overrides = saved.merge(entries.transform_keys(&:to_s))
          yield
        ensure
          @overrides = saved if saved
        end
      end
    end
  end
end
