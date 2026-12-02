# The hosting service of Hosted apps (docs/hosted-apps/PRD.md, ADR 0030).
# Every call to AWS goes through an adapter in lib/hosting/aws/; the domain
# code here takes its adapters as arguments, so tests run on fakes.
require "json"
require "openssl"
require "securerandom"
require "time"

module Hosting
end

Dir[File.join(__dir__, "hosting", "*.rb")].sort.each { |file| require_relative file }
