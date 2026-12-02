# check=error=true

# No `# syntax=` line: it would make BuildKit pull and run a build frontend
# image at every build, and this file needs nothing beyond the frontend
# built into Docker. Every image named here carries a digest (rule AR-004).

# The API image. Build and run it with compose.yaml at the repository root,
# which publishes the API on 127.0.0.1 only and passes the settings from
# .env; docs/DEPLOY.md says how. Do not run it with `-p 3000:3000`, which
# would publish it on every interface.

# The tag names the Ruby version in .ruby-version, and the digest pins the
# image behind the tag (docs/adr/0002); change all three together. The tag
# is written out, not taken from an ARG, because Dependabot reads only a
# literal tag (scripts/test_e2e_core_loop.py checks both).
FROM docker.io/library/ruby:4.0.10-slim@sha256:ccc3afdcf3fdf474e7faea6b82ee071e5744c1c045bbf126cc9ecd407f8ce0df AS base

# Rails app lives here
WORKDIR /rails

# Install base packages
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y curl libjemalloc2 postgresql-client && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Set production environment variables and enable jemalloc for reduced memory usage and latency.
ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so"

# Throw-away build stage to reduce size of final image
FROM base AS build

# Install packages needed to build gems
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git libpq-dev libyaml-dev pkg-config && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Install application gems
COPY vendor/* ./vendor/
COPY Gemfile Gemfile.lock ./

RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    # -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
    bundle exec bootsnap precompile -j 1 --gemfile

# Copy application code
COPY . .

# Precompile bootsnap code for faster boot times.
# -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
RUN bundle exec bootsnap precompile -j 1 app/ lib/




# Final stage for app image
FROM base

# The release's sign-in mode is part of the image, independent of the Mac's .env.
ARG LEVERAGE_SIGN_IN_MODE=development
ARG LEVERAGE_RELEASE_BUILD=
RUN case "$LEVERAGE_SIGN_IN_MODE" in \
      hosted) printf '%s\n' "$LEVERAGE_RELEASE_BUILD" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' ;; \
      development) test -z "$LEVERAGE_RELEASE_BUILD" ;; *) exit 1 ;; esac && \
    printf '%s\n' "$LEVERAGE_SIGN_IN_MODE" > /etc/leverage-owner-auth && \
    printf '%s\n' "$LEVERAGE_RELEASE_BUILD" > /etc/leverage-release-build

# Run and own only the runtime files as a non-root user for security
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash
USER 1000:1000

# Copy built artifacts: gems, application
COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start the server by default, this can be overwritten at runtime
EXPOSE 3000
CMD ["./bin/rails", "server"]
