# An sbx agent image plus Node.js (LTS), npm and pnpm (through corepack).
#
# BASE is the image `sbx` runs for the agent, saved with `sbx template save` (see README,
# "Node and pnpm in the sandbox"). The result keeps everything the base has: the agent (`codex`
# or `claude`), python3, git, gh, socat, the `agent` user and the entrypoint.
ARG BASE=orcasbx-base:codex
# Node's own image supplies the binary and npm. It is pinned by digest (the tag is only a label
# for people: 26-trixie-slim, Node 26.14.0, npm 11.21.3); a moved tag changes nothing here.
ARG NODE_IMAGE=node:26-trixie-slim@sha256:0266f6c9d930c7e62881a56f737231ea23fc02b0e96703da0784a09032f71389
FROM ${NODE_IMAGE} AS node

FROM ${BASE}
# Exact versions with the sha512 of their npm tarballs (`npm view <pkg>@<version> dist.integrity`,
# base64 turned into hex). To update them, see README, "Updating the pins".
ARG COREPACK_VERSION=0.37.0
ARG COREPACK_SHA512=514c0655b4f1ef3deda2b51d2625ee957ca16d4e53d4a0a95da984e6897408ea0ed7bf9bae97f6ea3cb97a166f1b42e8e2d8f6291235fdcee8424858196ad38b
ARG PNPM_VERSION=10.34.9
ARG PNPM_SHA512=f49b5a8ea0fdedb44bb3c0c1d6575092a53c2950d95b7ad15df11f17974877a2de3a01c07e934e9b28ce716e51c09a94962c7306d09be2e1e4b18a8c8762fd32
USER root
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
# The official binary links libatomic, which the agent image does not carry.
RUN apt-get update \
 && apt-get install --yes --no-install-recommends libatomic1 \
 && rm -rf /var/lib/apt/lists/*
# Node 25 and later no longer ship corepack: install it with npm, from a tarball whose sha512 is
# checked first, then let it provide pnpm; corepack checks the pnpm tarball against its own hash.
# COREPACK_HOME is shared and world-readable so `agent` finds pnpm without downloading it.
ENV COREPACK_HOME=/usr/local/share/corepack
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
 && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
 && cd "$(mktemp -d)" \
 && npm pack "corepack@${COREPACK_VERSION}" --silent \
 && echo "${COREPACK_SHA512}  corepack-${COREPACK_VERSION}.tgz" | sha512sum --check --strict \
 && npm install --global --prefix /usr/local "./corepack-${COREPACK_VERSION}.tgz" \
 && corepack enable --install-directory /usr/local/bin \
 && corepack prepare "pnpm@${PNPM_VERSION}+sha512.${PNPM_SHA512}" --activate \
 && chmod -R a+rX /usr/local/share/corepack \
 && node --version && npm --version && pnpm --version
USER agent
