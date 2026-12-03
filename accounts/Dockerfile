FROM docker.io/library/ruby:4.0.10-slim@sha256:ccc3afdcf3fdf474e7faea6b82ee071e5744c1c045bbf126cc9ecd407f8ce0df AS base
WORKDIR /rails
ENV BUNDLE_FROZEN=true
# The locked Linux pg gem ships libpq. The final image needs only the
# distro's security updates for the packages named here (libc, zstd and
# shadow) on top of the pinned slim Ruby base.
RUN apt-get update -qq && apt-get install --no-install-recommends --only-upgrade -y \
    libc6 libc-bin libzstd1 login.defs passwd && rm -rf /var/lib/apt/lists/*

FROM base AS build
RUN apt-get update -qq && apt-get install --no-install-recommends -y build-essential libpq-dev libyaml-dev pkg-config && rm -rf /var/lib/apt/lists/*
COPY Gemfile Gemfile.lock ./
RUN bundle install && rm -rf /usr/local/bundle/ruby/*/cache

FROM base
ENV RAILS_ENV=production
COPY --from=build /usr/local/bundle /usr/local/bundle
RUN useradd --create-home --uid 1000 rails && chown rails /rails
USER rails
COPY --chown=rails:rails . .
EXPOSE 3000
CMD ["bundle", "exec", "puma", "-b", "tcp://0.0.0.0:3000"]
