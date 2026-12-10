require "test_helper"
require_relative "entries/jobs_support"

# Leverage::Briefing and Leverage::RoleFiles (PRD, The briefing; milestone 2
# plan EN-6): the briefing holds the brief (empty, version 0, while tasks
# have no project), the seat's role file and the contract; its hash is
# SHA-256 over Gating::CanonicalJson of the parts as {kind, id, version},
# followed by Gating.briefing_rules (none in milestone 2); and an
# acknowledgement is kept per seat, per lease and per hash.
class BriefingTest < ActiveSupport::TestCase
  include OpenapiAssertions
  include JobsSupport

  def scenario = @scenario

  B = Leverage::Briefing

  setup do
    @scenario = Scenario.new
    @builder = @scenario.seat(role: "builder")
    @reviewer = @scenario.seat(role: "reviewer")
    @task = @scenario.task(state: "working", builder: @builder)
  end

  def acknowledge(task, seat, hash, review: nil)
    lease = B.lease_event(task, seat: seat, review: review)
    BriefingAcknowledgement.create!(workspace_id: task.workspace_id, seat_id: seat.id, task_id: task.id,
      review_id: review&.id, lease_event_id: lease.id, briefing_hash: hash, acknowledged_at: @scenario.database_now)
  end

  # Four role files from milestone 4 (L470, milestone 4 plan RD-61): the
  # planner's and the orchestrator's join the builder's and the reviewer's.
  test "the role files are the four roles' texts, versioned by the release" do
    assert_equal Leverage::VERSION, Leverage::RoleFiles.version
    %w[builder reviewer planner orchestrator].each do |role|
      assert_equal Rails.root.join("config/role_files/#{role}.md").read, Leverage::RoleFiles.text(role)
    end
    %w[builder reviewer].each { |role| assert_match(/evidence/i, Leverage::RoleFiles.text(role)) }
    assert_raises(ArgumentError) { Leverage::RoleFiles.text("owner") }
  end

  test "the hash is SHA-256 over the parts brief, role file and contract, then the rules" do
    parts = [
      { "kind" => "brief", "id" => nil, "version" => 0 },
      { "kind" => "role_file", "id" => "builder", "version" => Leverage::VERSION },
      { "kind" => "contract", "id" => @task.id, "version" => @task.contract_version }
    ]
    expected = Digest::SHA256.hexdigest(Leverage::Gating::CanonicalJson.dump(parts))

    assert_equal expected, B.hash_for(@task, seat: @builder)
  end

  test "the builder's and the reviewer's hashes differ only by the role file" do
    refute_equal B.hash_for(@task, seat: @builder), B.hash_for(@task, seat: @reviewer)
  end

  test "the builder's contract names the task by title" do
    @task.update!(title: "Replace the sample totals")
    briefing = B.for(@task, seat: @builder)

    assert_equal "Replace the sample totals", briefing.fetch("contract").fetch("title")
    refute briefing.fetch("contract").key?("goal")
    assert_matches_component("Briefing", briefing)
  end

  test "the holder's runner questions can be recovered through a hold and credential switch" do
    task = @scenario.task(state: "ready")
    credential = @scenario.credential
    seat = @scenario.seat(role: "builder", credential: credential)
    tag = @scenario.blocked_tag(task)
    access_scope = "tag-#{@scenario.blocked_tag(task).id}-2"
    claim = seat_command(seat, "claim", {})
    assert_completed claim
    briefing = claim.result.fetch("briefing")
    refute briefing.key?("builder_questions")
    acknowledge(task.reload, seat, briefing.fetch("hash"))
    criterion_id = Criterion.find_by!(task_id: task.id, kind: "build").id
    params = { "id" => task.id, "text" => "Where is the example?", "assumption" => "", "blocking" => true }
    criterion_key = "runner-question-#{criterion_id}-#{SecureRandom.uuid}"
    question = seat_command(seat, "ask_question", params, key: criterion_key)
    assert_completed question
    question_id = question.result.fetch("question_id")
    Command.find_by!(workspace_id: task.workspace_id, key: criterion_key).delete
    rework = seat_command(seat, "ask_question", params.merge("blocking" => false),
      key: "runner-question-rework-#{SecureRandom.uuid}")
    assert_completed rework
    whole_task = seat_command(seat, "ask_question", params.merge("blocking" => false),
      key: "runner-question-task-#{SecureRandom.uuid}")
    assert_completed whole_task
    scope = "tag-#{tag.id}-#{tag.revision}"
    tag_question = seat_command(seat, "ask_question", params.merge("blocking" => false),
      key: "runner-question-#{scope}-#{SecureRandom.uuid}")
    assert_completed tag_question
    access = seat_command(seat, "request_access", { "id" => task.id, "description" => "Share the example." },
      key: "runner-access-#{access_scope}-#{SecureRandom.uuid}")
    assert_completed access
    ordinary = seat_command(seat, "ask_question", params.merge("blocking" => false),
      key: "ordinary-#{SecureRandom.uuid}")
    assert_completed ordinary
    expected = {
      criterion_id => question_id,
      "rework" => rework.result.fetch("question_id"),
      "task" => whole_task.result.fetch("question_id")
    }
    expected[scope] = tag_question.result.fetch("question_id")
    held = B.response(task.reload, seat: seat).fetch("briefing")
    assert_equal [ access_scope ], held["builder_tag_access"]
    assert_equal expected, held["builder_questions"]
    assert_matches_component("Briefing", held)
    refute B.for(task, seat: @reviewer).key?("builder_questions")

    next_credential = @scenario.credential(provider: "codex")
    @scenario.append("credential.switched", task: task, subject: next_credential,
      payload: { from_credential_id: credential.id, model: "made-up-model", seat_id: seat.id, review_id: nil, job_id: nil })

    switched = B.response(task.reload, seat: seat).fetch("briefing")
    assert_equal expected, switched["builder_questions"]
    assert_equal [ access_scope ], switched["builder_tag_access"]

    @scenario.append("review.failed", task: task, subject: Review.create!(workspace_id: task.workspace_id,
      task_id: task.id, round: 0), actor_kind: "seat", actor_id: @reviewer.id,
      payload: { failed_criterion_ids: [], failed_rule_check_id: nil, lease_seat_id: seat.id, wait_cause: nil })

    rework_briefing = B.response(task.reload, seat: seat).fetch("briefing")
    refute rework_briefing.key?("builder_questions")
    refute rework_briefing.key?("builder_tag_access")
  end

  test "a General seat's briefing has no role file, version or hash part" do
    general = @scenario.seat(role: "general")
    parts = [
      { "kind" => "brief", "id" => nil, "version" => 0 },
      { "kind" => "contract", "id" => @task.id, "version" => @task.contract_version }
    ]
    expected = Digest::SHA256.hexdigest(Leverage::Gating::CanonicalJson.dump(parts))

    assert_equal expected, B.hash_for(@task, seat: general)
    briefing = B.for(@task, seat: general)
    assert_matches_component("Briefing", briefing)
    assert_nil briefing.fetch("role_file")
    assert_nil briefing.fetch("versions").fetch("role_file_version")
    assert_equal expected, briefing.fetch("hash")
  end

  test "General briefings give the held build or review its instructions without a role file" do
    general = @scenario.seat(role: "general")
    task = @scenario.task(state: "in_review")
    review = @scenario.review(task, reviewer: general)
    build = B.for(@task, seat: general)
    reviewing = B.for(review, seat: general)

    assert_matches_component("Briefing", build)
    assert_matches_component("Briefing", reviewing)
    assert_nil build.fetch("role_file")
    assert_nil reviewing.fetch("role_file")
    assert_includes Array(build["work_rules"]), "Use the contract in your briefing as the task to carry out."
    assert_includes Array(build["work_rules"]), "Wait for Leverage to approve an outward action before publishing, paying, sending or deleting. Carry out only what the approval covers."
    assert_includes Array(build["work_rules"]), "Leverage gates only what goes through it."
    assert_includes Array(reviewing["work_rules"]), "Open the evidence links and read the work in the work folder named by the work reference."
    assert_includes Array(reviewing["work_rules"]), "Change nothing, inside or outside the work folder. Take no outward action."
    assert_includes Array(reviewing["work_rules"]), "Leverage gates only what goes through it."
    refute B.for(@task, seat: @builder).key?("work_rules")
  end

  test "the hash changes with the contract version and with nothing outside the parts" do
    before = B.hash_for(@task, seat: @builder)
    criterion = Criterion.where(task_id: @task.id, kind: "build").first
    criterion.update!(state: "passed")
    @task.update!(work_reference: "~/work/somewhere-else")
    assert_equal before, B.hash_for(@task.reload, seat: @builder)

    @task.update!(contract_version: @task.contract_version + 1)
    refute_equal before, B.hash_for(@task, seat: @builder)
  end

  test "the briefing has the contract's shape, with criteria, their evidence and no rules" do
    criterion = Criterion.where(task_id: @task.id, kind: "build").first
    Evidence.create!(workspace_id: @task.workspace_id, criterion_id: criterion.id, kind: "link",
      value: "https://example.test/proof", attached_by_seat_id: @builder.id)
    briefing = B.for(@task, seat: @builder)

    assert_matches_component("Briefing", briefing)
    assert_equal B.hash_for(@task, seat: @builder), briefing["hash"]
    assert_equal Leverage::RoleFiles.text("builder"), briefing["role_file"]
    assert_equal [], briefing["rules"]
    assert_equal [], briefing["brief"]
    assert_equal({ "rule_version_ids" => [], "brief_version" => 0, "role_file_version" => Leverage::VERSION,
                   "contract_version" => @task.contract_version }, briefing["versions"])
    contract = briefing["contract"]
    assert_equal @task.title, contract["title"]
    assert_equal Criterion.where(task_id: @task.id).order(:position).pluck(:id), contract["criteria"].map { |row| row["id"] }
    assert_equal [ "https://example.test/proof" ], contract["criteria"].first["evidence"].map { |row| row["value"] }
    assert_equal [], contract["actions"]
  end

  test "the builder's response carries the notes of failed reviews, oldest first; the reviewer's none" do
    first = Review.create!(workspace_id: @task.workspace_id, task_id: @task.id, round: 0, verdict: "failed",
      notes: "The first notes.", reviewer_seat_id: @reviewer.id)
    second = Review.create!(workspace_id: @task.workspace_id, task_id: @task.id, round: 1, verdict: "failed",
      notes: "The second notes.", reviewer_seat_id: @reviewer.id)
    Review.create!(workspace_id: @task.workspace_id, task_id: @task.id, round: 2, verdict: "passed", notes: "Fine.")

    response = B.response(@task, seat: @builder)
    assert_matches_component("BriefingResponse", response)
    assert_equal @task.work_reference, response["work_reference"]
    assert_equal [ [ first.id, 0, "The first notes." ], [ second.id, 1, "The second notes." ] ],
      response["review_notes"].map { |note| note.values_at("review_id", "round", "notes") }
    assert_equal [], B.response(@task, seat: @reviewer, review: second)["review_notes"]
  end

  test "an acknowledgement counts for the seat's current lease and hash only" do
    assert_equal :missing, B.acknowledgement(@task, seat: @builder)

    acknowledge(@task, @builder, "an-older-hash")
    assert_equal :changed, B.acknowledgement(@task, seat: @builder)

    acknowledge(@task, @builder, B.hash_for(@task, seat: @builder))
    assert_equal :current, B.acknowledgement(@task, seat: @builder)

    @task.update!(contract_version: @task.contract_version + 1)
    assert_equal :changed, B.acknowledgement(@task.reload, seat: @builder)
  end

  test "a fresh lease needs its own acknowledgement" do
    acknowledge(@task, @builder, B.hash_for(@task, seat: @builder))
    @scenario.append("review.failed", task: @task, subject: Review.create!(workspace_id: @task.workspace_id,
      task_id: @task.id, round: 0), actor_kind: "seat", actor_id: @reviewer.id,
      payload: { failed_criterion_ids: [], failed_rule_check_id: nil, lease_seat_id: @builder.id, wait_cause: nil })

    assert_equal :missing, B.acknowledgement(@task, seat: @builder)
  end

  test "a reviewer's lease is the review.started of its review" do
    task = @scenario.task(state: "in_review")
    review = @scenario.review(task, reviewer: @reviewer)
    started = Event.where(task_id: task.id, type: "review.started").last

    assert_equal started.id, B.lease_event(task, seat: @reviewer, review: review).id
    refute B.for(review, seat: @reviewer).key?("builder_questions")
    assert_equal :missing, B.acknowledgement(task, seat: @reviewer, review: review)
    acknowledge(task, @reviewer, B.hash_for(task, seat: @reviewer, review: review), review: review)
    assert_equal :current, B.acknowledgement(task, seat: @reviewer, review: review)
  end

  # --- milestone 4: rules join the briefing (L470, L476; plan WP3) ---------

  def use_engine = Leverage::Gating.implementation = Leverage::Rules::Engine.new

  # Saves a new version of rule with fields changed, as save_rule will.
  def save(rule, **fields)
    current = @scenario.current_version(rule)
    version = RuleVersion.create!(current.attributes.except("id", "created_at").merge("version" => current.version + 1)
      .merge(fields.stringify_keys))
    rule.update!(current_version: version.version)
    version
  end

  test "the rules join the briefing with their versions: a model rule's instruction, an app rule's sentence (L470, RD-62)" do
    use_engine
    rules = @scenario.with_shipped_rules.to_h { |rule| [ rule.key, rule ] }
    keys = %w[acceptance_criteria specific_details ask_orchestrator_first different_provider_review
      escalate_after_failed_reviews project_budget_pause orchestrator_approves_actions give_back_exclusion comment_renews_claim]
    acting = rules.values_at(*keys)
    versions = acting.map { |rule| @scenario.current_version(rule) }
    briefing = B.for(@task, seat: @builder)

    assert_matches_component("Briefing", briefing)
    assert_equal versions.map(&:id), briefing["versions"]["rule_version_ids"]
    assert_equal acting.zip(versions).map { |rule, version| [ rule.id, version.id, rule.key, version.name, false ] },
      briefing["rules"].map { |rule| rule.values_at("rule_id", "rule_version_id", "key", "name", "may_apply") }
    expected_instructions = [
      "Every task needs at least 1 acceptance criterion besides the review.", versions[1].instruction,
      "Agents ask the agent that checks tasks before they ask you.",
      "An agent on a provider that built the task may not review it.",
      "After 2 failed reviews a task goes to a stronger agent.",
      "A project pauses when its reported spending reaches its budget, and a task when it reaches its own limit.",
      versions[6].instruction,
      "If you give back a task or review you cannot continue, wait for the owner to act before taking it again.",
      "A progress comment keeps the task you are working on claimed, just like a heartbeat."
    ]
    assert expected_instructions == briefing["rules"].pluck("instruction")
    parts = acting.map { |rule| { "kind" => "rule", "id" => rule.id, "version" => 1 } }
    expected = Digest::SHA256.hexdigest(Leverage::Gating::CanonicalJson.dump([
      { "kind" => "brief", "id" => nil, "version" => 0 },
      { "kind" => "role_file", "id" => "builder", "version" => Leverage::VERSION },
      { "kind" => "contract", "id" => @task.id, "version" => @task.contract_version }
    ] + parts))
    assert_equal expected, briefing["hash"]
  end

  test "the hash changes when a rule in it is saved, switched or removed, and a reviewer reads the same rules" do
    use_engine
    rule = @scenario.rule(hook: "task.before_submit")
    deciding = @scenario.rule(hook: "task.before_done", scope_kind: "checker_decides")
    hashes = [ B.hash_for(@task, seat: @builder) ]
    assert_equal [ [ rule.id, false ], [ deciding.id, true ] ],
      B.for(@task, seat: @builder)["rules"].map { |row| row.values_at("rule_id", "may_apply") }

    saved = save(rule, instruction: "A made-up instruction, saved again.")
    hashes << B.hash_for(@task, seat: @builder)
    assert_equal [ saved.id, @scenario.current_version(deciding).id ], B.for(@task, seat: @builder)["versions"]["rule_version_ids"]
    assert_equal "A made-up instruction, saved again.", B.for(@task, seat: @builder)["rules"].first["instruction"]

    rule.update!(enabled: false)
    hashes << B.hash_for(@task, seat: @builder)
    assert_equal [ deciding.id ], B.for(@task, seat: @builder)["rules"].map { |row| row["rule_id"] }
    rule.update!(enabled: true)
    assert_equal hashes[1], B.hash_for(@task, seat: @builder), "the hash covers the parts' versions only"

    deciding.update!(removed_at: @scenario.database_now)
    hashes << B.hash_for(@task, seat: @builder)
    assert_equal [ rule.id ], B.for(@task, seat: @builder)["rules"].map { |row| row["rule_id"] }
    assert_equal hashes.uniq, hashes

    task = @scenario.task(state: "in_review")
    review = @scenario.review(task, reviewer: @reviewer)
    assert_equal B.for(task, seat: @scenario.seat)["rules"], B.for(task, seat: @reviewer, review: review)["rules"]
  end

  test "a builder sent back by a rule when the review has passed reads its name and reason after the reviewer's notes (RD-38)" do
    rule = @scenario.rule(hook: "task.before_done", name: "Made-up done rule")
    check = @scenario.rule_check(@task, rule: rule, result: "failed", reason: "The made-up check's reason.")
    with_notes = Review.create!(workspace_id: @task.workspace_id, task_id: @task.id, round: 0, verdict: "failed",
      notes: "The reviewer's notes.", reviewer_seat_id: @reviewer.id, failed_rule_check_id: check.id)
    without = Review.create!(workspace_id: @task.workspace_id, task_id: @task.id, round: 1, verdict: "failed",
      reviewer_seat_id: @reviewer.id, failed_rule_check_id: check.id)

    response = B.response(@task, seat: @builder)
    assert_matches_component("BriefingResponse", response)
    assert_equal [
      [ with_notes.id, "The reviewer's notes.\n\nMade-up done rule: The made-up check's reason." ],
      [ without.id, "Made-up done rule: The made-up check's reason." ]
    ], response["review_notes"].map { |note| note.values_at("review_id", "notes") }
  end

  test "the project brief is in position order and only its holder has to acknowledge the edit" do
    project = @scenario.project(brief: [ { kind: "rule", text: "Made-up sample rule." },
      { kind: "lesson", text: "Made-up sample lesson." } ])
    @task.update!(project_id: project.id)
    entry_ids = BriefEntry.where(project_id: project.id).order(:position).pluck(:id)
    expected_version = project.brief_version
    initial = B.for(@task, seat: @builder)
    assert_equal entry_ids, initial.fetch("brief").map { |row| row.fetch("id") }
    assert_equal expected_version, initial.fetch("versions").fetch("brief_version")
    acknowledge(@task, @builder, initial.fetch("hash"))
    unrelated = @scenario.task(state: "working")
    other_seat = Seat.find(unrelated.holder_seat_id)
    acknowledge(unrelated, other_seat, B.hash_for(unrelated, seat: other_seat))

    edit = owner_request("edit_brief", { "id" => project.id, "entries" => [
      { "kind" => "lesson", "text" => "Made-up sample lesson." },
      { "kind" => "rule", "text" => "Made-up sample rule." }
    ] })
    assert_completed(T.apply(edit))

    assert_equal entry_ids.reverse, B.for(@task, seat: @builder).fetch("brief").map { |row| row.fetch("id") }
    assert_equal :current, B.acknowledgement(unrelated, seat: other_seat)
    criterion = Criterion.find_by!(task_id: @task.id, kind: "build")
    assert_refused("briefing_changed", seat_command(@builder, "start_criterion", { "id" => @task.id, "cid" => criterion.id }))
  end

  test "the briefing has the action states and current answers without hashing their progress" do
    builder = @scenario.seat
    task = @scenario.finishing_task(builder: builder, actions: [
      { kind: "send", description: "Send the sample.", state: "approved" },
      { kind: "publish", description: "Publish the sample.", state: "started" }
    ])
    initial_hash = B.hash_for(task, seat: builder)
    @scenario.question(task, outcome: "open", text: "Unanswered example?")
    @scenario.question(task, outcome: "overturned", text: "Overturned example?")
    @scenario.question(task, outcome: "answered", text: "Where is the sample?", answer: "In the example folder.")
    other = @scenario.task(state: "working")
    @scenario.question(other, outcome: "answered", text: "Unrelated example?")

    briefing = B.for(task, seat: builder)

    assert_matches_component("Briefing", briefing)
    assert_equal [ [ "send", "approved", 1 ], [ "publish", "started", 2 ] ],
      briefing.fetch("contract").fetch("actions").map { |row| row.values_at("kind", "state", "position") }
    assert briefing.fetch("contract").fetch("actions").all? { |row| row.fetch("approved_at").present? }
    assert_equal [ { "text" => "Where is the sample?", "answer" => "In the example folder.", "basis" => "record" } ],
      briefing.fetch("answers")
    assert_equal initial_hash, briefing.fetch("hash")
  end
end
