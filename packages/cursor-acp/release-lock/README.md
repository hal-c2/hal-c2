# The sidecar's release lock

`mix release` stages the Cursor sidecar's SDK by copying this directory's
`package.json` and `package-lock.json` into the release and running
`npm ci --omit=dev --ignore-scripts` there, so a release never resolves
`@cursor/sdk`'s transitive dependencies at build time. No package in the
locked tree has an install script (the platform packages are prebuilt
binaries picked by `os`/`cpu`), so `--ignore-scripts` is safe.

`dependencies` here must match `packages/cursor-acp/package.json` exactly;
the release build fails when they drift. After bumping `@cursor/sdk`,
regenerate the lock in this directory and review the diff:

```sh
cd packages/cursor-acp/release-lock
npm install --package-lock-only --ignore-scripts --no-audit --no-fund
```
