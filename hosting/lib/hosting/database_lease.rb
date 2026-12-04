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
  # that succeeds only once the last holder's time has passed and no drop
  # of the release before ADR 0035 has time left on its mark, and adds
  # one to the app's fence: the holder's token, larger than any taken
  # before. The holder then raises the database's own fence to its token
  # (AppDatabase#raise_fence!), so from that moment no statement of an
  # earlier holder can run, wherever it paused. Before each statement that
  # changes anything, the holder renews the lease, only while it is still
  # its own (holder and token), and asks its validity check; and the
  # statement itself runs only while the database's fence is still at most
  # its token (AppDatabase, fenced statements). A record write under the
  # lease is conditional on the same holder and token.
  #
  # The time is for liveness only: a holder that stopped without
  # releasing (a Lambda timeout) is outlived, and its next statement, if
  # it ever resumes, meets the higher fence. Correctness never rests on a
  # clock.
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

    attr_reader :app_id, :holder, :token, :app

    # Takes the lease, raises the database's fence, runs the validity
    # check, yields the lease and releases it, whatever happened.
    # valid: called after each renewal, before each statement; raises to
    # stop the operation (Deployer#fence!).
    def self.hold(deps, app_id, purpose, valid: -> {}, patience: PATIENCE)
      lease = new(deps, app_id, purpose, valid)
      lease.take(patience)
      begin
        AppDatabase.new(deps.database, log: deps.log).raise_fence!(app_id, lease.token)
        lease.check!
        yield lease
      ensure
        lease.release
      end
    end

    def initialize(deps, app_id, purpose, valid)
      @deps = deps
      @store = deps.store
      @app_id = app_id
      @holder = "#{purpose}/#{SecureRandom.hex(8)}"
      @valid = valid
    end

    def take(patience)
      waited = 0
      begin
        @app = @store.take_database_lease(@app_id, @holder, SECONDS)
        @token = @app[Store::DATABASE_FENCE]
      rescue ConditionFailed
        raise Held, "another operation holds the database of #{@app_id}" if waited >= patience
        @deps.sleeper.call(POLL)
        waited += POLL
        retry
      end
    end

    # Renews the lease while it is still this holder's, reads the app as it
    # now is, and asks the validity check. Lost otherwise.
    def check!
      @app = @store.renew_database_lease(@app_id, @holder, @token, SECONDS)
      @valid.call
      @app
    rescue ConditionFailed
      raise Lost, "the database lease of #{@app_id} is no longer #{@holder}"
    end

    # Records grant_id as the maker of the login or the database
    # (resource), before the first statement that makes it, only while the
    # lease is this holder's (Store#record_database_maker).
    def record_maker(resource, grant_id, nothing_there: false)
      @app = @store.record_database_maker(@app_id, @holder, @token, resource, grant_id, nothing_there: nothing_there)
    rescue ConditionFailed
      raise Lost, "the database lease of #{@app_id} is no longer #{@holder}"
    end

    def clear_maker(resource, grant_id)
      @app = @store.clear_database_maker(@app_id, @holder, @token, resource, grant_id)
    rescue ConditionFailed
      raise Lost, "the database lease of #{@app_id} is no longer #{@holder}"
    end

    # Records whether the database is closed at the size cap, after the
    # statements that closed or opened it, only while the lease is this
    # holder's.
    def record_full(full)
      @app = @store.record_database_full(@app_id, @holder, @token, full)
    rescue ConditionFailed
      raise Lost, "the database lease of #{@app_id} is no longer #{@holder}"
    end

    def release
      @store.release_database_lease(@app_id, @holder) if @token
    rescue StandardError => e
      @deps.log.call({ "event" => "database_lease_unreleased", "app_id" => @app_id, "error" => e.class.name })
    end
  end
end
