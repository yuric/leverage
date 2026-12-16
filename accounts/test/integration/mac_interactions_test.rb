require "test_helper"

class MacInteractionsTest < ActionDispatch::IntegrationTest
  PATH = "/mac/interactions"
  PASSWORD = "a made-up example passphrase"
  RECORDING = "3356473A-A765-42DE-8294-71BA433C2A5B"

  setup do
    @user = User.create!(email_address: "interactions@example.test", password: PASSWORD, verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
  end

  def event(sequence: 1, **fields)
    {
      schema: 1, app: "leverage", build: "0.1.511", recording: RECORDING,
      sequence: sequence, elapsedMS: 320, section: "board", kind: "sectionEntered"
    }.merge(fields)
  end

  def upload(events = [event], token: @token, headers: {})
    post PATH, params: { events: events }, as: :json, headers: {
      "Authorization" => token && "Bearer #{token}"
    }.compact.merge(headers)
  end

  def upload_raw(body, headers: {})
    post PATH, params: body, headers: {
      "Content-Type" => "application/json", "Authorization" => "Bearer #{@token}"
    }.merge(headers)
  end

  test "accepts only the verified native session and never a browser or origin" do
    upload
    assert_response :no_content
    assert_equal "", response.body
    assert_equal "no-store", response.get_header("Cache-Control")
    assert_nil response.get_header("Set-Cookie")

    assert_no_difference "MacInteraction.count" do
      upload([event(sequence: 2)], token: nil)
      assert_response :unauthorized
      upload([event(sequence: 2)], token: UserSession.issue(@user, "browser"))
      assert_response :unauthorized
      submit_form "/session/new", "/session", session: { email_address: @user.email_address, password: PASSWORD }
      assert_redirected_to "/account"
      upload([event(sequence: 2)], token: nil)
      assert_response :unauthorized
      upload([event(sequence: 2)], headers: { "Origin" => "https://accounts.example.test" })
      assert_response :forbidden
      upload([event(sequence: 2)], headers: { "Sec-Fetch-Site" => "same-origin" })
      assert_response :forbidden
      travel 31.days do
        upload([event(sequence: 2)])
        assert_response :unauthorized
      end
      @user.update!(verified_at: nil)
      upload([event(sequence: 2)])
      assert_response :unauthorized
      @user.update!(verified_at: Time.current, disabled_at: Time.current)
      upload([event(sequence: 2)])
      assert_response :unauthorized
    end
  end

  test "writes the allowed vocabulary and deduplicates retries by account, recording and sequence" do
    accepted = [
      event(catalog: %w[board needsYou credentials subscription], controls: %w[board task.add]),
      event(sequence: 2, kind: "pointerDown", control: "task.add", role: "AXButton",
        point: [160, 30], viewport: [320.5, 180], button: 0),
      event(sequence: 3, kind: "sectionLeft", keyWindowMS: 300, activeMS: 299),
      event(sequence: 4, kind: "outcome", control: "task.saved"),
      event(sequence: 5, kind: "movement", point: [320, 0], viewport: [319.5, 180]),
      event(sequence: 6, kind: "controlsChanged", controls: [])
    ]

    assert_difference "MacInteraction.count", accepted.size do
      upload(accepted + [event])
      assert_response :no_content
    end
    assert_equal [@user.id], MacInteraction.distinct.pluck(:user_id)
    assert_equal [RECORDING.downcase], MacInteraction.distinct.pluck(:recording)
    assert_equal [160, 30], MacInteraction.find_by!(sequence: 2).details.fetch("point")
    assert_equal 299, MacInteraction.find_by!(sequence: 3).active_ms
    assert_no_difference "MacInteraction.count" do
      upload([event(build: "dev"), event(recording: RECORDING.downcase)])
      assert_response :no_content
    end
    other = User.create!(email_address: "other-interactions@example.test", password: PASSWORD, verified_at: Time.current)
    assert_difference "MacInteraction.count", 1 do
      upload([event], token: UserSession.issue(other, "native"))
      assert_response :no_content
    end
    assert_equal "0.1.511", MacInteraction.find_by!(user: @user, sequence: 1).build
  end

  test "rejects a full batch if any event contains disallowed values or fields" do
    press = event(kind: "pointerDown", point: [160, 30], viewport: [320, 180], button: 0)
    movement = event(kind: "movement", point: [160, 30], viewport: [320, 180])
    invalid = [
      event(section: "credentials"), event(section: "subscription"), event(section: "free text"),
      event(schema: 1.0), event(app: "sample"), event(build: "private draft"),
      event(recording: "shortcut"), event(elapsedMS: -1),
      event(kind: "keyDown"), event(catalog: ["privateProject"]), event(controls: ["privateTask"]),
      press.merge(control: "userContent"), press.merge(control: "task.saved"), press.merge(role: "AXTextArea"),
      press.merge(point: [1, 2, 3]), movement.merge(viewport: ["320", 180]), press.merge(button: "0"),
      movement.merge(viewport: [320, 0]), movement.merge(point: [320.6, 180]), movement.merge(point: [-1, 180]),
      press.except(:point), press.except(:viewport), press.except(:button),
      movement.except(:point), movement.except(:viewport),
      event(kind: "controlsChanged"), event(kind: "outcome"),
      event(kind: "outcome", control: "board"), event(kind: "outcome", control: "task.cancel"),
      event(kind: "sectionLeft"), event(kind: "sectionLeft", keyWindowMS: 1, activeMS: 1.5),
      event(kind: "sectionLeft", keyWindowMS: 1, activeMS: 2),
      event(activeMS: 100), event(text: "A made-up secret"), event(section: nil)
    ]
    assert_no_difference "MacInteraction.count" do
      invalid.each do |bad_event|
        upload([event, bad_event.merge(sequence: 2)])
        assert_response :bad_request, "expected to reject #{bad_event.inspect}"
      end
      upload([event(sequence: 0)])
      assert_response :bad_request
    end
  end

  test "rejects non-JSON, invalid shapes, non-finite coordinates, and oversized bodies" do
    post PATH, params: { events: [event] }, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :unsupported_media_type
    [
      "", "not valid JSON", [event].to_json, { events: [event], note: "free text" }.to_json,
      { events: {} }.to_json, { events: [] }.to_json,
      %({"events": [], "events": [#{event.to_json}]}),
      { events: [event] }.to_json.b.sub("0.1.511", "\xFF".b),
      { events: [event(kind: "movement", point: [42.2, 4], viewport: [8, 8])] }.to_json.sub("42.2", "1e400")
    ].each do |input|
      upload_raw(input)
      assert_response :bad_request
    end
    upload(Array.new(101, event))
    assert_response 413
    upload_raw({ events: [event] }.to_json.ljust(128 * 1024 + 1))
    assert_response 413
    upload((1..100).map { |sequence| event(sequence: sequence) })
    assert_response :no_content
    upload_raw({ events: [event] }.to_json.ljust(128 * 1024))
    assert_response :no_content
  end

  test "throttles requests across sessions of the same account" do
    2.times do
      upload
      assert_response :no_content
    end
    # Fill the existing rate limiter without making dozens of HTTP requests.
    358.times { RequestLimit.count!("mac-interactions", @user.id) }
    upload(token: UserSession.issue(@user, "native"))
    assert_response :too_many_requests
    assert_operator response.get_header("Retry-After").to_i, :>, 0
  end

  test "summarizes the retained window without exposing any account or recording" do
    start = Time.current.change(usec: 0)
    travel_to start - 14.days
    upload([event(kind: "sectionLeft", keyWindowMS: 1_000, activeMS: 1_000)])
    assert_response :no_content
    travel_to start
    upload([
      event(sequence: 2, kind: "sectionLeft", activeMS: 300, keyWindowMS: 350),
      event(sequence: 3, kind: "sectionLeft", keyWindowMS: 40),
      event(sequence: 4, kind: "outcome", control: "task.saved")
    ])
    assert_response :no_content
    assert_equal [
      { section: "board", kind: "outcome", control: "task.saved", events: 1, active_ms: 0 },
      { section: "board", kind: "sectionLeft", control: nil, events: 2, active_ms: 340 }
    ], MacInteraction.summary
    assert_equal 4, MacInteraction.count
  end

  test "expires received events at 14 days and removes events when their account is deleted" do
    start = Time.current.change(usec: 0)
    travel_to start
    upload
    assert_response :no_content
    travel_to start + 14.days - 1.second
    MacInteraction.prune
    assert_equal [1], MacInteraction.where(user: @user).pluck(:sequence)
    upload([event(sequence: 2)])
    assert_response :no_content
    travel_to start + 14.days
    MacInteraction.prune
    assert_equal [2], MacInteraction.where(user: @user).pluck(:sequence)
    User.where(id: @user.id).delete_all
    assert_empty MacInteraction.where(user_id: @user.id)
  end

  test "exports one unambiguous trace in SDK format and sequence order within the retention window" do
    start = Time.current.change(usec: 0)
    travel_to start - 14.days
    upload
    assert_response :no_content
    travel_to start
    events = [
      event(sequence: 2, kind: "pointerDown", role: "AXButton", control: "task.add",
        point: [160, 30], viewport: [320, 180], button: 0),
      event(sequence: 3, kind: "sectionLeft", keyWindowMS: 280, activeMS: 279)
    ]
    upload(events.reverse + [event(recording: SecureRandom.uuid)])
    assert_response :no_content
    assert_equal events.map { |value| value.merge(recording: RECORDING.downcase).stringify_keys },
      MacInteraction.trace(RECORDING)
    assert_equal [2, 3], MacInteraction.trace(RECORDING, start_sequence: 1).pluck("sequence")
    stub_const(MacInteraction, :MAX_TRACE_EVENTS, 1) do
      assert_raises(MacInteraction::TraceTooLarge) { MacInteraction.trace(RECORDING) }
    end

    other = User.create!(email_address: "other-interactions@example.test", password: PASSWORD, verified_at: Time.current)
    upload([event], token: UserSession.issue(other, "native"))
    assert_response :no_content
    assert_empty MacInteraction.trace(RECORDING)
    assert_empty MacInteraction.trace(SecureRandom.uuid)
    assert_raises(ArgumentError) { MacInteraction.trace("not a UUID") }
  end

  test "pages a retained trace by positive sequence without hiding another account's events" do
    upload([event(sequence: 5), event(sequence: 2), event(sequence: 3)])
    assert_response :no_content

    stub_const(MacInteraction, :MAX_TRACE_EVENTS, 2) do
      assert_raises(MacInteraction::TraceTooLarge) { MacInteraction.trace(RECORDING) }
      assert_equal [2, 3], MacInteraction.trace(RECORDING, start_sequence: 1).pluck("sequence")
      assert_equal [3, 5], MacInteraction.trace(RECORDING, start_sequence: 3).pluck("sequence")
      assert_equal [5], MacInteraction.trace(RECORDING, start_sequence: "4").pluck("sequence")
      assert_empty MacInteraction.trace(RECORDING, start_sequence: 6)

      other = User.create!(email_address: "other-interactions@example.test", password: PASSWORD, verified_at: Time.current)
      upload([event(sequence: 1)], token: UserSession.issue(other, "native"))
      assert_response :no_content
      assert_empty MacInteraction.trace(RECORDING, start_sequence: 4)
    end

    [0, -1, false, "01", "+1", " 1", "1.0", "1e1", "1frog", "", "9223372036854775808"].each do |invalid|
      assert_raises(ArgumentError) { MacInteraction.trace(RECORDING, start_sequence: invalid) }
    end
  end

  test "never reports valid, malformed, or refused request bodies in the Rails debug log" do
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output, level: Logger::DEBUG)
    Rails.logger.broadcast_to(logger)
    upload
    assert_response :no_content
    upload_raw(%({"events": "malformed-payload-marker"))
    assert_response :bad_request
    upload([event(screenshot: "refused-payload-marker")])
    assert_response :bad_request
    assert_includes output.string, "Store Mac interactions"
    refute_includes output.string.downcase, RECORDING.downcase
    refute_includes output.string, "malformed-payload-marker"
    refute_includes output.string, "refused-payload-marker"
  ensure
    Rails.logger.stop_broadcasting_to(logger) if logger
  end
end
