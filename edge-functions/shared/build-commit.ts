/**
 * The commit this server was built from, for /health, or null when unknown.
 *
 * BUILD_COMMIT is baked into the image by the Dockerfile and wins. SOURCE_COMMIT
 * is what Coolify puts in the container's environment on every deployment, also
 * when it built the image without passing the commit ("unknown" if it has none).
 */
export function buildCommit(getEnv: (name: string) => string | undefined): string | null {
  for (const name of ["BUILD_COMMIT", "SOURCE_COMMIT"]) {
    const value = getEnv(name)?.trim();
    if (value && /^[0-9a-f]{40}$/.test(value)) return value;
  }
  return null;
}
