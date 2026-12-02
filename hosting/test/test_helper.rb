require "minitest/autorun"
require "json"
require "openssl"
require_relative "../lib/hosting"
require_relative "support/fakes"
require_relative "support/world"

# Rails' Array#sole, which plain Ruby lacks: the one element, or a failure.
class Array
  def sole
    raise Minitest::Assertion, "expected one element, got #{length}" unless length == 1
    first
  end
end
