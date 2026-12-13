module Leverage
  module Http
    # The operations served, each to its controller and action (milestone 2
    # plan §2.1, §2.3, IN-1; the later milestones are grouped below).
    # config/routes.rb draws one route per entry with the registry's method
    # and path, so no path is typed anywhere else; every other registry
    # operation has no route and answers 404 (test/interfaces/seams_test.rb).
    module RouteTable
      ROUTES = {
        # Agent: the sixteen calls of plan §2.3.
        "get_next" => "v1/agent/next#show",
        "get_command" => "v1/agent/commands#show",
        "create_task" => "v1/agent/tasks#create",
        "claim_next_task" => "v1/agent/tasks#claim_next",
        "get_task_briefing" => "v1/agent/tasks#briefing",
        "acknowledge_task_briefing" => "v1/agent/tasks#acknowledge_briefing",
        "heartbeat_task" => "v1/agent/tasks#heartbeat",
        "start_criterion" => "v1/agent/criteria#start",
        "pass_criterion" => "v1/agent/criteria#pass",
        "submit_task" => "v1/agent/tasks#submit",
        "release_task" => "v1/agent/tasks#release",
        "add_comment" => "v1/agent/tasks#add_comment",
        "claim_next_review" => "v1/agent/reviews#claim_next",
        "heartbeat_review" => "v1/agent/reviews#heartbeat",
        "release_review" => "v1/agent/reviews#release",
        "get_review_briefing" => "v1/agent/reviews#briefing",
        "acknowledge_review_briefing" => "v1/agent/reviews#acknowledge_briefing",
        "give_verdict" => "v1/agent/reviews#verdict",
        # Infrastructure.
        "get_health" => "v1/health#show",
        # Owner.
        "get_setup_state" => "v1/owner/setup#show",
        "create_owner" => "v1/owner/setup#create",
        "get_owner_identity" => "v1/owner/sessions#show",
        "exchange_hosted_session" => "v1/owner/sessions#hosted",
        "sign_in_owner" => "v1/owner/sessions#create",
        "sign_out_owner" => "v1/owner/sessions#sign_out",
        "get_owner_command" => "v1/owner/commands#show",
        "list_events" => "v1/owner/events#index",
        "get_chat" => "v1/agent/chat#index",
        "get_project_board" => "v1/agent/board#show",
        "get_owner_chat" => "v1/owner/chat#index",
        "post_chat_message" => "v1/owner/chat#create",
        "delete_chat_message" => "v1/owner/chat#delete_content",
        "get_mention" => "v1/agent/mentions#show",
        "start_mention" => "v1/agent/mentions#start",
        "reply_to_mention" => "v1/agent/mentions#reply",
        "report_mention_cost" => "v1/agent/mentions#cost",
        "fail_mention" => "v1/agent/mentions#fail_attempt",
        "withdraw_mention" => "v1/owner/mentions#withdraw",
        "ask_mention_again" => "v1/owner/mentions#ask_again",
        "reply_to_agent_mention" => "v1/owner/mentions#reply",
        "dismiss_agent_mention" => "v1/owner/mentions#dismiss",
        "set_delegate" => "v1/owner/tasks#set_delegate",
        "clear_delegate" => "v1/owner/tasks#clear_delegate",
        "get_agent_floor" => "v1/owner/direction#floor",
        "search_workspace" => "v1/owner/direction#search",
        "get_board" => "v1/owner/board#show",
        "get_imaginarium_catalog" => "v1/owner/imaginarium_catalogs#show",
        "get_task" => "v1/owner/tasks#show",
        "add_task_comment" => "v1/owner/tasks#add_comment",
        "list_seats" => "v1/owner/seats#index",
        "list_credentials" => "v1/owner/credentials#index",
        "get_system_health" => "v1/owner/health#show",
        "get_helper_request" => "v1/owner/helper_requests#show",
        "add_task" => "v1/owner/tasks#create",
        "complete_contract" => "v1/owner/tasks#complete_contract",
        "cancel_task" => "v1/owner/tasks#cancel",
        "allow_another_round" => "v1/owner/tasks#allow_another_round",
        "connect_seat" => "v1/owner/seats#create",
        "start_seat" => "v1/owner/seats#start",
        "stop_seat" => "v1/owner/seats#stop",
        "remove_seat" => "v1/owner/seats#remove",
        "issue_helper_token" => "v1/owner/helpers#create",
        "add_credential" => "v1/owner/credentials#create",
        "verify_credential" => "v1/owner/credentials#verify",
        "install_tool" => "v1/owner/tools#install",
        # Helper.
        "get_helper_next" => "v1/helper/next#show",
        "list_helper_credentials" => "v1/helper/credentials#index",
        "report_request_progress" => "v1/helper/requests#progress",
        "report_request_result" => "v1/helper/requests#result",
        "issue_seat_token" => "v1/helper/seats#seat_token",
        "report_run_started" => "v1/helper/seats#run_started",
        "report_run_stopped" => "v1/helper/seats#run_stopped",
        # Milestone 3's eleven (its plan §2.3, HT-6).
        "report_limit" => "v1/helper/credentials#limit_reached",
        "report_signed_out" => "v1/helper/credentials#signed_out",
        "sign_in_again" => "v1/owner/credentials#sign_in",
        "add_inbox_note" => "v1/owner/inbox#add_note",
        "get_inbox_navigation" => "v1/owner/inbox#navigation",
        "list_inbox" => "v1/owner/inbox#index",
        "promote_task" => "v1/owner/tasks#promote",
        "edit_contract" => "v1/owner/tasks#contract",
        "hold_task" => "v1/owner/tasks#hold",
        "resume_task" => "v1/owner/tasks#resume",
        "pause_seat" => "v1/owner/seats#pause",
        "resume_seat" => "v1/owner/seats#resume",
        "change_seat" => "v1/owner/seats#change",
        # Milestone 4's twelve (its plan §2.3, RT-6).
        "claim_next_job" => "v1/agent/jobs#claim_next",
        "submit_job_result" => "v1/agent/jobs#result",
        "list_rules" => "v1/owner/rules#index",
        "add_rule" => "v1/owner/rules#create",
        "save_rule" => "v1/owner/rules#versions",
        "enable_rule" => "v1/owner/rules#enable",
        "disable_rule" => "v1/owner/rules#disable",
        "revert_rule" => "v1/owner/rules#revert",
        "remove_rule" => "v1/owner/rules#remove",
        "rerun_check" => "v1/owner/rule_checks#rerun",
        "override_check" => "v1/owner/rule_checks#override",
        "draft_contract" => "v1/owner/tasks#draft_contract",
        # Milestone 5's thirty (its plan §2.3, AT-6).
        "ask_question" => "v1/agent/questions#create",
        "get_question" => "v1/agent/questions#show",
        "request_access" => "v1/agent/tasks#access",
        "get_access_response" => "v1/agent/tasks#access_response",
        "report_cost" => "v1/agent/tasks#cost",
        "start_action" => "v1/agent/actions#start",
        "report_action_done" => "v1/agent/actions#done",
        "list_decisions" => "v1/owner/decisions#index",
        "get_workspace_export" => "v1/owner/exports#show",
        "list_labels" => "v1/owner/labels#index",
        "create_label" => "v1/owner/labels#create",
        "change_label" => "v1/owner/labels#change",
        "remove_label" => "v1/owner/labels#remove",
        "set_task_labels" => "v1/owner/tasks#set_labels",
        "list_views" => "v1/owner/views#index",
        "save_view" => "v1/owner/views#save",
        "get_view_tasks" => "v1/owner/views#tasks",
        "remove_view" => "v1/owner/views#remove",
        "list_projects" => "v1/owner/projects#index",
        "create_project" => "v1/owner/projects#create",
        "edit_brief" => "v1/owner/projects#brief",
        "pause_project" => "v1/owner/projects#pause",
        "resume_project" => "v1/owner/projects#resume",
        "set_project_build_commands" => "v1/owner/projects#build_commands",
        "change_budget" => "v1/owner/projects#budget",
        "delete_project_content" => "v1/owner/projects#delete_content",
        "change_task_priority" => "v1/owner/tasks#priority",
        "change_task_project" => "v1/owner/tasks#project",
        "change_task_cap" => "v1/owner/tasks#cap",
        "return_for_rework" => "v1/owner/tasks#rework",
        "offer_task_again" => "v1/owner/tasks#offer_again",
        "grant_access" => "v1/owner/tasks#grant_access",
        "add_tag" => "v1/owner/tasks#add_tag",
        "change_tag" => "v1/owner/tasks#change_tag",
        "remove_tag" => "v1/owner/tasks#remove_tag",
        "resolve_task_tag" => "v1/owner/tasks#resolve_tag",
        "offer_blocked_task_again" => "v1/owner/tasks#offer_blocked_again",
        "remove_wait" => "v1/owner/tasks#remove_wait",
        "resolve_tag" => "v1/agent/tasks#resolve_tag",
        "downgrade_tag" => "v1/agent/tasks#downgrade_tag",
        "save_access_response" => "v1/owner/tasks#save_access_response",
        "delete_task_content" => "v1/owner/tasks#delete_content",
        "answer_question" => "v1/owner/questions#answer",
        "overturn_answer" => "v1/owner/questions#overturn",
        "approve_action" => "v1/owner/actions#approve",
        "stop_action" => "v1/owner/actions#stop",
        "waive_action" => "v1/owner/actions#waive",
        "mark_action_done" => "v1/owner/actions#mark_done",
        "overturn_approval" => "v1/owner/actions#overturn",
        "get_workspace_settings" => "v1/owner/settings#show",
        "change_workspace_settings" => "v1/owner/settings#update",
        # Milestone 6's six (its plan §2.3, CT-1).
        "rename_credential" => "v1/owner/credentials#rename",
        "set_spend_ceiling" => "v1/owner/credentials#ceiling",
        "remove_credential" => "v1/owner/credentials#remove",
        "reorder_credentials" => "v1/owner/credentials#reorder",
        "refresh_usage" => "v1/owner/credentials#refresh",
        "verify_all_credentials" => "v1/owner/credentials#verify_all",
        "report_reading" => "v1/helper/credentials#readings",
        # General role and landing prompt.
        "declare_capabilities" => "v1/agent/seats#declare_capabilities",
        "report_model" => "v1/agent/seats#report_model",
        "get_join" => "v1/agent/join#show",
        "issue_landing_prompt" => "v1/owner/seats#issue_landing_prompt",
        # Hosted apps (PRD FR-170 to FR-188): the helper's eight and the
        # owner's five.
        "record_work_snapshot" => "v1/helper/tasks#snapshot",
        "report_snapshot_failed" => "v1/helper/tasks#snapshot_failed",
        "record_image_digest" => "v1/helper/actions#image",
        "report_build_unavailable" => "v1/helper/actions#build_unavailable",
        "start_deploy" => "v1/helper/actions#start",
        "stop_deploy" => "v1/helper/actions#stop",
        "record_deploy_receipt" => "v1/helper/actions#receipt",
        "report_deploy_failed" => "v1/helper/actions#deploy_failed",
        "retry_snapshot" => "v1/owner/tasks#retry_snapshot",
        "retry_build" => "v1/owner/actions#retry_build",
        "retry_deploy" => "v1/owner/actions#retry_deploy",
        "set_app_share" => "v1/owner/actions#share",
        "remove_app" => "v1/owner/actions#remove_app",
        "rename_app" => "v1/owner/actions#rename",
        "read_app_name" => "v1/owner/actions#read_app_name",
        # Milestone 7, Analytics (FR-155 to FR-169).
        "get_analytics" => "v1/owner/analytics#show",
        # Run transcripts (FR-199 to FR-204).
        "get_task_runs" => "v1/agent/tasks#runs",
        "get_task_run_transcript" => "v1/agent/tasks#transcript",
        "record_transcript" => "v1/agent/tasks#record_transcript",
        "get_owner_task_run_transcript" => "v1/owner/tasks#transcript",
        # Agents that manage agents (FR-207 to FR-209).
        "connect_agent" => "v1/agent/agents#create",
        "list_agents" => "v1/agent/agents#index",
        "change_agent" => "v1/agent/agents#change",
        "pause_agent" => "v1/agent/agents#pause",
        "resume_agent" => "v1/agent/agents#resume",
        "remove_agent" => "v1/agent/agents#remove",
        "issue_agent_landing_prompt" => "v1/agent/agents#landing_prompt"
      }.freeze

      # One served operation as routes.rb draws it: verb is "get" or "post",
      # path the registry's path with {id} written :id.
      Route = Data.define(:operation_id, :verb, :path, :to)

      module_function

      def serves?(operation_id) = ROUTES.key?(operation_id)

      # The served operations, read from the registry; or those of table (a
      # test's own). Raises KeyError for a key that is not a registry
      # operation.
      def routes(table = ROUTES)
        operations = Contract.registry.fetch("operations").to_h { |operation| [ operation.fetch("operation_id"), operation ] }
        table.map do |operation_id, to|
          operation = operations.fetch(operation_id) { raise KeyError, "#{operation_id} is not a registry operation" }
          Route.new(operation_id: operation_id, verb: operation.fetch("method").downcase,
                    path: operation.fetch("path").gsub(/\{([a-z]+)\}/, ':\1'), to: to)
        end
      end
    end
  end
end
