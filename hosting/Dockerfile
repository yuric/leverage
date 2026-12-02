# The hosting service's test image: the repository's pinned Ruby, the locked
# gems and the code. The Lambda functions themselves run from a zip on
# Lambda's managed Ruby runtime (hosting/README.md, Packaging).
FROM docker.io/library/ruby:4.0.10-slim@sha256:a4b3e62bfe56bd267a3aeacc1b89aea96be919faa0c7d77c6346e2ac14f6c175 AS base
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
