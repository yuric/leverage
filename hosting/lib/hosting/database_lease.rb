module Hosting
  # The one exclusive, fenced lease on an app's database and login (ADR
  # 0035; hosting-api.md, "The app's database"). Every operation that
  # makes, changes the password of, hardens, opens, closes, drops or
  # records the maker of them holds it, from before its first check until
  # after its last statement and its last record write: a deploy worker's
  # database step, a Waive's removal of its grant's deploy, a removal of
  # the whole app, and the size cap's close or open (Jobs#limit_under_lease).
  #
  # Taking it is one conditional write on the app record (Store#take_database_lease)
  # that succeeds only once the last holder's time has passed, on a
  # record of this release's format (Store::FORMAT; UnsupportedFormat
  # otherwise), and adds one to the app's fence: the holder's token,
  # larger than any taken before. The holder then raises the database's own fence to its token
  # (AppDatabase#raise_fence!), so from that moment no statement of an
  # earlier holder can run, wherever it paused. Before each statement that
  # changes anything, the holder renews the lease, only while it is still
  # its own (holder and token), and asks its validity check; and the
  # statement itself runs only while the database's fence is still at most
  # its token (AppDatabase, fenced statements). A record write under the
  # lease is conditional on the same holder and token.
  #
  # The lease's time is for liveness only: a holder that stopped without
  # releasing (a Lambda timeout) is outlived, and its next statement, if
  # it ever resumes, meets the higher fence. No fenced statement rests on
  # a clock. The one making statement that cannot be fenced, CREATE
  # DATABASE, makes only what no one can reach or publish (AppDatabase),
  # and is sent under a mark that says until when it may land (making),
  # which a removal waits out before it is done.
  class DatabaseLease
    # Longer than any one statement takes (DataApi::RESUME_WAIT, 60 s, for
    # a cluster resuming, and the statement itself); renewed before each.
    SECONDS = 120
    # A taker waits, asking again this often, for at most PATIENCE: a
    # holder that stopped is outlived in one wait.
    POLL = 5
    PATIENCE = SECONDS + POLL

    # The lease is another holder's still: the operation is tried again
    # later (a deploy fails database_failed; a removal stays unfinished).
    class Held < StandardError; end
    # The holder no longer holds it, or the database's fence passed its
    # token: it changes nothing more.
    class Lost < StandardError; end

    # A statement sent to the cluster has run, or been given up, this
    # long after it was sent: the Data API ends a statement after 45
    # seconds, and a request waits for a resuming cluster only inside
    # its sender's own time (DataApi::RESUME_WAIT).
    LANDING = 120

    attr_reader :app_id, :holder, :token, :app

    # Takes the lease, raises the database's fence, runs the validity
    # check, yields the lease and releases it, whatever happened.
    # valid: called after each renewal, before each statement; raises to
    # stop the operation (Deployer#fence!). sends_until: the time by which
    # the holder's process has certainly stopped and sends nothing more
    # (a deploy worker's hold of its deploy), for a holder that may make
    # the database (making).
    #
    # time_left: for a holder with a deadline (the minute guard), the
    # seconds it may still spend, asked before the lease is taken, before
    # the fence is raised and again before the first renewal. With less
    # than a bounded statement needs (AppDatabase::SHORTEST_DROP) any of
    # those times, nothing is yielded and nil returned (no lease is taken
    # at the first); the fence's statements, the take and every renewal
    # are given only what is left. release_left: the seconds left for the
    # release, which the caller keeps beyond time_left; the release is
    # given that, and never less than RELEASE_SECONDS.
    def self.hold(deps, app_id, purpose, valid: -> {}, patience: PATIENCE, sends_until: nil, time_left: nil,
                  release_left: nil)
      return nil unless AppDatabase.enough_time?(time_left&.call)

      lease = new(deps, app_id, purpose, valid, sends_until, time_left: time_left, release_left: release_left)
      begin
        lease.take(patience)
        return nil unless AppDatabase.enough_time?(time_left&.call)

        AppDatabase.new(deps.database, log: deps.log).raise_fence!(app_id, lease.token, time_left: time_left)
        return nil unless AppDatabase.enough_time?(time_left&.call)

        lease.check!
        yield lease
      ensure
        lease.release
      end
    end

    # The seconds a release under a deadline is given at least: a single
    # conditional write, kept out of what the holder's work may spend.
    RELEASE_SECONDS = 2

    def initialize(deps, app_id, purpose, valid, sends_until = nil, time_left: nil, release_left: nil)
      @sends_until = sends_until
      @deps = deps
      @store = deps.store
      @app_id = app_id
      @holder = "#{purpose}/#{SecureRandom.hex(8)}"
      @valid = valid
      @time_left = time_left
      @release_left = release_left
    end

    def take(patience)
      waited = 0
      begin
        @app = @store.take_database_lease(@app_id, @holder, SECONDS, timeout: write_timeout)
        @token = @app[Store::DATABASE_FENCE]
      rescue ConditionFailed
        # A record of another format is refused, not waited for.
        @store.app(@app_id)
        raise Held, "another operation holds the database of #{@app_id}" if waited >= patience
        @deps.sleeper.call(POLL)
        waited += POLL
        retry
      rescue StandardError
        # The write may have landed though no answer came (a timeout): the
        # release, conditional on this holder, is still sent.
        @taken_unknown = true
        raise
      end
    end

    # Renews the lease while it is still this holder's, reads the app as it
    # now is, and asks the validity check. Lost otherwise.
    def check!
      @app = @store.renew_database_lease(@app_id, @holder, @token, SECONDS, timeout: write_timeout)
      @valid.call
      @app
    rescue ConditionFailed
      raise Lost, "the database lease of #{@app_id} is no longer #{@holder}"
    end

    # Records grant_id as the maker of the login or the database
    # (resource), before the first statement that makes it, only while the
    # lease is this holder's (Store#record_database_maker).
    def record_maker(resource, grant_id)
      written { @store.record_database_maker(@app_id, @holder, @token, resource, grant_id) }
    end

    def clear_maker(resource, grant_id)
      written { @store.clear_database_maker(@app_id, @holder, @token, resource, grant_id) }
    end

    # A Waive's mark before it drops what its grant made
    # (Store#mark_waive_dropping): false, with nothing written, when the
    # app is no longer as the caller read it (it went live, or its
    # newest grant is another). That says only that something changed:
    # the caller reads the app again and decides again.
    def mark_dropping(grant_id, latest_grant_id)
      marked = @store.mark_waive_dropping(@app_id, @holder, @token, grant_id, latest_grant_id)
      @app = @store.app(@app_id)
      marked
    rescue ConditionFailed
      raise Lost, "the database lease of #{@app_id} is no longer #{@holder}"
    end

    # Removes a mark a stopped Waive left (Store#clear_waive_dropping).
    def clear_dropping
      written { @store.clear_waive_dropping(@app_id, @holder, @token) }
    end

    # Around a CREATE DATABASE (the block). First the app records, only
    # while the lease is this holder's, until when a CREATE DATABASE this
    # holder sends may still land: LANDING after its process has
    # certainly stopped (sends_until), and never earlier than a mark
    # already there. Once the block has ended without raising, the
    # statement has answered and nothing of it is in flight, so the mark
    # goes back to what it was. A block that raised, or a process that
    # stopped, leaves the mark: the statement may have been sent and not
    # yet run.
    def making
      now = @deps.now.to_i
      earlier = @app[Store::DATABASE_MAKING_UNTIL]
      earlier = nil unless earlier && earlier > now
      lands_by = (@sends_until || @deps.now).to_i + LANDING
      written { @store.mark_database_making(@app_id, @holder, @token, [earlier, lands_by].compact.max) }
      result = yield
      written { @store.mark_database_making(@app_id, @holder, @token, earlier) }
      result
    end

    # Whether a CREATE DATABASE some holder sent may still land (making),
    # as the lease last read the app.
    def making_may_land?
      mark = @app[Store::DATABASE_MAKING_UNTIL]
      !mark.nil? && mark > @deps.now.to_i
    end

    # Records whether the database is closed at the size cap, after the
    # statements that closed or opened it, only while the lease is this
    # holder's.
    def record_full(full)
      written { @store.record_database_full(@app_id, @holder, @token, full) }
    end

    # A record write under the lease: Lost once it is no longer this
    # holder's.
    def written
      @app = yield
    rescue ConditionFailed
      raise Lost, "the database lease of #{@app_id} is no longer #{@holder}"
    end

    # A release that fails or times out leaves the lease to pass at its
    # time (SECONDS), as a holder that stopped does.
    def release
      return unless @token || @taken_unknown

      timeout = @release_left && [@release_left.call, RELEASE_SECONDS].max
      @store.release_database_lease(@app_id, @holder, timeout: timeout)
    rescue StandardError => e
      @deps.log.call({ "event" => "database_lease_unreleased", "app_id" => @app_id, "error" => e.class.name })
    end

    private

    # What a lease write is given under a deadline (nil: none); too little
    # left to begin it is a Timeout::Error, as for a bounded statement
    # (AppDatabase#bounded).
    def write_timeout
      return nil unless @time_left

      seconds = @time_left.call
      raise Timeout::Error, "no time left for the lease write of #{@app_id}" unless AppDatabase.enough_time?(seconds)

      seconds
    end
  end
end
