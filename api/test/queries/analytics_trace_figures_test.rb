require "test_helper"
require_relative "../support/trace_runner"

# docs/analytics/PRD.md, "Done when", Arithmetic: "For every golden trace,
# each figure equals the value written by hand for it in the test"
# (FR-168, FR-169). analytics_traces_test.rb holds the read to the other
# reads; this test holds it to values counted from each trace's own
# expected events, over All time and All projects.
#
# Each value below names the events it counts, by the trace's @event
# references, and sums its amounts in the comment. A figure a trace leaves
# out is 0. BY_HAND holds the counts and the reported tokens and spend. A
# trace fixes the order of its times but not their lengths (the runner
# binds each @t to the database's clock as the command runs), so a
# duration is written as the two @t it spans (DONE_BY_HAND, IDEAS_BY_HAND)
# and measured on the instants the runner bound them to.
#
# The counts follow the read's definitions: an event about a task counts
# for Throughput, Reviews, Outward actions and questions; who added a task
# is the gallery for a task.created with an imaginarium_entry, else an
# agent for a seat's, else the owner; a failed review naming no failed
# rule check counts under criteria; an interruption is a
# credential.limit_reached, or a credential.signed_out naming a seat; and
# every cost.reported counts in Spend.
class AnalyticsTraceFiguresTest < ActiveSupport::TestCase
  A = Leverage::Reads::Analytics
  TRACES = Dir[Leverage::Contract.root.join("traces", "*.json").to_s].map { |path| File.basename(path, ".json") }.sort.freeze

  # Every figure checked, by its path in the read's answer.
  CHECKED = %w[
    throughput.added.total throughput.added.by_owner throughput.added.from_gallery throughput.added.by_agent
    throughput.ready throughput.done throughput.cancelled throughput.returned throughput.returned_for_rework
    throughput.released throughput.lease_expired
    reviews.passed reviews.failed reviews.failed_under_criteria reviews.reassigned reviews.rounds_exceeded
    reviews.review_released reviews.review_lease_expired
    interruptions.total interruptions.restarts.queued interruptions.restarts.exhausted interruptions.restarts.reset
    spend.tokens spend.spend
    outward_actions.requested outward_actions.reported_done outward_actions.marked_done outward_actions.waived
    outward_actions.stopped outward_actions.withdrawn outward_actions.revoked outward_actions.approvals_overturned
    outward_actions.answers_overturned outward_actions.approved_by_owner outward_actions.approved_by_orchestrator
    waiting.questions.asked
  ].freeze

  # Trace => figure => value; the event numbers are the trace's @event:n.
  BY_HAND = {
    "01-happy-path" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.done: @event:14
      "throughput.done" => 1,
      # review.passed: @event:13
      "reviews.passed" => 1,
      # cost.reported @event:15: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "02-failed-review-rework" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.done: @event:28
      "throughput.done" => 1,
      # review.passed: @event:27
      "reviews.passed" => 1,
      # review.failed: @event:18; naming no failed rule check: @event:18
      "reviews.failed" => 1, "reviews.failed_under_criteria" => 1,
      # cost.reported @event:20, @event:29: tokens 1200 + 1200 = 2400
      #   spend 0.42 + 0.42 = 0.84
      "spend.tokens" => 2400, "spend.spend" => 0.84
    },
    "03-stop-rework-pass-approve-done" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.done: @event:51
      "throughput.done" => 1,
      # task.returned_for_rework: @event:27
      "throughput.returned_for_rework" => 1,
      # review.passed: @event:13, @event:37
      "reviews.passed" => 2,
      # action.requested: @event:14, @event:38
      "outward_actions.requested" => 2,
      # action.reported_done: @event:50
      "outward_actions.reported_done" => 1,
      # action.stopped: @event:23
      "outward_actions.stopped" => 1,
      # action.withdrawn: @event:29
      "outward_actions.withdrawn" => 1,
      # action.approved: by the owner none; by a seat @event:47
      "outward_actions.approved_by_orchestrator" => 1,
      # cost.reported @event:15, @event:22, @event:39, @event:46: tokens 1200 + 300 + 1200 + 300 = 3000
      #   spend 0.42 + 0.05 + 0.42 + 0.05 = 0.94
      "spend.tokens" => 3000, "spend.spend" => 0.94
    },
    "04-two-actions-custom-rule" => {
      # task.created: owner @event:2, @event:12
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:5, @event:15
      "throughput.ready" => 2,
      # task.done: @event:58
      "throughput.done" => 1,
      # review.passed: @event:21
      "reviews.passed" => 1,
      # action.requested: @event:22, @event:23
      "outward_actions.requested" => 2,
      # action.reported_done: @event:55, @event:57
      "outward_actions.reported_done" => 2,
      # action.approved: by the owner none; by a seat @event:42, @event:48
      "outward_actions.approved_by_orchestrator" => 2,
      # cost.reported @event:24, @event:34, @event:41, @event:47: tokens 1200 + 300 + 300 + 300 = 2100
      #   spend 0.42 + 0.05 + 0.05 + 0.05 = 0.57
      "spend.tokens" => 2100, "spend.spend" => 0.57
    },
    "05-limit-handoff" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.done: @event:23
      "throughput.done" => 1,
      # review.passed: @event:22
      "reviews.passed" => 1,
      # credential.limit_reached: @event:11, @event:13; credential.signed_out naming a seat: none
      "interruptions.total" => 2,
      # cost.reported @event:24: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "06-signed-out-hold-verify" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.done: @event:26
      "throughput.done" => 1,
      # review.passed: @event:25
      "reviews.passed" => 1,
      # credential.limit_reached: none; credential.signed_out naming a seat: @event:11
      "interruptions.total" => 1,
      # cost.reported @event:27: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "07-pending-gate-check-error-override" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:15
      "throughput.ready" => 1
    },
    "08-lease-expiry-and-cancel" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.cancelled: @event:14
      "throughput.cancelled" => 1,
      # task.lease_expired: @event:11
      "throughput.lease_expired" => 1
    },
    "09-core-loop-no-rules" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.done: @event:26
      "throughput.done" => 1,
      # review.passed: @event:25
      "reviews.passed" => 1,
      # review.failed: @event:15; naming no failed rule check: @event:15
      "reviews.failed" => 1, "reviews.failed_under_criteria" => 1,
      # cost.reported @event:17, @event:27: tokens 1200 + 1200 = 2400
      #   spend 0.42 + 0.42 = 0.84
      "spend.tokens" => 2400, "spend.spend" => 0.84
    },
    "10-leases-no-rules" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.cancelled: @event:58
      "throughput.cancelled" => 1,
      # task.released: @event:6
      "throughput.released" => 1,
      # task.lease_expired: @event:9
      "throughput.lease_expired" => 1,
      # review.lease_expired: @event:16
      "reviews.review_lease_expired" => 1,
      # review.failed: @event:19, @event:28, @event:37, @event:52; naming no failed rule check: @event:19,
      #   @event:28, @event:37, @event:52
      "reviews.failed" => 4, "reviews.failed_under_criteria" => 4,
      # hold.opened with reason rounds_exceeded: @event:40, @event:55
      "reviews.rounds_exceeded" => 2,
      # cost.reported @event:21, @event:30, @event:39, @event:54: tokens 1200 + 1200 + 1200 + 1200 = 4800
      #   spend 0.42 + 0.42 + 0.42 + 0.42 = 1.68
      "spend.tokens" => 4800, "spend.spend" => 1.68
    },
    "11-limit-handoff-no-rules" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.done: @event:22
      "throughput.done" => 1,
      # review.passed: @event:21
      "reviews.passed" => 1,
      # credential.limit_reached: @event:10, @event:12; credential.signed_out naming a seat: none
      "interruptions.total" => 2,
      # cost.reported @event:23: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "12-signed-out-hold-verify-no-rules" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.done: @event:25
      "throughput.done" => 1,
      # review.passed: @event:24
      "reviews.passed" => 1,
      # credential.limit_reached: none; credential.signed_out naming a seat: @event:10
      "interruptions.total" => 1,
      # cost.reported @event:26: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "13-limit-next-signed-out-no-rules" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.done: @event:26
      "throughput.done" => 1,
      # review.passed: @event:25
      "reviews.passed" => 1,
      # credential.limit_reached: @event:10; credential.signed_out naming a seat: none
      "interruptions.total" => 1,
      # cost.reported @event:27: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "14-handoff-edges-no-rules" => {
      # task.created: owner @event:1, @event:7, @event:13
      "throughput.added.total" => 3, "throughput.added.by_owner" => 3,
      # task.ready: @event:3, @event:9, @event:15
      "throughput.ready" => 3,
      # task.done: @event:64, @event:79
      "throughput.done" => 2,
      # task.cancelled: @event:81
      "throughput.cancelled" => 1,
      # task.lease_expired: @event:46
      "throughput.lease_expired" => 1,
      # review.passed: @event:63, @event:78
      "reviews.passed" => 2,
      # review.released: @event:62
      "reviews.review_released" => 1,
      # review.failed: @event:68; naming no failed rule check: @event:68
      "reviews.failed" => 1, "reviews.failed_under_criteria" => 1,
      # credential.limit_reached: @event:19, @event:26, @event:28, @event:30, @event:32, @event:34,
      #   @event:59; credential.signed_out naming a seat: @event:61
      "interruptions.total" => 8,
      # cost.reported @event:65, @event:70, @event:80: tokens 1200 + 1200 + 1200 = 3600
      #   spend 0.42 + 0.42 + 0.42 = 1.26
      "spend.tokens" => 3600, "spend.spend" => 1.26
    },
    "15-owner-controls-no-rules" => {
      # task.created: owner @event:1, @event:72
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:5, @event:21, @event:60, @event:74
      "throughput.ready" => 4,
      # task.done: @event:70, @event:89
      "throughput.done" => 2,
      # task.returned: @event:19, @event:55
      "throughput.returned" => 2,
      # task.released: @event:79
      "throughput.released" => 1,
      # review.passed: @event:69, @event:88
      "reviews.passed" => 2,
      # review.failed: @event:30, @event:39, @event:48; naming no failed rule check: @event:30, @event:39,
      #   @event:48
      "reviews.failed" => 3, "reviews.failed_under_criteria" => 3,
      # hold.opened with reason rounds_exceeded: @event:51
      "reviews.rounds_exceeded" => 1,
      # cost.reported @event:32, @event:41, @event:50, @event:71, @event:90: tokens 1200 + 1200 + 1200 +
      #   1200 + 1200 = 6000
      #   spend 0.42 + 0.42 + 0.42 + 0.42 + 0.42 = 2.10
      "spend.tokens" => 6000, "spend.spend" => 2.1
    },
    "16-model-gate-and-draft" => {
      # task.created: owner @event:1, @event:23
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:22, @event:37
      "throughput.ready" => 2,
      # task.cancelled: @event:38, @event:39
      "throughput.cancelled" => 2,
      # cost.reported @event:9, @event:20, @event:27, @event:35: tokens 400 + 420 + 900 + 380 = 2100
      #   spend 0 + 0 + 0 + 0 = 0
      "spend.tokens" => 2100, "spend.spend" => 0.0
    },
    "17-submit-rule-rerun-and-override" => {
      # task.created: owner @event:2, @event:59
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:5, @event:62
      "throughput.ready" => 2,
      # task.done: @event:79, @event:84
      "throughput.done" => 2,
      # review.passed: @event:78, @event:83
      "reviews.passed" => 2,
      # review.failed: @event:22; naming no failed rule check: @event:22
      "reviews.failed" => 1, "reviews.failed_under_criteria" => 1,
      # cost.reported @event:17, @event:24, @event:35, @event:42, @event:49, @event:75, @event:80,
      #   @event:85: tokens 300 + 1200 + 300 + 300 + 300 + 300 + 1200 + 1200 = 5100
      #   spend 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 = 0
      "spend.tokens" => 5100, "spend.spend" => 0.0
    },
    "18-claim-gate-done-gate-and-ends" => {
      # task.created: owner @event:2, @event:6
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:5, @event:9
      "throughput.ready" => 2,
      # task.cancelled: @event:56, @event:98
      "throughput.cancelled" => 2,
      # task.released: @event:23
      "throughput.released" => 1,
      # task.lease_expired: @event:78
      "throughput.lease_expired" => 1,
      # review.lease_expired: @event:91
      "reviews.review_lease_expired" => 1,
      # review.failed: @event:68; naming no failed rule check: none
      "reviews.failed" => 1,
      # cost.reported @event:16, @event:31, @event:38, @event:45, @event:67, @event:70: tokens 300 + 300 +
      #   300 + 300 + 300 + 1200 = 2700
      #   spend 0 + 0 + 0 + 0 + 0 + 0 = 0
      "spend.tokens" => 2700, "spend.spend" => 0.0
    },
    "19-provider-rule-offline-and-jobs" => {
      # task.created: owner @event:12, @event:23, @event:63
      "throughput.added.total" => 3, "throughput.added.by_owner" => 3,
      # task.ready: @event:22, @event:62, @event:89
      "throughput.ready" => 3,
      # task.done: @event:104
      "throughput.done" => 1,
      # task.cancelled: @event:106, @event:107
      "throughput.cancelled" => 2,
      # review.passed: @event:103
      "reviews.passed" => 1,
      # review.released: @event:95
      "reviews.review_released" => 1,
      # credential.limit_reached: @event:32, @event:69, @event:71, @event:94; credential.signed_out naming
      #   a seat: none
      "interruptions.total" => 4,
      # cost.reported @event:20, @event:57, @event:86, @event:105: tokens 400 + 400 + 400 + 1200 = 2400
      #   spend 0 + 0 + 0 + 0 = 0
      "spend.tokens" => 2400, "spend.spend" => 0.0
    },
    "20-questions-and-access" => {
      # task.created: owner @event:3
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:5
      "throughput.ready" => 1,
      # task.done: @event:63
      "throughput.done" => 1,
      # review.passed: @event:62
      "reviews.passed" => 1,
      # question.overturned: @event:33
      "outward_actions.answers_overturned" => 1,
      # question.asked: @event:8, @event:15, @event:22, @event:35, @event:48
      "waiting.questions.asked" => 5,
      # cost.reported @event:13, @event:20, @event:27, @event:64: tokens 60 + 60 + 60 + 0 = 180
      #   spend 0 + 0 + 0 + 0 = 0
      "spend.tokens" => 180, "spend.spend" => 0.0
    },
    "21-money-projects-escalation" => {
      # task.created: owner @event:3, @event:8, @event:52
      "throughput.added.total" => 3, "throughput.added.by_owner" => 3,
      # task.ready: @event:5, @event:10
      "throughput.ready" => 2,
      # task.done: @event:89, @event:117
      "throughput.done" => 2,
      # review.passed: @event:88, @event:116
      "reviews.passed" => 2,
      # task.reassigned: @event:77
      "reviews.reassigned" => 1,
      # question.asked: @event:31
      "waiting.questions.asked" => 1,
      # review.failed: @event:65, @event:75, @event:98, @event:107; naming no failed rule check:
      #   @event:65, @event:75, @event:98, @event:107
      "reviews.failed" => 4, "reviews.failed_under_criteria" => 4,
      # cost.reported @event:11, @event:20, @event:36, @event:48, @event:67, @event:78, @event:90,
      #   @event:100, @event:109, @event:118: tokens 30 + 70 + 150 + 10 + 0 + 0 + 5 + 0 + 0 + 5 = 270
      #   spend 3 + 7 + 15 + 1 + 0 + 0 + 0.25 + 0 + 0 + 0.25 = 26.50
      "spend.tokens" => 270, "spend.spend" => 26.5
    },
    "22-finishing-edges" => {
      # task.created: owner @event:2, @event:78, @event:137, @event:204, @event:238, @event:246
      "throughput.added.total" => 6, "throughput.added.by_owner" => 6,
      # task.ready: @event:4, @event:80, @event:139, @event:206, @event:240, @event:248
      "throughput.ready" => 6,
      # task.done: @event:74, @event:136, @event:199
      "throughput.done" => 3,
      # task.cancelled: @event:235, @event:269, @event:274
      "throughput.cancelled" => 3,
      # task.returned_for_rework: @event:163
      "throughput.returned_for_rework" => 1,
      # task.released: @event:39, @event:265
      "throughput.released" => 2,
      # task.lease_expired: @event:68
      "throughput.lease_expired" => 1,
      # review.passed: @event:12, @event:88, @event:147, @event:176, @event:214, @event:253
      "reviews.passed" => 6,
      # action.requested: @event:13, @event:14, @event:89, @event:90, @event:91, @event:148, @event:177,
      #   @event:215, @event:254
      "outward_actions.requested" => 9,
      # action.reported_done: @event:135
      "outward_actions.reported_done" => 1,
      # action.marked_done: @event:64, @event:72
      "outward_actions.marked_done" => 2,
      # action.waived: @event:122, @event:130, @event:198
      "outward_actions.waived" => 3,
      # action.stopped: @event:118, @event:126, @event:159, @event:191, @event:224
      "outward_actions.stopped" => 5,
      # action.withdrawn: @event:166
      "outward_actions.withdrawn" => 1,
      # action.revoked: @event:236, @event:270
      "outward_actions.revoked" => 2,
      # action.overturn_recorded: @event:77
      "outward_actions.approvals_overturned" => 1,
      # action.approved: by the owner @event:28, @event:229; by a seat @event:37, @event:104, @event:110,
      #   @event:116, @event:157, @event:263
      "outward_actions.approved_by_owner" => 2, "outward_actions.approved_by_orchestrator" => 6,
      # cost.reported @event:15, @event:24, @event:36, @event:92, @event:103, @event:109, @event:115,
      #   @event:149, @event:156, @event:178, @event:216, @event:223, @event:255, @event:262: tokens 0 +
      #   50 + 50 + 0 + 50 + 50 + 50 + 0 + 50 + 0 + 0 + 50 + 0 + 50 = 400
      #   spend 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 + 0 = 0
      "spend.tokens" => 400, "spend.spend" => 0.0
    },
    "23-owner-housekeeping" => {
      # task.created: owner @event:4, @event:7
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:6, @event:9
      "throughput.ready" => 2,
      # task.done: @event:26
      "throughput.done" => 1,
      # task.cancelled: @event:29
      "throughput.cancelled" => 1,
      # task.lease_expired: @event:19
      "throughput.lease_expired" => 1,
      # review.passed: @event:25
      "reviews.passed" => 1,
      # cost.reported @event:27: tokens 0 = 0
      #   spend 0 = 0
      "spend.tokens" => 0, "spend.spend" => 0.0
    },
    "24-reading-ends-a-limit-wait" => {
      # task.created: owner @event:1, @event:23
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:3, @event:25
      "throughput.ready" => 2,
      # task.done: @event:18
      "throughput.done" => 1,
      # review.passed: @event:17
      "reviews.passed" => 1,
      # credential.limit_reached: @event:7, @event:29, @event:40; credential.signed_out naming a seat:
      #   none
      "interruptions.total" => 3,
      # cost.reported @event:19: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "25-agent-adds-task" => {
      # task.created: a seat @event:1, @event:12
      "throughput.added.total" => 2, "throughput.added.by_agent" => 2,
      # task.ready: @event:11
      "throughput.ready" => 1,
      # task.cancelled: @event:18
      "throughput.cancelled" => 1,
      # cost.reported @event:9: tokens 350 = 350
      #   spend 0 = 0
      "spend.tokens" => 350, "spend.spend" => 0.0
    },
    "26-task-comments" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.cancelled: @event:7
      "throughput.cancelled" => 1
    },
    "27-agent-restart" => {
      # task.created: owner @event:9
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:11
      "throughput.ready" => 1,
      # seat.run_restart_queued: @event:1, @event:2, @event:3, @event:8
      "interruptions.restarts.queued" => 4,
      # seat.run_restart_exhausted: @event:4
      "interruptions.restarts.exhausted" => 1,
      # seat.run_restart_reset: @event:6, @event:16
      "interruptions.restarts.reset" => 2
    },
    "28-reclaimed-task-wait" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.cancelled: @event:12
      "throughput.cancelled" => 1,
      # task.lease_expired: @event:5
      "throughput.lease_expired" => 1
    },
    "29-hosted-app-deploy" => {
      # task.created: gallery @event:1
      "throughput.added.total" => 1, "throughput.added.from_gallery" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.done: @event:24
      "throughput.done" => 1,
      # review.passed: @event:12
      "reviews.passed" => 1,
      # action.requested: @event:16
      "outward_actions.requested" => 1,
      # action.reported_done: @event:23
      "outward_actions.reported_done" => 1,
      # action.approved: by the owner @event:19; by a seat none
      "outward_actions.approved_by_owner" => 1,
      # cost.reported @event:14: tokens 900 = 900
      #   spend 0 = 0
      "spend.tokens" => 900, "spend.spend" => 0.0
    },
    # Chat only: no event about a task, no interruption, restart or
    # cost.reported, so every figure is 0.
    "30-chat-mention-attempts" => {},
    # Chat only, as trace 30; its limit is the chat's limit on mentions
    # from one owner message, not a credential.limit_reached.
    "31-agent-mention-limit" => {},
    "32-mentioned-new-task" => {
      # task.created: a seat @event:5
      "throughput.added.total" => 1, "throughput.added.by_agent" => 1,
      # task.ready: @event:8
      "throughput.ready" => 1,
      # task.cancelled: @event:11
      "throughput.cancelled" => 1
    },
    "33-blocked-tag-claim" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.done: @event:19
      "throughput.done" => 1,
      # review.passed: @event:18
      "reviews.passed" => 1,
      # cost.reported @event:20: tokens 1200 = 1200
      #   spend 0.42 = 0.42
      "spend.tokens" => 1200, "spend.spend" => 0.42
    },
    "34-stale-solution-pick" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.cancelled: @event:15
      "throughput.cancelled" => 1
    },
    "35-blocked-release-and-offer" => {
      # task.created: owner @event:1, @event:2
      "throughput.added.total" => 2, "throughput.added.by_owner" => 2,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.cancelled: @event:18, @event:19
      "throughput.cancelled" => 2,
      # task.released: @event:8, @event:11, @event:15
      "throughput.released" => 3
    },
    "36-solution-job-withdrawn" => {
      # task.created: owner @event:2
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:4
      "throughput.ready" => 1,
      # task.cancelled: @event:18
      "throughput.cancelled" => 1,
      # cost.reported @event:7: tokens 30 = 30
      #   spend 3 = 3
      "spend.tokens" => 30, "spend.spend" => 3.0
    },
    "37-delegated-claim" => {
      # task.created: owner @event:1
      "throughput.added.total" => 1, "throughput.added.by_owner" => 1,
      # task.ready: @event:3
      "throughput.ready" => 1,
      # task.cancelled: @event:8
      "throughput.cancelled" => 1,
      # task.released: @event:6
      "throughput.released" => 1
    }
  }.freeze

  test "every golden trace has its figures written by hand, and only checked figures" do
    assert_equal TRACES, BY_HAND.keys.sort
    assert_empty BY_HAND.values.flat_map(&:keys) - CHECKED
  end

  TRACES.each do |name|
    test "#{name}: each figure equals the value written by hand" do
      runner = TraceRunner.new(name).run
      assert_empty runner.failures, runner.failures.join("\n")
      all = A.call(runner.workspace_id, period: "all_time", time_zone: "America/Los_Angeles")
      expected = BY_HAND.fetch(name)
      CHECKED.each do |figure|
        assert_equal expected.fetch(figure, 0), all.dig(*figure.split(".").map(&:to_sym)), "#{name}: #{figure}"
      end
    end
  end

  # Trace => its tasks Done, each [ start, done, rounds, first ], read by
  # hand from the trace's expected events:
  #
  # - start: the @t of the event its time to Done starts at (rule 7): the
  #   task.created of a task added to Backlog, or the task.promoted of one
  #   added to Ideas;
  # - done: the @t of its task.done (every task.done below has
  #   effective_at equal to at);
  # - rounds: that task.done's round plus one;
  # - first: whether it was Done at the first review, that is every one
  #   of its review.passed, review.failed and task.returned_for_rework
  #   events is a review.passed, and no check at task.before_done failed.
  #   No golden trace has a failed task.before_done check on a task that
  #   reaches Done: the only one (18, @event:66) is on $task:1, which is
  #   cancelled.
  #
  # A trace fixes the order of its times but not their lengths: the runner
  # binds each @t to the database's clock as the command runs. So a time
  # to Done is written as the span between the two @t the trace names, and
  # the test reads each instant back from the runner (TraceRunner#instant),
  # as the trace 02 test below does. The median and 90th percentile are
  # the nearest rank of those spans (Decisions 7), worked out here.
  #
  # A trace with no task.done has no time to Done and no rounds: its count
  # is 0, its median and 90th percentile a dash (nil), and none of its
  # tasks counts towards Done at the first review. Each says why.
  DONE_BY_HAND = {
    # $task:1: task.created @event:1 @t:0; task.done @event:14 @t:600 round 0;
    #   verdicts: review.passed @event:13.
    "01-happy-path" => [ [ 0, 600, 1, true ] ],
    # $task:1: task.created @event:1 @t:0; task.done @event:28 @t:1000 round 1;
    #   verdicts: review.failed @event:18, review.passed @event:27.
    "02-failed-review-rework" => [ [ 0, 1000, 2, false ] ],
    # $task:1: task.created @event:1 @t:0; task.done @event:51 @t:1000 round 1;
    #   verdicts: review.passed @event:13, task.returned_for_rework @event:27,
    #   review.passed @event:37.
    "03-stop-rework-pass-approve-done" => [ [ 0, 1000, 2, false ] ],
    # $task:1: task.created @event:2 @t:10; task.done @event:58 @t:760 round 0;
    #   verdicts: review.passed @event:21. $task:2 (@event:12) is never Done.
    "04-two-actions-custom-rule" => [ [ 10, 760, 1, true ] ],
    # $task:1: task.created @event:1 @t:0; task.done @event:23 @t:2700 round 0;
    #   verdicts: review.passed @event:22.
    "05-limit-handoff" => [ [ 0, 2700, 1, true ] ],
    # $task:1: task.created @event:1 @t:0; task.done @event:26 @t:1100 round 0;
    #   verdicts: review.passed @event:25.
    "06-signed-out-hold-verify" => [ [ 0, 1100, 1, true ] ],
    # No task.done: $task:1 reaches Ready (@event:15) and is never claimed.
    "07-pending-gate-check-error-override" => [],
    # No task.done: $task:1's lease expires and the owner cancels it (@event:14).
    "08-lease-expiry-and-cancel" => [],
    # $task:1: task.created @event:1 @t:0; task.done @event:26 @t:500 round 1;
    #   verdicts: review.failed @event:15, review.passed @event:25.
    "09-core-loop-no-rules" => [ [ 0, 500, 2, false ] ],
    # No task.done: $task:1 fails four reviews (@event:19, 28, 37, 52) and is
    #   cancelled (@event:58).
    "10-leases-no-rules" => [],
    # $task:1: task.created @event:1 @t:0; task.done @event:22 @t:2700 round 0;
    #   verdicts: review.passed @event:21.
    "11-limit-handoff-no-rules" => [ [ 0, 2700, 1, true ] ],
    # $task:1: task.created @event:1 @t:0; task.done @event:25 @t:1100 round 0;
    #   verdicts: review.passed @event:24.
    "12-signed-out-hold-verify-no-rules" => [ [ 0, 1100, 1, true ] ],
    # $task:1: task.created @event:1 @t:0; task.done @event:26 @t:1100 round 0;
    #   verdicts: review.passed @event:25.
    "13-limit-next-signed-out-no-rules" => [ [ 0, 1100, 1, true ] ],
    # $task:2: task.created @event:7 @t:30; task.done @event:64 @t:3900 round 0;
    #   verdicts: review.passed @event:63.
    # $task:3: task.created @event:13 @t:50; task.done @event:79 @t:4400 round 1;
    #   verdicts: review.failed @event:68, review.passed @event:78.
    # $task:1 (@event:1) is never Done.
    "14-handoff-edges-no-rules" => [ [ 30, 3900, 1, true ], [ 50, 4400, 2, false ] ],
    # $task:1: task.created into Ideas @event:1 @t:0, task.promoted @event:2
    #   @t:10, so its time to Done starts @t:10; task.done @event:70 @t:1000
    #   round 3; verdicts: review.failed @event:30, 39, 48, review.passed @event:69.
    # $task:2: task.created @event:72 @t:1100; task.done @event:89 @t:1500
    #   round 0; verdicts: review.passed @event:88.
    "15-owner-controls-no-rules" => [ [ 10, 1000, 4, false ], [ 1100, 1500, 1, true ] ],
    # No task.done: both tasks reach Ready and are cancelled (@event:38, 39).
    "16-model-gate-and-draft" => [],
    # $task:1: task.created @event:2 @t:10; task.done @event:79 @t:860 round 1;
    #   verdicts: review.failed @event:22, review.passed @event:78.
    # $task:2: task.created @event:59 @t:620; task.done @event:84 @t:960 round 0;
    #   verdicts: review.passed @event:83 (its failed check @event:74 is at
    #   task.before_submit, not task.before_done).
    "17-submit-rule-rerun-and-override" => [ [ 10, 860, 2, false ], [ 620, 960, 1, true ] ],
    # No task.done: $task:1's task.before_done check fails (@event:66) and it
    #   is cancelled under a pending pass (@event:98); $task:2 is cancelled while
    #   held at its claim gate (@event:56).
    "18-claim-gate-done-gate-and-ends" => [],
    # $task:1: task.created @event:12 @t:10; task.done @event:104 @t:2800 round 0;
    #   verdicts: review.passed @event:103. $task:2 and $task:3 are never Done.
    "19-provider-rule-offline-and-jobs" => [ [ 10, 2800, 1, true ] ],
    # $task:1: task.created @event:3 @t:20; task.done @event:63 @t:740 round 0;
    #   verdicts: review.passed @event:62.
    "20-questions-and-access" => [ [ 20, 740, 1, true ] ],
    # $task:1: task.created @event:3 @t:20; task.done @event:89 @t:450 round 2;
    #   verdicts: review.failed @event:65, 75, review.passed @event:88.
    # $task:2: task.created @event:8 @t:60; task.done @event:117 @t:640 round 2;
    #   verdicts: review.failed @event:98, 107, review.passed @event:116.
    # $task:3 (@event:52) is never Done.
    "21-money-projects-escalation" => [ [ 20, 450, 3, false ], [ 60, 640, 3, false ] ],
    # $task:1: task.created @event:2 @t:10; task.done @event:74 @t:605 round 0
    #   (the owner marks its action done); verdicts: review.passed @event:12.
    # $task:2: task.created @event:78 @t:635; task.done @event:136 @t:845 round 0;
    #   verdicts: review.passed @event:88.
    # $task:3: task.created @event:137 @t:855; task.done @event:199 @t:1327
    #   round 1 (the owner waives its action); verdicts: review.passed @event:147,
    #   task.returned_for_rework @event:163, review.passed @event:176.
    # $task:4, $task:5 and $task:6 are never Done.
    "22-finishing-edges" => [ [ 10, 605, 1, true ], [ 635, 845, 1, true ], [ 855, 1327, 2, false ] ],
    # $task:2: task.created @event:7 @t:40; task.done @event:26 @t:445 round 0;
    #   verdicts: review.passed @event:25. $task:1 is never Done.
    "23-owner-housekeeping" => [ [ 40, 445, 1, true ] ],
    # $task:1: task.created @event:1 @t:10; task.done @event:18 @t:150 round 0;
    #   verdicts: review.passed @event:17. $task:2 is never Done.
    "24-reading-ends-a-limit-wait" => [ [ 10, 150, 1, true ] ],
    # No task.done: $task:1 reaches Ready (@event:11) and is never claimed;
    #   $task:2 is cancelled (@event:18).
    "25-agent-adds-task" => [],
    # No task.done: $task:1 is cancelled (@event:7).
    "26-task-comments" => [],
    # No task.done: $task:1 is claimed (@event:12) and the trace ends while it
    #   is being built.
    "27-agent-restart" => [],
    # No task.done: $task:1 is claimed again and cancelled (@event:12).
    "28-reclaimed-task-wait" => [],
    # $task:1: task.created @event:1 @t:0; task.done @event:24 @t:500 round 0
    #   (by the deploy receipt); verdicts: review.passed @event:12.
    "29-hosted-app-deploy" => [ [ 0, 500, 1, true ] ],
    # No task.done: the trace has no task.
    "30-chat-mention-attempts" => [],
    # No task.done: the trace has no task.
    "31-agent-mention-limit" => [],
    # No task.done: the mentioned agent adds $task:1, which reaches Ready
    #   (@event:8) and is cancelled (@event:11).
    "32-mentioned-new-task" => [],
    # $task:1: task.created @event:1 @t:0; task.done @event:19 @t:130 round 0;
    #   verdicts: review.passed @event:18.
    "33-blocked-tag-claim" => [ [ 0, 130, 1, true ] ],
    # No task.done: $task:1 is cancelled (@event:15).
    "34-stale-solution-pick" => [],
    # No task.done: both tasks are cancelled (@event:18, 19).
    "35-blocked-release-and-offer" => [],
    # No task.done: $task:1 is cancelled (@event:18).
    "36-solution-job-withdrawn" => [],
    # No task.done: $task:1 is cancelled (@event:8).
    "37-delegated-claim" => []
  }.freeze

  # Trace => Time in Ideas of its tasks Done that were added to Ideas, each
  # [ @t of task.created, @t of task.promoted ]. Only trace 15 adds a task
  # to Ideas: $task:1, task.created with state ideas @event:1 @t:0 and
  # task.promoted @event:2 @t:10. Every other trace's Time in Ideas count is 0.
  IDEAS_BY_HAND = { "15-owner-controls-no-rules" => [ [ 0, 10 ] ] }.freeze

  # The nearest-rank median and 90th percentile (Decisions 7): the value at
  # rank ceil(p * n) of the sorted values.
  def nearest_rank(values, share) = values.sort.fetch((share * values.size).ceil - 1)

  def assert_durations(spans, durations, label)
    assert_equal spans.size, durations.fetch(:count), "#{label}: count"
    if spans.empty?
      assert_nil durations.fetch(:median_seconds), "#{label}: median"
      assert_nil durations.fetch(:p90_seconds), "#{label}: 90th percentile"
    else
      assert_in_delta nearest_rank(spans, 0.5), durations.fetch(:median_seconds), 0.000_001, "#{label}: median"
      assert_in_delta nearest_rank(spans, 0.9), durations.fetch(:p90_seconds), 0.000_001, "#{label}: 90th percentile"
    end
  end

  test "every golden trace has its tasks Done written by hand" do
    assert_equal TRACES, DONE_BY_HAND.keys.sort
    assert_empty IDEAS_BY_HAND.keys - TRACES
  end

  TRACES.each do |name|
    test "#{name}: time to Done, Time in Ideas, rounds and Done at the first review equal the values by hand" do
      runner = TraceRunner.new(name).run
      assert_empty runner.failures, runner.failures.join("\n")
      all = A.call(runner.workspace_id, period: "all_time", time_zone: "America/Los_Angeles")
      span = ->(from, to) { (runner.instant(to).to_r - runner.instant(from).to_r).to_f }
      done = DONE_BY_HAND.fetch(name)

      assert_durations done.map { |start, finish, _, _| span.call(start, finish) },
        all.dig(:throughput, :time_to_done), "#{name}: time to Done"
      assert_durations IDEAS_BY_HAND.fetch(name, []).map { |created, promoted| span.call(created, promoted) },
        all.dig(:throughput, :time_in_ideas), "#{name}: Time in Ideas"

      reviews = all.fetch(:reviews)
      rounds = done.map { |_, _, round, _| round }.tally.sort.map { |round, tasks| { round: round, tasks: tasks } }
      assert_equal rounds, reviews.fetch(:done_rounds), "#{name}: rounds"
      first = done.count { |*, at_first| at_first }
      share = done.empty? ? nil : Rational(first, done.size).round(6).to_f
      assert_equal({ tasks: first, of: done.size, share: share }, reviews.fetch(:done_at_first_review), "#{name}: first review")
    end
  end

  # Trace 02, by agent and by round. The builder submits round 0 (@event:10)
  # and round 1 (@event:24); the Codex reviewer fails round 0 (@event:18)
  # and passes round 1 (@event:27), and the task is Done in round 1
  # (@event:28), so it took 2 rounds and was not Done at the first review.
  # The reviewer ended 2 reviews; the builder built 1 task Done, none at the
  # first review, and the failed review counts on it. Both reports
  # (@event:20, @event:29) are the reviewer's: 1200 + 1200 tokens, 0.42 +
  # 0.42. The task went to Backlog at @t:0 and was Done at @t:1000, so its
  # time to Done is that span of the engine's clock, with no Time in Ideas.
  test "02-failed-review-rework: by agent, by round and time to Done, by hand" do
    runner = TraceRunner.new("02-failed-review-rework").run
    assert_empty runner.failures, runner.failures.join("\n")
    all = A.call(runner.workspace_id, period: "all_time", time_zone: "America/Los_Angeles")
    seats = all.dig(:agents, :seats).index_by { |row| row.dig(:seat, :name) }

    assert_equal %w[Builder Codex\ reviewer], seats.keys.sort
    builder = seats.fetch("Builder")
    assert_equal [ 1, 0.0, 0, 0, 0.0 ], builder.values_at(:built_done, :first_review_share, :reviews_ended, :tokens, :spend)
    reviewer = seats.fetch("Codex reviewer")
    assert_equal [ 0, nil, 2, 2400, 0.84 ], reviewer.values_at(:built_done, :first_review_share, :reviews_ended, :tokens, :spend)

    reviews = all.fetch(:reviews)
    assert_equal [ { round: 2, tasks: 1 } ], reviews.fetch(:done_rounds)
    assert_equal({ tasks: 0, of: 1, share: 0.0 }, reviews.fetch(:done_at_first_review))
    assert_equal [ [ "Codex reviewer", 1, 1 ] ],
      reviews.fetch(:by_reviewer).map { |row| [ row.dig(:seat, :name), row.fetch(:passed), row.fetch(:failed) ] }
    assert_equal [ [ "Builder", 1 ] ], reviews.fetch(:failed_by_builder).map { |row| [ row.dig(:seat, :name), row.fetch(:count) ] }

    done = all.dig(:throughput, :time_to_done)
    span = (runner.instant(1000).to_r - runner.instant(0).to_r).to_f
    assert_equal 1, done.fetch(:count)
    assert_in_delta span, done.fetch(:median_seconds), 0.000_001
    assert_in_delta span, done.fetch(:p90_seconds), 0.000_001
    assert_equal 0, all.dig(:throughput, :time_in_ideas, :count)
  end
end
