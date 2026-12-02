require "test_helper"

# The credential hold reasons and the seat-bound hold reasons have one home,
# Leverage::Holds (rule AR-002). Six files once kept their own copy of the
# credential list and two of the seat-bound list, so a new credential reason
# added to one copy would have been missed by the others. Comments are not
# code and are skipped.
class HoldReasonListsTest < ActiveSupport::TestCase
  ROOT = Rails.root
  HOME = "lib/leverage/holds.rb".freeze
  # A literal list that holds both credential reasons, in either order.
  COPY = /%w\[[^\]]*\bcredential_(limit|signed_out)\b[^\]]*\bcredential_(limit|signed_out)\b[^\]]*\]/

  test "the credential reasons are hold reasons of the registry" do
    reasons = Leverage::Contract.registry.fetch("hold_reasons").map { |entry| entry.fetch("reason") }

    assert_equal %w[credential_limit credential_signed_out], Leverage::Holds::CREDENTIAL
    assert_empty Leverage::Holds::CREDENTIAL - reasons
  end

  test "the seat-bound reasons are seat_paused and the credential reasons" do
    assert_equal [ "seat_paused" ] + Leverage::Holds::CREDENTIAL, Leverage::Holds::SEAT_BOUND
  end

  test "no file but holds.rb writes its own list of the credential reasons" do
    files = Dir[ROOT.join("{app,lib}", "**", "*.rb")].sort - [ ROOT.join(HOME).to_s ]
    copies = files.flat_map do |file|
      File.read(file).each_line.with_index(1).filter_map do |line, number|
        "#{file.delete_prefix("#{ROOT}/")}:#{number}" if !line.strip.start_with?("#") && COPY.match?(line)
      end
    end

    assert_empty copies
    assert_match COPY, File.read(ROOT.join(HOME)), "the scan no longer sees the list in holds.rb"
  end
end
