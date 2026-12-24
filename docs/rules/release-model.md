<!-- agent-rules:synced from agent-rules@6.0.0 (9f3f0d7) sha256:0bac7733deb8. Edit agent-rules/docs/rules/release-model.md, then run `make rules`; local edits here are not kept. -->
## Release Model

Every repo picks one release model in `docs/project/settings.md` (see [project-settings.md](project-settings.md)): how changes reach main, when CI runs, and how a release is cut and deployed. If the setting is missing, or agent-rules has just been added to the repo, ask the user which model they prefer and record it, using `trunk` until they answer. Otherwise change the setting only when the user asks.

| | 1. `trunk` (default) | 2. `pull-requests` | 3. `continuous` |
| --- | --- | --- | --- |
| Where work lands | Commits go straight to main | Feature branches, merged through pull requests | Commits go straight to main |
| CI runs on | The `release` branch only | Pull requests that are ready for review, and the `release` branch | Every push to main |
| CI on main pushes | No | No | Yes: test, build and deploy |
| Release | After each change, ask the user to release; releasing bumps the version on main and fast-forwards `release` to main, and that one run tests, deploys and tags | Once CI passes, ask the user to release; releasing merges the branch, then the same `release` step | None: every commit on main ships |

### Pros and cons

| Model | Pros | Cons |
| --- | --- | --- |
| `trunk` | Fewest Actions runs: one per release, however many commits it holds. No branches or pull requests to manage. Works from any session that can push a branch, cloud sessions included, because CI makes the tag. | Main is checked only by local `make test`, so a broken commit is caught late, at release. No review step. |
| `pull-requests` | Every change is reviewed and tested before it reaches main. | A run on every push to a ready pull request, plus one per release: the most Actions minutes. Slower: branches, reviews and merges for each change. |
| `continuous` | Simplest: no releases, versions or release step. Every fix is live in minutes. | A run and a deploy on every push to main: many runs, and a broken commit reaches users. Unfinished work needs feature flags. |

`trunk` and `pull-requests` version releases with semver (`vX.Y.Z` tags; see [versioning.md](versioning.md)), and only the flow around a release differs; `continuous` has no releases (see below). All three share the rules in [conventions.md](conventions.md) (rebase merges, deleting merged branches, when to commit), [versioning.md](versioning.md) (the version lives in one file, never only in git tags; which part to bump; only `make release` bumps it), and [deployment.md](deployment.md) (deploy only a commit whose checks passed). Backlog tasks keep the branch workflow in [backlog-mode.md](backlog-mode.md) in every model. With [prototyping mode](prototyping-mode.md) on, ordinary changes go straight to main in every model, and native apps keep the CI rules in [native.md](native.md) (CI on release tags only, tests only), which take precedence over the CI triggers below.

### The `release` branch

`trunk` and `pull-requests` deploy the same way: by moving one long-lived branch named `release`, never by pushing a tag. Agents in cloud sessions can push branches but not tags or GitHub Releases, so a release that needs a pushed tag can't be cut from them; a branch can.

- `release` only ever points at a commit of main. It is moved by fast-forwarding it to main (`git push origin main:release`), never committed to, merged into, rebased or force-pushed. Create it from main the first time.
- Pushing `release` runs one workflow that does the whole release, in order: lint, type check, tests and build; the Docker image or other artifact, tagged with the version and the commit SHA; the deploy; a check of the deployed app; then the `vX.Y.Z` git tag on that commit and a GitHub Release with short notes, both made with the workflow's own `GITHUB_TOKEN` (`contents: write`). A failure at any step stops the steps after it, so nothing is tagged that didn't deploy.
- The workflow reads the version from the project's version file (see [versioning.md](versioning.md)). If that version's tag already exists, it stops before deploying: bump the version first.
- Serialize release runs (`concurrency` with `cancel-in-progress: false`) so a second push waits for a running deploy.
- A `workflow_dispatch` trigger can stay, to test a branch by hand; a manual run deploys only when it runs on `release`.
- **Rollback:** redeploy the previous release's image or tag through the deploy tooling. Don't move `release` backwards.

### 1. Trunk-based with a release branch (`trunk`)

- **No feature branches, no pull requests.** Each commit goes to main. Run the checks locally (`make test`: lint, type check, tests, build) before every push, and never push a commit whose checks fail, since main has no CI to catch it.
- **Main doesn't run CI.** Workflows don't trigger on pushes to main or on pull requests, which keeps Actions runs to one per release. They trigger on the `release` branch (and by hand):

  ```yaml
  on:
    push:
      branches: [release]
    workflow_dispatch: {}
  ```

