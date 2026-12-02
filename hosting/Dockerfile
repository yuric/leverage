# The hosting service's test image: Ruby 3.4, as on Lambda's ruby3.4 runtime, the locked
# gems and the code. The Lambda functions themselves run from a zip on
# Lambda's managed Ruby runtime (hosting/README.md, Packaging).
FROM docker.io/library/ruby:3.4.13-slim@sha256:d1495ff8630c2f86d61f9bda1b8951851f90274aa840c7e62e97876f7c4b3130 AS base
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
