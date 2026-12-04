require "test_helper"
require Rails.root.join("test/support/trace_runner")
require "/hosting/lib/hosting"
require "/hosting/test/support/fakes"
require "/hosting/test/support/world"
require "net/http"
require "digest"

# Only the registry boundary differs from the hosting service's ordinary test world.
class LocalDistribution
  def initialize(endpoint)
    @endpoint = endpoint
  end

  def ensure_repository(_app_id); end # Distribution creates a repository on first push.

  def push_credentials(app_id, _seconds)
    { registry: @endpoint, repository: "#{@endpoint}/apps/#{app_id}", username: "probe",
      password: File.read("/ipc/password").strip, expires_at: nil }
  end

  def image(app_id, digest)
    uri = URI("http://127.0.0.1:5000/v2/apps/#{app_id}/manifests/sha256:#{digest}")
    request = Net::HTTP::Get.new(uri)
    request.basic_auth("probe", File.read("/ipc/password").strip)
    request["Accept"] = "application/vnd.oci.image.manifest.v1+json"
    answer = Net::HTTP.start(uri.host, uri.port, open_timeout: 3, read_timeout: 5) { |conn| conn.request(request) }
    return nil if answer.code == "404"
    raise "registry status #{answer.code}" unless answer.code == "200"
    raise "manifest digest differs" unless Digest::SHA256.hexdigest(answer.body) == digest && answer["Docker-Content-Digest"] == "sha256:#{digest}"
    { size_bytes: answer.body.bytesize }
  end
end

class ApprovalTest < ActiveSupport::TestCase
  def perform(command, kind, actor, params)
    transition = Leverage::Transitions
    transition.apply(transition::Request.new(command: command, workspace_id: @ws, caller_kind: kind,
      caller_id: actor.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex(32), params: params))
  end

  test "retained guest artifact needs the owner and only that digest queues a hosting deploy" do
    approved, alternate = JSON.parse(File.read("/ipc/digests.json")).map { |d| d.delete_prefix("sha256:") }
    trace = TraceRunner.new("29-hosted-app-deploy").run(10) # through review; trace starts with a synthetic account/workspace
    assert_empty trace.failures
    @ws = trace.workspace_id
    helper = Helper.find_by!(workspace_id: @ws)
    helper.update!(last_reported_at: Time.current)
    task = Task.find_by!(workspace_id: @ws)
    owner = User.find_by!(workspace_id: @ws)
    action = Action.find_by!(task_id: task.id, kind: "deploy")
    job = HelperRequest.find_by!(workspace_id: @ws, kind: "build_image")
    match = { "id" => action.id, "helper_request_id" => job.id, "image_digest" => approved, "snapshot_hash" => job.params.fetch("snapshot_hash") }
    assert perform("record_image_digest","helper",helper,match).completed?
    deploys = HelperRequest.where(workspace_id: @ws, kind: "deploy_app")
    assert_equal 0, deploys.count
    assert_equal ["requested", approved], action.reload.values_at(:state, :image_digest)
    premature = perform("start_action","helper",helper,{"id"=>action.id,"helper_request_id"=>job.id,"grant_id"=>SecureRandom.uuid})
    assert_equal "invalid_state", premature.refusal.code
    assert_equal "requested", action.reload.state
    item = InboxItem.find_by!(workspace_id: @ws, kind: "approval", state: "open")
    pick = Leverage::InboxSolutions.options(item).find { |option| option[:choice] == "approve" }
    assert_equal({"image_digest"=>approved}, pick[:shown_values])
    binding = {"item_id"=>item.id,"revision"=>item.revision,"choice"=>"approve","shown_values"=>{"image_digest"=>alternate}}
    assert_equal "invalid_state", perform("approve_action","owner",owner,{"id"=>action.id,"binding"=>binding}).refusal.code
    assert_equal 0, deploys.count
    binding["shown_values"] = pick[:shown_values]
    assert perform("approve_action","owner",owner,{"id"=>action.id,"binding"=>binding}).completed?
    deploy = deploys.sole
    keys = %w[workspace_id task_id action_id image_digest]
    assert_equal [@ws,task.id,action.id,approved], deploy.params.values_at(*keys)
    puts "Workspace observed zero deploy requests prior to approval, alternate shown digest invalid_state, one deploy request after owner approved."
    w = World.new
    w.deps.registry = LocalDistribution.new(File.read("/ipc/registry").strip)
    body = deploy.params.slice(*keys, "catalog_entry").merge("manifest"=>{"stack"=>"static_site"})
    status, grant = w.call("POST","/v1/push-grants",body)
    assert_equal 201, status, grant.except("credentials").inspect
    assert_equal approved, grant.fetch("image_digest")
    assert perform("start_action","helper",helper,{"id"=>action.id,"helper_request_id"=>deploy.id,"grant_id"=>grant.fetch("grant_id")}).completed?
    attempt = ->(d,token=World::TOKEN) { w.call("POST","/v1/deploys",{"grant_id"=>grant.fetch("grant_id"),"image_digest"=>d},token: token) }
    missing = attempt.call(approved)
    assert_equal [409,"image_not_found"], [missing[0],missing[1].dig("error","code")]
    File.write("/ipc/grant.tmp", JSON.generate(grant.slice("credentials","registry","repository","image_digest")))
    File.rename("/ipc/grant.tmp","/ipc/grant")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 90
    until File.exist?("/ipc/pushed")
      raise "Mac push timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.2
    end
    assert w.deps.registry.image(grant.dig("app","app_id"),alternate)
    wrong = attempt.call(alternate)
    assert_equal [409,"digest_mismatch"], [wrong[0],wrong[1].dig("error","code")]
    wrong_account = attempt.call(approved,World::OTHER_TOKEN)
    assert_equal [404,"not_found"], [wrong_account[0],wrong_account[1].dig("error","code")]
    result = attempt.call(approved)
    assert_equal 202, result[0], result.inspect
    assert_equal "queued", result[1].fetch("state")
    assert_equal approved, result[1].fetch("image_digest")
    again = attempt.call(approved)
    assert_equal [200,result[1].fetch("deploy_id")], [again[0],again[1].fetch("deploy_id")]
    assert_empty Leverage::LogAudit.call(@ws,after_seq:trace.setup_seq)
    puts "Hosting controller: grant 201, pre-upload 409 image_not_found, different uploaded digest 409 digest_mismatch, other account 404 not_found, approved 202 queued, replay 200 same deploy."
    puts "Workspace event log replay passed."
  end
end
