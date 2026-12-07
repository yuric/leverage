# The per-account half of the sign-in limit; the per-address half is the
# "sign-in/failures" throttle (10 failures per address in 15 minutes).
# Password attempts on one email, from any address, are slowed down rather
# than shut out, so failures someone else causes can never lock the owner
# out for more than LONGEST:
#
# - The first FREE attempts in a rolling 15 minutes go ahead at once.
# - Each later one waits 1, 2, 4 ... seconds from the one before, at most
#   LONGEST, and is refused with the wait (429 and Retry-After) before any
#   password is checked. A refusal does not count or lengthen the wait.
# - The count ends after 15 quiet minutes, or when the password is right.
# - An address that got the password right in the last KNOWN_FOR (a sign-in,
#   an account deletion's check or a completed password reset) is not
#   slowed down for that email, so the owner is not held up by failures
#   from elsewhere. It still has the per-address limit.
#
# The email is normalized as User normalizes it and is counted whether or
# not an account has it, so the answer says nothing about which exist.
module SignInLimit
  SCOPE = "sign-in/account".freeze
  KNOWN = "sign-in/known-address".freeze
  FREE = 20
  LONGEST = 60
  KNOWN_FOR = 30.days

  # Counts one password attempt on the email from the address. Returns nil
  # when it may go ahead, else the whole seconds to wait.
  def self.attempt(email, address)
    email = normalize(email)
    return if RequestLimit.remembered?(KNOWN, "#{email}\0#{address}")

    RequestLimit.backoff(SCOPE, email, FREE, LONGEST)
  end

  # The password was right: the email's count ends and the address is known.
  def self.passed(email, address)
    RequestLimit.forget(SCOPE, normalize(email))
    known(email, address)
  end

  # The address proved the owner another way (a completed password reset).
  # The count stands: it slows down guesses from everywhere else.
  def self.known(email, address)
    RequestLimit.remember(KNOWN, "#{normalize(email)}\0#{address}", KNOWN_FOR)
  end

  def self.normalize(email) = User.normalize_value_for(:email_address, email.to_s)
  private_class_method :normalize
end
