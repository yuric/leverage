# The hosting service's test image: Ruby 3.4, as on Lambda's ruby3.4 runtime, the locked
# gems and the code. The Lambda functions themselves run from a zip on
# Lambda's managed Ruby runtime (hosting/README.md, Packaging).
FROM docker.io/library/ruby:3.4.13-slim@sha256:b52345aadece7434239b7d331ac4e812e79ebbb1d27b9180b2c2685e880fdd8d AS base
WORKDIR /hosting
ENV BUNDLE_FROZEN=true

FROM base AS build
# bigdecimal, which the AWS SDK needs, builds a native extension.
RUN apt-get update -qq && apt-get install --no-install-recommends -y build-essential && rm -rf /var/lib/apt/lists/*
COPY Gemfile Gemfile.lock ./
RUN bundle install && rm -rf /usr/local/bundle/ruby/*/cache

FROM base
COPY --from=build /usr/local/bundle /usr/local/bundle
RUN useradd --create-home --uid 1000 hosting && chown hosting /hosting
USER hosting
COPY --chown=hosting:hosting . .
CMD ["bin/test"]
