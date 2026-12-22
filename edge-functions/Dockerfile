# The one place the Deno version is written: edge-functions-check.yml reads it
# from this line, so CI checks with the version that runs. How to move it, and
# why Debian rather than Alpine: docs/runbooks/edge-functions-image.md
FROM denoland/deno:2.9.9@sha256:e67caa938875cd44bfa65eb1eca61b5a3f8468da63180d0bdbec293523af3458

# Security fixes Debian has published since the base image was built. The deploy
# workflow builds without a layer cache, otherwise this would replay an old result.
RUN apt-get update \
  && apt-get upgrade -y --no-install-recommends \
  && rm -rf /var/lib/apt/lists/*

# Run as non-root user
USER deno

WORKDIR /app

# Copy shared utilities and function code
COPY --chown=deno:deno shared/ ./shared/
COPY --chown=deno:deno functions/ ./functions/
COPY --chown=deno:deno server.ts ./server.ts
COPY --chown=deno:deno deno.json ./deno.json

# Cache dependencies
RUN deno cache server.ts

# Type check at build time as well as in CI (US-EDGE002). `deno run` in the CMD
# below strips types without checking them, so without this a type error that
# slipped past review — like the ReferenceError on the escalation SMS path in
# US-EDGE001 — becomes a runtime failure in production instead of a failed
# build. Dependencies are already cached above, so this needs no network.
RUN deno check server.ts

# The commit this image was built from, reported by /health so a deploy can tell
# the new container from the old one. The name is Coolify's own build variable.
# Last, because it changes on every build.
ARG SOURCE_COMMIT=""
ENV BUILD_COMMIT=$SOURCE_COMMIT

EXPOSE 9000

# Health check (using Deno fetch since curl is not available in the Deno image)
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
  CMD deno eval "const r = await fetch('http://localhost:9000/health'); const d = await r.json(); if (d.status !== 'ok') Deno.exit(1);" || exit 1

CMD ["deno", "run", "--allow-net", "--allow-env", "--allow-read=/app", "server.ts"]
