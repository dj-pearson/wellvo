# Daily OK: edge functions image and deploy

`.github/workflows/edge-functions-deploy.yml` builds `edge-functions/Dockerfile`,
scans it, pushes it to ghcr.io, asks Coolify to deploy it, then waits until
`/health` reports the commit it built.

## Where the commit in `/health` comes from

1. `BUILD_COMMIT`, baked into the image. The workflow always sets it.
2. Otherwise `SOURCE_COMMIT` from the container's environment. Coolify sets it on
   every deployment, so this covers a container Coolify built itself from
   `docker-compose.yml` (the setup in `coolify/README-DEPLOYMENT.md`).

Nothing needs switching on. Don't define `SOURCE_COMMIT` yourself, neither as a
variable in Coolify nor in `docker-compose.yml`: Coolify then stops filling it in
and `/health` reports `null`.

If Coolify builds the container itself, the image that was scanned is not the one
that runs, and a cached layer on the server can hold old Debian packages. Either
point the resource at the ghcr.io image, or turn on
**Advanced > Build > Build cache > Rebuild from scratch every time**.

## "/health never returned 200 from <commit>"

The last line of the step says what was answering.

| It says | Meaning |
| --- | --- |
| HTTP 200, commit is an older one | The old container is still serving. The Coolify build failed or is still running; read its deployment log. |
| HTTP 200, commit is a newer one | Coolify built the head of `main`, which moved on after this run started. The later deploy is live; run the workflow again to confirm. |
| HTTP 200, commit not reported | An image from before this check, or `SOURCE_COMMIT` is defined by hand (above). |
| HTTP 502, 503 or 000 | Nothing healthy is answering. Read the container log. |

It waits about 10 minutes. `HEALTH_ATTEMPTS` and `HEALTH_INTERVAL` change that.

## The vulnerability gate

Two Trivy scans run on the same image, and that image is the one pushed.

- **Gate**: any HIGH or CRITICAL finding that has a fixed version stops the push.
- **Report**: every HIGH and CRITICAL finding, including those with no fix, is
  printed in the log, counted in the run summary and kept for 30 days in the
  `trivy-scan-<run id>` artifact (`trivy-all.txt`). These do not stop the push.

When the gate fails, run the workflow again first: the build installs Debian's
current security updates every time, so a fix published since then is picked up.
If it still fails, the finding is in something `apt-get upgrade` does not
manage, usually Deno itself or an npm package. Move that version. Don't add an
ignore entry to get past it.

On 2026-12-22 the image had 50 HIGH findings with no fix from Debian, 0 CRITICAL
and 0 fixable. The same base without the update step had 9 fixable ones.

## Moving to a newer Deno

The version is written once, in the `FROM` line. CI reads it from there.

1. Pick a release from https://github.com/denoland/deno/releases
2. Get its digest from the registry:
   `docker buildx imagetools inspect denoland/deno:<version>` (the `Digest:` line).
3. Change the version and the digest together. The digest is what gets pulled;
   Docker does not check that it belongs to the version beside it.
4. With that Deno version, in `edge-functions/`: `deno check server.ts`,
   `deno lint` and `deno test`.

Stay on the Debian image. `denoland/deno:alpine-*` scans cleaner (3 findings
against 59 for 2.9.9), but it carries its own copy of glibc outside any package
manager, so Trivy cannot see problems in it. In 2.9.9 that copy comes from a
Debian release with a known, fixable glibc finding.
