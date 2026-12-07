require "test_helper"

# The hosted-app naming rules live in more than one place: the API checks a
# rename's prefix (api/lib/leverage/hosted_apps.rb, prefix_problem), the
# hosting service checks it again (hosting/lib/hosting/ids.rb,
# rename_prefix?), and this service limits and reads names too. A copy that
# drifts lets one side accept a name the other refuses. compose.test.yaml
# mounts the hosting lib/ in HOSTING_LIB and the API's hosted_apps.rb in
# API_HOSTED_APPS, both read-only; each is loaded into a module of its own,
# so neither Hosting nor Leverage meets this service's.
#
# The API file is loaded by path, outside the API's Rails app, so its
# load-time constants (PREFIX, BLOCKED_WORDS, SHORT_NAME and the rest) must
# stay literals: one built from another API class would raise NameError
# here. Method bodies may use other classes, except the ones this test
# calls (prefix_problem and prefix_of).
#
# These tests only assert that the two copies agree, and that every blocked
# word is refused. Whether a given lookalike ("p4ypal") is refused is the
# rule's business, so the rule can change on both sides without this file.
class HostedNameRulesCrossCheckTest < ActiveSupport::TestCase
  # The rename prefix's name suffix: the hyphen and four drawn characters.
  SUFFIX_LITERAL = "/-[a-z0-9]{4}\\z/".freeze
  # Letter pairs that read as one letter ("rn" as m, "vv" as w, "cl" as d,
  # "ii" as u), for folds of more than one character.
  PAIRS = %w[rn vv cl ii].freeze

  setup do
    lib = ENV["HOSTING_LIB"].presence
    api = ENV["API_HOSTED_APPS"].presence
    unless lib && api
      message = "HOSTING_LIB and API_HOSTED_APPS name the other services' sources (compose.test.yaml mounts them)"
      # On CI (compose passes CI through) a missing mount must not pass as a skip.
      ENV["CI"].present? ? flunk(message) : skip(message)
    end
    @hosting_path = File.join(lib, "hosting/ids.rb")
    @api_path = api
    @hosting = load_into_sandbox(@hosting_path)::Hosting::Ids
    @api = load_into_sandbox(@api_path)::Leverage::HostedApps
  end

  test "both services block the same words" do
    assert_equal @hosting::BLOCKED_WORDS.sort, @api::BLOCKED_WORDS.sort
  end

  test "both services accept and refuse the same rename prefixes" do
    corpus.each do |name|
      assert_equal @hosting.rename_prefix?(name), @api.prefix_problem(name).nil?,
        "hosting and the API disagree about the prefix #{name.inspect}"
    end
  end

  test "the corpus holds accepted and refused names, and every blocked word is refused" do
    verdicts = corpus.map { |name| @hosting.rename_prefix?(name) }
    assert_includes verdicts, true
    assert_includes verdicts, false
    (@hosting::BLOCKED_WORDS | @api::BLOCKED_WORDS).each do |word|
      assert_not @hosting.rename_prefix?(word), "hosting accepts the blocked word #{word.inspect}"
      assert_includes @api.prefix_problem(word).to_s, "can't contain", "the API accepts the blocked word #{word.inspect}"
    end
  end

  test "both services read a name's prefix the same way" do
    # The names with a newline tell \z from $ in the suffix pattern.
    names = ["shop-abcd", "my-app-0z9y", "a-b2c3", "shop-abc", "shop-abcde", "shop-ABCD", "abcd", "-abcd", "shop-ab_d", "",
             "shop-abcd\n", "shop-abcd\nrest", "shop-abcd\n\n", "\nshop-abcd"]
    (names + corpus.grep(String)).each do |name|
      assert_equal @hosting.prefix_of(name), @api.prefix_of(name), "prefix_of differs for #{name.inspect}"
    end
  end

  # A text tripwire, not a behavioural check: the accounts copies are inline
  # expressions that cannot be called, so each file must still hold the
  # literal. The API's and hosting's copies are also compared by behaviour
  # above (prefix_of).
  test "every copy of the name suffix pattern is the same" do
    sources = [@hosting_path, @api_path,
               Rails.root.join("app/controllers/admin/apps_controller.rb").to_s,
               Rails.root.join("app/models/hosting_rename.rb").to_s]
    sources.each do |path|
      assert File.read(path).include?(SUFFIX_LITERAL), "#{path} no longer holds the suffix pattern #{SUFFIX_LITERAL}"
    end
  end

  test "this service's prefix limit is the longest a short name can be" do
    assert_equal 42, HostingRename::PREFIX_LIMIT
    assert @hosting.rename_prefix?("a" * 42)
    assert_not @hosting.rename_prefix?("a" * 43)
    assert_nil @api.prefix_problem("a" * 42)
    assert @api.prefix_problem("a" * 43)
  end

  private

  def load_into_sandbox(path)
    sandbox = Module.new
    sandbox.module_eval(File.read(path), path)
    sandbox
  end

  # Generated, so that a step of the rule changed on one side only shows:
  # for every blocked word of either copy, each letter replaced by each
  # digit (a lookalike digit added, or a digit no longer dropped) and by
  # each letter pair, and each digit inserted at every position (digits
  # dropped). Then every printable ASCII character before, between and
  # after letters (the character class), and names at the rule's edges:
  # each word alone, in a longer name, split by hyphens and digits, in
  # capitals; the hyphen, "xn--", anchor and length rules; ordinary names.
  # A few thousand names.
  def corpus
    @corpus ||= begin
      words = @hosting::BLOCKED_WORDS | @api::BLOCKED_WORDS
      substitutes = ("0".."9").to_a + PAIRS
      generated = words.flat_map do |word|
        replaced = word.length.times.flat_map do |i|
          substitutes.map { |with| word[0...i] + with + word[(i + 1)..] }
        end
        inserted = (0..word.length).flat_map { |i| ("0".."9").map { |digit| word.dup.insert(i, digit) } }
        replaced + inserted + [
          word, word.upcase, "my-#{word}", "#{word}-shop", "x#{word}y", word.chars.join("-"), word.chars.join("1"),
          word.tr("oles", "0135"), word.tr("oles", "0135").upcase, word[0..-2], word[1..],
          "#{word[0..1]}-#{word[2..]}", "#{word}#{word}"
        ]
      end
      printable = (32..126).map(&:chr).flat_map { |c| ["a#{c}b", "#{c}a", "a#{c}"] }
      edges = [
        "", "a", "ab", "a-b", "a1", "1a", "1", "0", "-", "-a", "a-", "-a-", "a--b", "xn--abc", "xn-abc", "ab--", "--ab",
        "shop", "my-shop", "my-app-2", "1-2-3", "a" * 41, "a" * 42, "a" * 43, "a" * 40 + "-", "a-" + "b" * 40, "a-" + "b" * 41,
        "Shop", "my_shop", "my shop", "shop.example", "shöp", "logın", "shop\n", "\nshop", "shop\nlogin",
        "shop-abcd\n", "shop-abcd\nrest",
        "pa-ypal", "pay-pal", "paypa1", "pa1pal", "g00gle", "go0gle", "l0gin", "app1e", "5ecure", "wal1et",
        "leve-rage", "lev3rage", "ageofl3ver", "age-of-lever", "mic-ro-soft", "micr0s0ft"
      ]
      (generated + printable + edges).uniq + [nil, 42, :shop, ["shop"]]
    end
  end
end
