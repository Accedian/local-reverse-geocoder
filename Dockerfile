# Image layer for building the application
# If the Node.js version changes, select the matching catalog candidate and refresh its digest.
## builder : tag: "artifactory.devhub-cloud.cisco.com/sto-cg-docker/node:v24.22.1-dev" ##
FROM artifactory.devhub-cloud.cisco.com/sto-cg-docker/node:v24.22.1-dev@sha256:0d2b8e79482e151afd7656f9a72a14a3afd6c99df7dab00598b340e2d0c00d98 AS build
# The -dev image defaults to a non-root user; apk package installation needs root.
USER root

RUN apk add --no-cache curl unzip

ARG WORKDIR_BASE=/usr/src/app
ARG GEONAMES_DUMP_DIR=${WORKDIR_BASE}/geonames_dump
WORKDIR ${WORKDIR_BASE}

COPY package.json ./
ENV PNPM_HOME="/pnpm"
ENV PATH="$PNPM_HOME:$PATH"
# Install Corepack from an exact tarball and verify it before executing it.
# The digest is kept here rather than in an ARG so --build-arg cannot relax the
# pin. npm is only used to install the already-verified local tarball, and
# lifecycle scripts are disabled because Corepack does not need them.
RUN COREPACK_VERSION=0.34.7 && \
    COREPACK_SHA512=77938bb93361e337892bcfaef86d7429272aae71ca34d9ba36f4785cedbc159c8114c184eb448d0ab05eb492f2291f47d711821ba5362f2b30b323cd74eea4c7 && \
    curl -fsSL --proto '=https' --tlsv1.2 \
      -o /tmp/corepack.tgz \
      "https://registry.npmjs.org/corepack/-/corepack-${COREPACK_VERSION}.tgz" && \
    ACTUAL_SHA512="$(sha512sum /tmp/corepack.tgz | awk '{print $1}')" && \
    test "$ACTUAL_SHA512" = "$COREPACK_SHA512" && \
    npm install -g --ignore-scripts /tmp/corepack.tgz && \
    rm /tmp/corepack.tgz && \
    corepack enable && \
    corepack install

# Corepack has already hydrated the hashed pnpm version. Do not allow it to
# resolve another package-manager artifact later in the build.
ENV COREPACK_ENABLE_NETWORK=0

# Create directories
RUN mkdir -p \
  ${GEONAMES_DUMP_DIR}/admin1_codes \
  ${GEONAMES_DUMP_DIR}/cities1000

# Download geonames data (only admin1 codes and cities - minimal set for actual usage)
RUN curl -L -o ${GEONAMES_DUMP_DIR}/admin1_codes/admin1CodesASCII.txt https://download.geonames.org/export/dump/admin1CodesASCII.txt && \
  curl -L -o ${GEONAMES_DUMP_DIR}/cities1000/cities1000.zip https://download.geonames.org/export/dump/cities1000.zip && \
  unzip ${GEONAMES_DUMP_DIR}/cities1000/cities1000.zip -d ${GEONAMES_DUMP_DIR}/cities1000 && \
  rm ${GEONAMES_DUMP_DIR}/*/*.zip

COPY pnpm-lock.yaml pnpm-workspace.yaml tsconfig.json ./
COPY src ./src/
RUN pnpm install --frozen-lockfile --prod=false
RUN pnpm run build:app

# Pre-bake geocoder data (build k-d tree and serialize with V8)
RUN pnpm run prebake

# Guard: the deprecated `request` library must never be (re)installed.
RUN if [ -e node_modules/request/package.json ]; then \
      echo 'ERROR: forbidden dependency "request" is present in node_modules' >&2; \
      exit 1; \
    fi

# Construct a portable production dependency tree after compilation and
# prebaking. Build-only TypeScript, lint, documentation, and type packages stay
# in the builder stage.
RUN pnpm --filter=local-reverse-geocoder --prod deploy --legacy --ignore-scripts /usr/src/app/deploy

RUN test -e /usr/src/app/deploy/node_modules/express/package.json && \
    test -e /usr/src/app/deploy/node_modules/cors/package.json && \
    test ! -e /usr/src/app/deploy/node_modules/typescript/package.json && \
    test ! -e /usr/src/app/deploy/node_modules/typescript-eslint/package.json && \
    test ! -e /usr/src/app/deploy/node_modules/@types

# Image layer for running the application
## runtime : tag: "artifactory.devhub-cloud.cisco.com/sto-ccc-docker-local/hardened_alpine:3.24-fips-2026.12.02" ##
# Catalog rebuild tag dated 2026-12-02 (linux/amd64 and linux/arm64/v8).
FROM artifactory.devhub-cloud.cisco.com/sto-ccc-docker-local/hardened_alpine:3.24-fips-2026.12.02@sha256:f8a057bdb1b92907adf8b70b6e8441b94a8514fdf601a43c1466148af001acb4 AS runner

WORKDIR /usr/src/app

RUN addgroup -S node && \
  adduser -S node -G node && \
  chown -R node:node /usr/src/app

COPY --from=build --chown=node:node /usr/src/app/deploy/node_modules ./node_modules
COPY --from=build --chown=node:node /usr/src/app/geonames_dump/prebaked.v8 ./geonames_dump/prebaked.v8
COPY --from=build --chown=node:node /usr/src/app/deploy/package.json ./package.json
COPY --from=build --chown=node:node /usr/src/app/deploy/dist/app.js ./dist/app.js
COPY --from=build --chown=node:node /usr/src/app/deploy/dist/index.js ./dist/index.js

# Require the Brotli fix without replacing the hardened OS or shared-library Node.
COPY scripts/verify-brotli-runtime.sh /usr/local/bin/verify-brotli-runtime.sh

RUN apk update && \
  apk add --no-cache --repository=https://dl-cdn.alpinelinux.org/alpine/v3.24/main 'nodejs~24' 'brotli-libs>=1.2.1-r0' && \
  apk add --no-cache dumb-init && \
  apk add --no-cache openssl --repository=https://dl-cdn.alpinelinux.org/alpine/latest-stable/main && \
  apk upgrade && \
  sh /usr/local/bin/verify-brotli-runtime.sh && \
  echo "Node.js: $(node --version)" && \
  echo "OpenSSL: $(openssl version)" && \
  rm -rf /var/cache/apk/*

# run as non-root user
USER node
EXPOSE 3000
ENTRYPOINT ["node", "--max-old-space-size=4096"]
CMD ["dist/app.js"]
