# iexcat image: browser VAD assets (node), release build (hexpm/elixir), slim runtime.
# Built for linux/amd64 and linux/arm64 by .github/workflows/image.yml.

ARG ELIXIR_VERSION=1.19.7
ARG OTP_VERSION=28.5.0.9
ARG DEBIAN_VERSION=trixie-20261123-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${DEBIAN_VERSION}"

# 1. VAD npm packages (vad-web, onnxruntime-web): esbuild bundles their JS into app.js and
# `mix assets.deploy` copies the model and ONNX runtime files to priv/static/vad.
# The files are platform-independent, so npm runs natively instead of under QEMU.
FROM --platform=$BUILDPLATFORM docker.io/node:22-slim AS assets
WORKDIR /assets
COPY assets/package.json assets/package-lock.json ./
RUN npm ci --no-audit --no-fund

# 2. Release build.
FROM ${BUILDER_IMAGE} AS builder

RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git \
  && rm -rf /var/lib/apt/lists/*

# The BEAM JIT segfaults under QEMU (arm64 builds on amd64 runners).
ENV ERL_FLAGS="+JMsingle true"
ENV MIX_ENV="prod"
WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

RUN mix do tailwind.install --if-missing + esbuild.install --if-missing

COPY priv priv
COPY lib lib
RUN mix compile

COPY assets assets
COPY --from=assets /assets/node_modules assets/node_modules
RUN mix assets.deploy

COPY config/runtime.exs config/
COPY rel rel
RUN mix release

# 3. Runtime.
FROM ${RUNNER_IMAGE} AS final

LABEL org.opencontainers.image.source="https://github.com/zaalipro/iexcat"

RUN apt-get update \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales tzdata ca-certificates curl \
  && rm -rf /var/lib/apt/lists/*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8 LANGUAGE=en_US:en LC_ALL=en_US.UTF-8

# uid 1000 owns /data; the installer chowns the host's data directory to match.
RUN useradd --uid 1000 --create-home iexcat && mkdir /data && chown iexcat:iexcat /data

WORKDIR /app
ENV MIX_ENV="prod" IEXCAT_DATA_DIR=/data RELEASE_TMP=/tmp PORT=4000
COPY --from=builder --chown=root:root /app/_build/prod/rel/iexcat ./

USER iexcat
VOLUME /data
EXPOSE 4000

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s \
  CMD curl -fsS http://localhost:4000/healthz || exit 1

CMD ["/bin/sh", "-c", "/app/bin/migrate && exec /app/bin/server"]
