# syntax=docker/dockerfile:1.7.0@sha256:dbbd5e059e8a07ff7ea6233b213b36aa516b4c53c645f1817a4dd18b83cbea56

# Pin the toolchain/runtime image so a rebuild cannot silently replace its
# operating-system or language packages. Override only as an intentional,
# reviewed image update.
ARG ELIXIR_IMAGE=elixir:1.19-otp-28-slim@sha256:dff666bd232f8acd33fa7b9f5256ac7dba91c7dd9a493239c594051db18e34f6

FROM ${ELIXIR_IMAGE} AS build

ARG HEX_VERSION=2.2.1

ENV MIX_ENV=prod
WORKDIR /opt/symphony

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      git \
    && rm -rf /var/lib/apt/lists/* \
    && mix local.hex "${HEX_VERSION}" --force \
    && mix local.rebar --force

COPY mix.exs mix.lock ./
RUN mix deps.get --only prod \
    && mix deps.compile

COPY config ./config
COPY lib ./lib
COPY priv ./priv
RUN mix compile

FROM ${ELIXIR_IMAGE} AS runtime

ARG APP_UID=10001
ARG APP_GID=10001

ENV HOME=/home/symphony \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    MIX_ENV=prod \
    SYMPHONY_HEALTHCHECK_PATH=/healthz \
    SYMPHONY_LOGS_ROOT=/var/log/symphony \
    SYMPHONY_PORT=4000 \
    SYMPHONY_WORKFLOW_FILE=/etc/symphony/WORKFLOW.md

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
      bash \
      ca-certificates \
      curl \
      tini \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid "${APP_GID}" symphony \
    && useradd --uid "${APP_UID}" --gid "${APP_GID}" --create-home --shell /bin/bash symphony \
    && install -d -o symphony -g symphony \
      /etc/symphony \
      /opt/symphony \
      /var/log/symphony

# Keep Mix and the compiled production tree in the runtime image so the
# dedicated one-shot migrator and maintenance containers use the exact same
# reviewed code as the coordinator. No host Elixir tooling is required.
COPY --from=build --chown=symphony:symphony /opt/symphony/mix.exs /opt/symphony/mix.exs
COPY --from=build --chown=symphony:symphony /opt/symphony/mix.lock /opt/symphony/mix.lock
COPY --from=build --chown=symphony:symphony /opt/symphony/config /opt/symphony/config
COPY --from=build --chown=symphony:symphony /opt/symphony/lib /opt/symphony/lib
COPY --from=build --chown=symphony:symphony /opt/symphony/priv /opt/symphony/priv
COPY --from=build --chown=symphony:symphony /opt/symphony/deps /opt/symphony/deps
COPY --from=build --chown=symphony:symphony /opt/symphony/_build /opt/symphony/_build
COPY --from=build --chown=symphony:symphony /root/.mix /home/symphony/.mix

COPY --chmod=0555 docker/entrypoint.sh /usr/local/bin/symphony-entrypoint
COPY --chmod=0555 docker/healthcheck.sh /usr/local/bin/symphony-healthcheck

WORKDIR /opt/symphony
USER symphony:symphony

EXPOSE 4000

HEALTHCHECK --interval=15s --timeout=5s --start-period=45s --retries=5 \
  CMD ["/usr/local/bin/symphony-healthcheck"]

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/symphony-entrypoint"]
