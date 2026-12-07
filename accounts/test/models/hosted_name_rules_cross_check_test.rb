require "test_helper"

# The hosted-app naming rules live in more than one place: the API checks a
# rename's prefix (api/lib/leverage/hosted_apps.rb, prefix_problem), the
# hosting service checks it again (hosting/lib/hosting/ids.rb,
# rename_prefix?), and this service limits and reads names too. A copy that
# drifts lets one side accept a name the other refuses. compose.test.yaml
# mounts the hosting lib/ in HOSTING_LIB and the API's hosted_apps.rb in
# API_HOSTED_APPS, both read-only; each is loaded into a module of its own,
# so neither Hosting nor Leverage meets this service's.
class HostedNameRulesCrossCheckTest < ActiveSupport::TestCase
  # The rename prefix's name suffix: the hyphen and four drawn characters.
  SUFFIX_LITERAL = "/-[a-z0-9]{4}\\z/".freeze

  setup do
    lib = ENV["HOSTING_LIB"].presence
    api = ENV["API_HOSTED_APPS"].presence
    unless lib && api
      message = "HOSTING_LIB and API_HOSTED_APPS name the other services' sources (compose.test.yaml mounts them)"
      # On CI a missing mount must not pass as a skip.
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
    refused_for_word = @hosting::BLOCKED_WORDS.map { |word| @api.prefix_problem(word) }
    assert refused_for_word.all? { |problem| problem.to_s.include?("can't contain") }
  end

  test "both services read a name's prefix the same way" do
    names = ["shop-abcd", "my-app-0z9y", "a-b2c3", "shop-abc", "shop-abcde", "shop-ABCD", "abcd", "-abcd", "shop-ab_d", ""]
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

  # Names at the rule's edges: every blocked word alone, inside a longer
  # name, split by hyphens and digits, in capitals and as lookalikes; the
  # hyphen, "xn--" and length rules; and ordinary names.
  def corpus
    words = @hosting::BLOCKED_WORDS | @api::BLOCKED_WORDS
    names = words.flat_map do |word|
      [word, word.upcase, "my-#{word}", "#{word}-shop", "x#{word}y", "#{word}9", word.chars.join("-"),
       word.chars.join("1"), word.tr("oles", "0135"), word.tr("oles", "0135").upcase, word[0..-2], word[1..],
       "#{word[0..1]}-#{word[2..]}", "#{word}#{word}"]
    end
    names + [
      "", "a", "ab", "a-b", "a1", "1a", "1", "0", "-", "-a", "a-", "-a-", "a--b", "xn--abc", "xn-abc", "ab--", "--ab",
      "shop", "my-shop", "my-app-2", "1-2-3", "a" * 41, "a" * 42, "a" * 43, "a" * 40 + "-", "a-" + "b" * 40, "a-" + "b" * 41,
      "Shop", "my_shop", "my shop", "shop.example", "shöp", "logın", "shop\n", "\nshop", "shop\nlogin",
      "pa-ypal", "pay-pal", "paypa1", "pa1pal", "g00gle", "go0gle", "l0gin", "app1e", "5ecure", "wal1et",
      "leve-rage", "lev3rage", "ageofl3ver", "age-of-lever", "mic-ro-soft", "micr0s0ft",
      # Negative cases: 4 is not read as a letter, and 1 reads as l, not i.
      "p4ypal", "4pple", "b4nk", "s1gnin",
      nil, 42, :shop, ["shop"]
    ]
  end
end