- **Ask to release after a change.** Once a change is committed and pushed to main, ask the user whether to release it. Don't release without their yes; if they say no, the change waits on main and goes out with the next release, together with everything else since the last one.
- **Cutting a release.** When the user says to release:
  1. Run `make release` (or the project's release command) on up-to-date main: it runs the checks, bumps the version in the version file and commits it to main (skipping the bump when that version was never released), pushes main, then fast-forwards `release` to main and pushes it.
  2. The `release` run tests, builds, deploys, tags `vX.Y.Z` and creates the GitHub Release (see [The `release` branch](#the-release-branch)).
  3. Wait for the run to finish and verify the deploy (see [deployment.md](deployment.md)). If it fails, or production shows a problem, fix it on main and release again as a patch.

### 2. Pull requests for features (`pull-requests`)

- **Feature branches.** Each feature or fix gets its own branch from up-to-date `origin/main`, pushed and opened as a pull request.
- **CI runs only when a pull request is ready.** Open work-in-progress as a **draft** pull request; drafts don't run CI. Marking it "Ready for review" runs CI, and every later push to a ready pull request runs it again. Converting it back to draft stops new runs. Don't trigger on pushes to feature branches or on pushes to main:

  ```yaml
  on:
    pull_request:
      types: [opened, synchronize, reopened, ready_for_review]
    push:
      branches: [release]

  jobs:
    test:
      if: github.event_name == 'push' || github.event.pull_request.draft == false
  ```

  `ready_for_review` isn't one of the default `pull_request` types, so list it. GitHub won't merge a draft pull request, so a skipped draft run never lets unchecked code in.
- **Ask to release once CI passes.** When the pull request is ready and CI passes, ask the user to release it. Releasing is what merges the branch: don't merge before the user says to release.
- **Releasing merges, then moves `release`.** When the user says to release: rebase the branch onto the latest `origin/main`, let CI pass, rebase merge it and delete the branch (see [conventions.md](conventions.md)), then run `make release` (or the project's release command) on up-to-date main: it bumps the version on main and fast-forwards `release` to main, whose run tests, deploys and tags that exact commit (see [The `release` branch](#the-release-branch)). Wait for the deploy to finish and verify it. If it fails, or production shows a problem, fix it in a new pull request and release again as a patch.

### 3. Continuous deployment (`continuous`)

The noisy option: every commit to main is tested, built and deployed, and nobody maintains releases.

- **No feature branches, no pull requests.** Each commit goes to main. Run the tests locally (`make test`) before every push.
- **Every push to main deploys.** Workflows trigger on pushes to main; the deploy job depends on the test and build jobs and deploys that exact commit:

  ```yaml
  on:
    push:
      branches: [main]
  ```

- **Pushing main is a production deploy.** So push main only when the user asks (or with [prototyping mode](prototyping-mode.md) on, which authorizes it), and after each push wait for the deploy to finish and verify it (see [deployment.md](deployment.md)). If it fails, or production shows a problem, fix it with a new commit on main, which deploys again.
- **No releases.** No release branches, no `v*` tags and no `make release`. A deploy is identified by its commit SHA (tag images and artifacts with it). A version is optional; if the project keeps one, it still lives in exactly one place (see [versioning.md](versioning.md)), and agents leave it alone unless the user asks to bump it.
- **Feature flags for unfinished work.** Since every commit ships, work that isn't ready for users can go out hidden behind a feature flag (trunk-based with feature flags). Use the project's existing flag mechanism; adding a flag service is new infrastructure, so ask first. Remove a flag and its dead branch once the feature is fully on.
- **Serialized deploys.** Pushes arrive faster than deploys finish, so serialize them (see [deployment.md](deployment.md)): a newer push waits for the running deploy rather than interrupting it.

### Models we don't offer

Other common models, and why they aren't options here. Don't set a repo up with one of them; if the user asks for one, point out the closest model above.

- **GitHub Flow** (short-lived feature branches and pull requests, and main deploys on every merge): it's `pull-requests` and `continuous` combined. Use `pull-requests` when work needs review, or `continuous` when it doesn't.
- **Git Flow** (long-lived `develop` and `main` branches, plus feature, release and hotfix branches): built for boxed software with several versions in support. The extra long-lived branches add merges and drift without helping apps that ship one version.
- **Environment branches / GitLab Flow** (merging into `staging` or `production` deploys there): an environment isn't a line of development, it's a point in time: whatever is deployed there. That's a tag, not a branch. Deploy a tag (or commit) to each environment and promote the same tested tag from one to the next; never keep a branch per environment. The one `release` branch isn't an environment branch: nothing is ever committed or merged to it, it only fast-forwards to a commit of main, and each release it deploys gets its own tag.

### Applying a model to a repo

When a repo's workflows don't match its release model (including a repo that has just adopted the `trunk` default), list the differences and ask before changing the CI triggers. Once agreed, update the workflows and the project's deployment doc together.
