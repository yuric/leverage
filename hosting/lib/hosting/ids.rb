module Hosting
  # The hosting service's opaque IDs and app names (hosting-api.md,
  # "Conventions"; HA-26).
  module Ids
    module_function

    BASE32 = "abcdefghijklmnopqrstuvwxyz234567".freeze
    NAME_SUFFIX = "abcdefghijklmnopqrstuvwxyz0123456789".freeze

    APP_ID = /\A[a-z2-7]{12}\z/
    GRANT_ID = /\Agrant_[a-z2-7]{26}\z/
    DEPLOY_ID = /\Adeploy_[a-z2-7]{26}\z/
    SHORT_NAME = /\A[a-z0-9](?:[a-z0-9-]{0,40}[a-z0-9])?\z/

    def token(length, alphabet, random)
      Array.new(length) { alphabet[random.rand(alphabet.length)] }.join
    end

    def app_id(random = SecureRandom)
      token(12, BASE32, random)
    end

    def grant_id(random = SecureRandom)
      "grant_#{token(26, BASE32, random)}"
    end

    def deploy_id(random = SecureRandom)
      "deploy_#{token(26, BASE32, random)}"
    end

    # Names no app is ever given (HA-26): the service's own hosts and names
    # kept for them. Apps live at <name>.ageoflever.com, beside them.
    RESERVED_NAMES = %w[accounts www admin api mail app apps help status login].freeze
    # Draws of a name before giving up; a reserved draw is drawn again.
    NAME_ATTEMPTS = 16

    def reserved_name?(name)
      RESERVED_NAMES.include?(name)
    end

    # The random characters after a name's prefix, the most a new app's
    # name takes (SUFFIX_LENGTH and one more for each of the
    # ControlApi::NAME_ATTEMPTS draws but the first, HA-30), and the most a
    # name may hold: a DNS label's 63 characters.
    SUFFIX_LENGTH = 4
    MAX_SUFFIX_LENGTH = 11
    NAME_LENGTH = 63

    # The catalog entry's short name and four random letters and digits
    # (more for a new app after a taken name, below), within the 63
    # characters of a DNS label, and never a reserved name.
    # length: more random characters, which a new app's name takes after
    # names were found taken (ControlApi#new_app!, HA-30): at most
    # MAX_SUFFIX_LENGTH, and never so many that the name passes 63
    # characters.
    # The suffix keeps every name off the reserved list today; the check
    # keeps it so if the form ever changes. check_words: the name of a new
    # app and of a rename (HA-28), whose drawn characters never complete a
    # blocked word (blocked_name?, with a brand the admin allowed): that
    # draw is drawn again. The prefix is checked by the caller
    # (Check.new_short_name, rename_prefix?).
    def app_name(short_name, random = SecureRandom, reserved: RESERVED_NAMES, check_words: false, allow_brand: false,
                 length: SUFFIX_LENGTH)
      prefix = short_name || "app"
      raise ArgumentError, "bad short name" unless SHORT_NAME.match?(prefix)
      raise ArgumentError, "bad suffix length" unless length.is_a?(Integer) && length >= SUFFIX_LENGTH
      length = [length, MAX_SUFFIX_LENGTH, NAME_LENGTH - prefix.length - 1].min
      NAME_ATTEMPTS.times do
        name = "#{prefix}-#{token(length, NAME_SUFFIX, random)}"
        return name unless reserved.include?(name) || (check_words && blocked_name?(name, allow_brand: allow_brand))
      end
      raise ArgumentError, "no free or allowed name drawn"
    end

    # The prefix of a name app_name made: the name without its hyphen and
    # its 4 to 11 drawn characters (HA-30).
    def prefix_of(name)
      name.sub(/-[a-z0-9]{4,11}\z/, "")
    end

    # Words no rename's prefix, and no new app's short name, may hold
    # (HA-28). A full brand check is the owner's decision. The API and the
    # Mac app hold the same lists, and api/contract/app_names.json the
    # cases all three are tested against.
    #
    # Leverage's own names, which would pass an app off as the service:
    # refused anywhere, the hyphens dropped.
    LEVERAGE_NAMES = %w[leverage ageoflever].freeze
    # The commonest words of sign-in pages: refused as a whole part between
    # hyphens, so "my-bank" is refused and "bankside-cafe" is not.
    SIGN_IN_WORDS = %w[login signin verify account secure wallet bank].freeze
    # Brands sign-in pages imitate: refused at the start of a part, so
    # "apple-pie" is refused and "pineapple" is not, unless an admin's
    # rename allows it (allow_brand).
    BRANDS = %w[paypal apple google microsoft amazon stripe].freeze
    BLOCKED_WORDS = (LEVERAGE_NAMES + SIGN_IN_WORDS + BRANDS).freeze
    # How a person may read a name. i and l read as one letter, in the name
    # and in the blocked words alike ("iogin", "slgnin"), and the hyphens
    # are dropped. Each 0, 1, 3, 4, 5, 7 and 8 reads as the letter it
    # resembles, o, l, e, a, s, t and b, or is dropped, each one either way
    # whatever the others are read as ("1og1n", "p4ypal", "log4in" reads
    # "login"). The other digits are dropped. The same tables are
    # the API's (HostedApps.prefix_problem): keep them equal.
    ONE_LIKE = %w[i l].freeze
    EITHER_DIGITS = %w[0134578 oleastb].freeze
    # rn reads as m and vv as w. Each blocked word is searched for in every
    # spelling these allow ("rnicrosoft"), in the name as it is written, so
    # a letter of the word is never paired with a neighbour of it
    # ("ageoflevern" is refused).
    LETTER_PAIRS = { "m" => %w[m rn], "w" => %w[w vv] }.freeze

    def spellings(word)
      word.tr(*ONE_LIKE).chars.reduce([""]) do |heads, char|
        heads.product(LETTER_PAIRS.fetch(char, [char])).map(&:join)
      end
    end

    # A blocked word as a read text may hold it: any of its spellings, with
    # each of its letters that a digit of EITHER_DIGITS resembles also
    # written as that digit, and any of those digits, dropped, before,
    # between and after its letters.
    def word_pattern(word)
      digits, letters = EITHER_DIGITS
      dropped = "[#{digits}]*"
      either = letters.chars.zip(digits.chars).to_h { |letter, digit| [letter, "[#{letter}#{digit}]"] }
      spelled = spellings(word).map { |spelling| spelling.chars.map { |char| either.fetch(char, char) }.join(dropped) }
      "#{dropped}(?:#{spelled.join('|')})#{dropped}"
    end

    # Each blocked word anywhere in a read text, as the whole of it, and at
    # its start.
    BLOCKED_ANYWHERE = BLOCKED_WORDS.to_h { |word| [word, /#{word_pattern(word)}/] }.freeze
    BLOCKED_PART = BLOCKED_WORDS.to_h { |word| [word, /\A#{word_pattern(word)}\z/] }.freeze
    BLOCKED_PART_START = BLOCKED_WORDS.to_h { |word| [word, /\A#{word_pattern(word)}/] }.freeze

    # A text as a person may read it, its EITHER_DIGITS still to be read
    # (word_pattern): in lower case, its hyphens dropped, with ONE_LIKE read
    # and the other digits dropped.
    def read(text)
      text.downcase.delete("-").tr(*ONE_LIKE).delete("0-9", "^#{EITHER_DIGITS.first}")
    end

    # The blocked word a name holds, read as a person would read it, or nil:
    # one of LEVERAGE_NAMES anywhere in the whole name, one of SIGN_IN_WORDS
    # as a whole part between its hyphens, or one of BRANDS at the start of
    # a part, unless allow_brand.
    def blocked_word(name, allow_brand: false)
      word_refusal_and_word(name, allow_brand: allow_brand)&.last
    end

    # Which check refuses a name, as api/contract/app_names.json names it
    # ("leverage", "sign_in" or "brand"), or nil.
    def word_refusal(name, allow_brand: false)
      word_refusal_and_word(name, allow_brand: allow_brand)&.first
    end

    def word_refusal_and_word(name, allow_brand: false)
      whole = read(name.to_s)
      parts = name.to_s.split("-").map { |part| read(part) }
      if (word = LEVERAGE_NAMES.find { |blocked| BLOCKED_ANYWHERE[blocked].match?(whole) })
        ["leverage", word]
      elsif (word = SIGN_IN_WORDS.find { |blocked| parts.any? { |part| BLOCKED_PART[blocked].match?(part) } })
        ["sign_in", word]
      elsif !allow_brand && (word = BRANDS.find { |blocked| parts.any? { |part| BLOCKED_PART_START[blocked].match?(part) } })
        ["brand", word]
      end
    end

    def blocked_name?(name, allow_brand: false)
      !blocked_word(name, allow_brand: allow_brand).nil?
    end

    # The prefix an owner or an admin types to rename an app, and the short
    # name a new app's grant carries (HA-28): the
    # short name's form, with no two hyphens together (so no label reads as
    # an IDNA "xn--" one) and no blocked word (blocked_name?). Leverage adds
    # the hyphen and the random characters (app_name: four for a rename,
    # up to MAX_SUFFIX_LENGTH for a new app), so a renamed
    # app's name, like a new one's, never equals a reserved name.
    def rename_prefix?(prefix, allow_brand: false)
      refusal(prefix, allow_brand: allow_brand).nil?
    end

    # Why a prefix is refused, as api/contract/app_names.json names it
    # ("form", "leverage", "sign_in" or "brand"), or nil. allow_brand: an
    # admin's rename that allows a brand.
    def refusal(prefix, allow_brand: false)
      return "form" unless prefix.is_a?(String) && SHORT_NAME.match?(prefix) && !prefix.include?("--")
      word_refusal(prefix, allow_brand: allow_brand)
    end
  end
end
