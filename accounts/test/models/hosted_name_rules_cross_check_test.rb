require "test_helper"

# The hosted-app naming rules live in more than one place: the API checks a
# rename's prefix (api/lib/leverage/hosted_apps.rb, prefix_problem), the
# hosting service checks it again (hosting/lib/hosting/ids.rb,
# rename_prefix?), and this service limits and reads names too. A copy that
# drifts lets one side accept a name the other refuses. compose.test.yaml
# mounts the hosting lib/ in HOSTING_LIB, the API's hosted_apps.rb in
# API_HOSTED_APPS and the API's contract file app_names.json in APP_NAMES,
# all read-only; each Ruby file is loaded into a module of its own, so
# neither Hosting nor Leverage meets this service's. app_names.json holds
# the word lists and the cases every copy of the rule is checked against:
# the API's and the Mac app's tests read it themselves, and the hosting
# service's, whose test image holds only hosting/, is checked here.
#
# The API file is loaded by path, outside the API's Rails app, so its
# load-time constants (PREFIX, the word lists, SHORT_NAME and the rest) must
# stay literals: one built from another API class would raise NameError
# here. Method bodies may use other classes, except the ones this test
# calls (prefix_problem, prefix_refusal and prefix_of).
#
# The generated corpus only asserts that the two copies agree, and that
# every blocked word is refused. Whether a given lookalike ("p4ypal") is
# refused is the rule's business, which app_names.json's cases state.
class HostedNameRulesCrossCheckTest < ActiveSupport::TestCase
  # A name's suffix: the hyphen and its drawn characters, four for a
  # rename and up to eleven for a new app (HA-30).
  SUFFIX_LITERAL = "/-[a-z0-9]{4,11}\\z/".freeze
  # Letter pairs that read as one letter ("rn" as m, "vv" as w, "cl" as d,
  # "ii" as u), for folds of more than one character.
  PAIRS = %w[rn vv cl ii].freeze

  setup do
    lib = ENV["HOSTING_LIB"].presence
    api = ENV["API_HOSTED_APPS"].presence
    names = ENV["APP_NAMES"].presence
    unless lib && api && names
      message = "HOSTING_LIB, API_HOSTED_APPS and APP_NAMES name the other services' sources (compose.test.yaml mounts them)"
      # On CI (compose passes CI through) a missing mount must not pass as a skip.
      ENV["CI"].present? ? flunk(message) : skip(message)
    end
    @hosting_path = File.join(lib, "hosting/ids.rb")
    @api_path = api
    @hosting = load_into_sandbox(@hosting_path)::Hosting::Ids
    @api = load_into_sandbox(@api_path)::Leverage::HostedApps
    @names = JSON.parse(File.read(names))
  end

  test "both services hold the contract file's word lists" do
    %w[LEVERAGE_NAMES leverage_names SIGN_IN_WORDS sign_in_words BRANDS brands].each_slice(2) do |constant, key|
      assert_equal @names.fetch(key), @hosting.const_get(constant), "hosting's #{constant}"
      assert_equal @names.fetch(key), @api.const_get(constant), "the API's #{constant}"
    end
    %w[ONE_LIKE EITHER_DIGITS LETTER_PAIRS].each do |table|
      assert_equal @hosting.const_get(table), @api.const_get(table), table
    end
  end

  # The cases of app_names.json, on the hosting service's copy (the API's
  # contract tests run them on the API's): the owner's rename, and an
  # admin's that allows a brand, which then refuses only what else the
  # case is refused for.
  test "the hosting service refuses each of the contract file's cases as it says" do
    @names.fetch("cases").each do |entry|
      prefix, refused = entry.values_at("prefix", "refused")
      # In arrays: a verdict may be nil, which assert_equal will not take.
      assert_equal [refused], [@hosting.refusal(prefix)], prefix.inspect
      assert_equal refused.nil?, @hosting.rename_prefix?(prefix), prefix.inspect
      allowed_brand = refused == "brand" ? nil : refused
      assert_equal [allowed_brand], [@hosting.refusal(prefix, allow_brand: true)], "#{prefix.inspect}, brand allowed"
    end
  end

  test "both services accept and refuse the same rename prefixes, for the same reason" do
    corpus.each do |name|
      assert_equal @hosting.rename_prefix?(name), @api.prefix_problem(name).nil?,
        "hosting and the API disagree about the prefix #{name.inspect}"
      assert_equal [@hosting.refusal(name)], [@api.prefix_refusal(name)], "hosting and the API refuse #{name.inspect} differently"
    end
  end

  test "the corpus holds accepted and refused names, and every blocked word is refused" do
    verdicts = corpus.map { |name| @hosting.rename_prefix?(name) }
    assert_includes verdicts, true
    assert_includes verdicts, false
    blocked_words.each do |word|
      assert_not @hosting.rename_prefix?(word), "hosting accepts the blocked word #{word.inspect}"
      assert_includes @api.prefix_problem(word).to_s, "\"#{word}\"", "the API accepts the blocked word #{word.inspect}"
    end
  end

  test "both services read a name's prefix the same way" do
    # The names with a newline tell \z from $ in the suffix pattern.
    names = ["shop-abcd", "my-app-0z9y", "a-b2c3", "shop-abc", "shop-abcde", "shop-ABCD", "abcd", "-abcd", "shop-ab_d", "",
             "shop-abcd\n", "shop-abcd\nrest", "shop-abcd\n\n", "\nshop-abcd", "shop-abcdefghijk", "shop-abcdefghijkl",
             "link-in-bio-page-x1y2z3"]
    (names + corpus.grep(String)).each do |name|
      assert_equal @hosting.prefix_of(name), @api.prefix_of(name), "prefix_of differs for #{name.inspect}"
    end
    # A new app's suffix is 4 to 11 characters (HA-30).
    { "shop-abcde" => "shop", "shop-abcdefghijk" => "shop", "shop-abcdefghijkl" => "shop-abcdefghijkl",
      "link-in-bio-page-x1y2z3" => "link-in-bio-page", "shop-abc" => "shop-abc" }.each do |name, prefix|
      assert_equal prefix, @hosting.prefix_of(name), name
    end
  end

  # The hosting service's list of catalog short names (CatalogNames, HA-30)
  # is the one list; its test image holds only hosting/, so it is checked
  # here against the launch catalog the API publishes, whose entry ids are
  # their own short names (HostedApps.catalog_entry). An entry missing from
  # the list would deploy as "app-…".
  test "the hosting service lists every launch catalog entry's short name" do
    catalog = ENV["IMAGINARIUM_CATALOG"].presence
    unless catalog
      message = "IMAGINARIUM_CATALOG names the API's launch catalog (compose.test.yaml mounts it)"
      ENV["CI"].present? ? flunk(message) : skip(message)
    end
    listed = load_into_sandbox(File.join(ENV.fetch("HOSTING_LIB"), "hosting/catalog_names.rb"))::Hosting::CatalogNames::SHORT_NAMES
    ids = JSON.parse(File.read(catalog)).fetch("entries").map { |entry| entry.fetch("id") }
    shorts = ids.map { |id| id.downcase.gsub(/[^a-z0-9-]+/, "-")[0, 42].gsub(/\A-+|-+\z/, "") }
    assert_equal ids, shorts, "each launch entry's id is its own short name"
    assert_equal shorts.sort, listed.sort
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

  def blocked_words
    %w[LEVERAGE_NAMES SIGN_IN_WORDS BRANDS].flat_map { |list| @hosting.const_get(list) | @api.const_get(list) }
  end

  def load_into_sandbox(path)
    sandbox = Module.new
    sandbox.module_eval(File.read(path), path)
    sandbox
  end

  # Generated, so that a step of the rule changed on one side only shows:
  # for every blocked word of either copy, each letter replaced by each
  # digit (a lookalike digit added, or a digit no longer dropped) and by
  # each letter pair, and each digit inserted at every position of the
  # word and of each of those forms with a digit (digits dropped). Then
  # every printable ASCII character before, between and after letters
  # (the character class), and names at the rule's edges:
  # each word alone, in a longer name, split by hyphens and digits, in
  # capitals; the hyphen, "xn--", anchor and length rules; ordinary names.
  # A few thousand names.
  def corpus
    @corpus ||= begin
      words = blocked_words
      substitutes = ("0".."9").to_a + PAIRS
      generated = words.flat_map do |word|
        replaced = word.length.times.flat_map do |i|
          substitutes.map { |with| word[0...i] + with + word[(i + 1)..] }
        end
        inserted = ([word] + replaced.grep(/\A[a-z]*[0-9][a-z]*\z/)).flat_map do |form|
          (0..form.length).flat_map { |i| ("0".."9").map { |digit| form.dup.insert(i, digit) } }
        end
        replaced + inserted + [
          word, word.upcase, "my-#{word}", "#{word}-shop", "x#{word}y", word.chars.join("-"), word.chars.join("1"),
          word.tr("oles", "0135"), word.tr("oles", "0135").upcase, word[0..-2], word[1..],
          "#{word[0..1]}-#{word[2..]}", "#{word}#{word}", "#{word}s", "#{word}s-shop", "my-#{word}s", "pre#{word}",
          "pre-#{word}", "#{word}-#{word}", "#{word}2", "2#{word}-x"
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
      cases = @names.fetch("cases").map { |entry| entry["prefix"] }
      (generated + printable + edges + cases).uniq + [nil, 42, :shop, ["shop"]]
    end
  end
end
