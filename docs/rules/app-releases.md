<!-- agent-rules:synced from agent-rules@6.0.0 (9f3f0d7) sha256:d98513eae306. Edit agent-rules/docs/rules/app-releases.md, then run `make rules`; local edits here are not kept. -->
# App Releases

How native apps are released and how people download them. Applies to the `mac` and `iOS` platforms. iOS, iPadOS and tvOS apps ship only through the App Store and TestFlight, so for them only the App Store section below applies; everything else is about macOS apps downloaded outside the App Store.

## One pipeline

Every macOS app releases the same way, whether its repo is public or private. Only the app name, the build command and the files to ship differ between repos.

1. **The user releases** with `make release` (`BUMP=patch|minor|major`, default patch). Never release without the user asking. It runs `make test`, works out the next version from the latest `v*` tag (see [versioning.md](versioning.md)), tags `vX.Y.Z`, pushes the tag and creates the GitHub Release for it with generated notes.
2. **Build, sign, notarize, package.** Stamp the version from the tag into the built app (never into the source), sign inside-out with the Developer ID certificate and hardened runtime, notarize and staple, and package `<App>-<version>.dmg` (plus a `.pkg` when the app installs plug-ins or other files outside `/Applications`). Without signing credentials the build is signed ad hoc, and the release says so.
3. **Attach to the GitHub Release** in the app's own repo, public or private. That release is the one record of every version.
4. **Make it downloadable** with the repo's distribution option below.
5. **Tell the website.** If a website lists the app's downloads, the last step triggers its rebuild or cache refresh, so the new version shows right away. Websites don't poll on a schedule.

Where steps 2 to 5 run follows [native.md](native.md):

- **Prototyping mode on:** `make release` does them on the user's Mac, after tagging, with the signing certificate from the login keychain. CI runs on the `v*` tag and only tests.
- **Prototyping mode off:** `.github/workflows/release.yml` does them on the tag push (`on: push: tags: ['v*']`, plus `release: published` and a `workflow_dispatch` with a tag input for rebuilding an old release), after running the tests. A test failure stops the release.

Either way the steps live in one script in the repo (for example `scripts/release.sh`) that both `make release` and the workflow call, so the two never drift. Private repos on GitHub Free pay for macOS runner minutes at 10x, which is one reason prototyping mode builds locally.

## Secrets

Release secrets (signing certificate and password, Apple ID and app-specific password, team ID, App Store Connect API key, website and storage tokens) live in one place the user keeps, outside every repo. When CI builds, a script pushes them from there to each repo's GitHub Actions secrets; the website's download token goes to the web host's environment the same way. Never commit them, print them or put them in a built app. A repo on a GitHub Free organization can't read organization secrets when it's private, so set them per repo.

## Distribution options

A public repo's release assets download for anyone. A private repo's don't: GitHub serves them only to signed-in people with access, so a private repo needs one of the other options to give the public a download. Pick one option per repo, record it in the repo's `docs/project/`, and keep the GitHub Release either way.

| Option | How it works | Use when | Costs |
| --- | --- | --- | --- |
| **1. Public repo** | The website links to the release asset (`/releases/latest/download/<file>` redirects to the newest) | The source can be public | Source is public. Nothing else to run; macOS CI minutes are free |
| **2. Object storage mirror (default for private repos)** | The release job also uploads the file and a `latest.json` (version, file, size, date) to object storage (S3, DigitalOcean Spaces) behind a CDN; the website reads `latest.json` and links to the file | The source is private | Storage credentials in every repo; every file is stored twice, at a small cost that grows with each version |
| 3. Website download proxy | The website's server holds a read-only GitHub token, looks up the latest release, and answers `/download/<app>` with a redirect to GitHub's short-lived signed URL for the asset | The user prefers no second copy and the website has a server | One read-only token on the web host; downloads depend on GitHub and the site server, and stop if the token expires |
| 4. Public releases-only repo | The release job copies each release to a public twin repo with no source | Rarely: only when the user wants GitHub's release page public but the source private | One extra repo per app and a token with write access to it |
| 5. Website hosts the file | The release job commits the file into the website's repo or uploads it to the web host | One app with its own small website that counts downloads itself | Binaries in git or on the web host; doesn't scale past a few apps |
| 6. Mac App Store | Upload through App Store Connect (see below) | The app meets App Store rules (sandbox and the rest) | Review; can run alongside one of the options above |

### The object storage mirror

- **Layout.** One folder per app, named for the repo in lowercase: `apps/<repo>/<App>-<version>.dmg` (or `.zip`) beside `apps/<repo>/latest.json`. Old versions stay, so `latest.json` can be rolled back by rewriting it.
- **`latest.json`.** `{"version", "file", "size", "date"}`, written last, after the file has uploaded, so the website never points at a missing file. Upload it with a short cache time (`Cache-Control: max-age=60`); the versioned files never change and can be cached for good.
- **Access.** Files and `latest.json` are public-read. The bucket itself isn't listable.
- **Credentials.** The release job gets the storage key, secret, bucket and region as repo secrets, from the one place the user keeps secrets; never in the repo or a log.
- **Website.** At build time the website reads each app's `latest.json` (the storage's public or CDN URL is a build setting) and shows the version, size and date with a link to the file. It rebuilds when the release job notifies it. When `latest.json` is missing, the page shows its "notify me" or "unavailable" state instead of a broken link.
- **Order.** Upload to storage first, then notify the website, so the rebuilt page always finds the new file.

### The website download proxy

Only when the user chooses it over the mirror. The server holds a read-only token (a GitHub App installation token, or a fine-grained token with Contents: read), looks up `/repos/{owner}/{repo}/releases/latest`, requests the asset with `Accept: application/octet-stream` without following redirects, and sends the visitor GitHub's 302 to the signed URL with `Cache-Control: no-store`. Routes are `/download/<app>` and `/download/<app>/<version>`, the lookup is cached for a few minutes, and request tests stub GitHub.

## Making a repo private

A repo that goes private stops serving its release assets to the public at once, so links straight to GitHub break. Before switching:

1. Make sure its builds are copied to object storage (or reach the public another way above), that the current version is already there, and that every page, other website and in-app update check links to the stable website URL, not to GitHub.
2. Switch the repo to private.
3. Download through every public link while signed out and confirm each returns the file.

## Mac App Store

Apps that ship through the Mac App Store use a separate `appstore.yml` workflow, run only when the user asks: archive with the App Store team, upload with an App Store Connect API key, and keep the listing (name, description, keywords, privacy answers, screenshots) as files in the repo so it's reviewed like code. The Developer ID release above can run alongside it.
