require "minitest/autorun"
require "tmpdir"
require_relative "runtime"

# The native runtime's API process, started by the runtime's own code: Puma
# adopts the listener the runtime reserved, as file descriptor 3, and
# answers /v1/health. The signed bundle is built only for a release, so CI
# runs this in the API image, whose Ruby, gems and Rails app the bundle
# packages (.github/workflows/ci.yml, job "API tests and RuboCop").
# LEVERAGE_NATIVE_TEST_API names the Rails app's folder; without it the
# test fails rather than skips.
class NativeServeTest < Minitest::Test
  def test_the_api_adopts_the_reserved_listener_and_answers_health
    api = ENV.fetch("LEVERAGE_NATIVE_TEST_API")
    Dir.mktmpdir do |dir|
      support = File.join(File.realpath(dir), "leverage")
      Dir.mkdir(support, 0o700)
      workspace = NativeWorkspace.new([ File.join(support, "native"), File.join(support, "server/release-status"),
        "47130", "47139", File.join(support, "boot-0123abcd"), "seed" ])
      listener = NativeRuntime.listen(47130..47139)
      port = listener.local_address.ip_port
      log = File.join(dir, "api.log")
      { api: api, ruby: RbConfig.ruby, listener: listener, port: port, sock: Dir.mktmpdir("native-sock-"),
        log: File.open(log, "a", 0o600), role_env: ENV.to_h }.each { |name, value| workspace.instance_variable_set(:"@#{name}", value) }
      begin
        workspace.serve_api
        response = Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/v1/health"))
        assert_equal "200", response.code
        assert_equal "ok", JSON.parse(response.body).fetch("status")
        assert_includes File.read(log), "Inherited tcp://127.0.0.1:#{port}", "Puma bound a socket of its own"
      rescue StandardError, Minitest::Assertion
        warn File.read(log) # The API's own account of a failed start.
        raise
      ensure
        workspace.stop
      end
    end
  end
end
