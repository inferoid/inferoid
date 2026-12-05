# Releasing

Two long-lived branches:

- `staging`: every feature PR targets it. CI must be green before merging.
- `main`: what users get. Only `staging` is merged into it, after it has been tested on a real Mac.

## Test a staging build

```
git fetch && git checkout staging && git pull
cd apps/notes && ./build-app.sh && open build/Inferoid.app
```

## Release

1. Open a PR `staging` → `main`, wait for CI, merge.
2. `APP_VERSION` in `src/inferoid/notes.py` must equal the app version in `apps/notes/Info.plist` (a test checks it), so `inferoid add notes` installs this release.
3. Tag the release on `main`: `git tag notes-vX.Y.Z && git push origin notes-vX.Y.Z`.
   CI builds, signs and notarizes `Inferoid.zip`, publishes it with its SHA-256 as a GitHub release, and
   `inferoid add notes` and the app's updater install it.
