<!-- agent-rules:synced from agent-rules@6.0.0 (9f3f0d7) sha256:b2a747b4b61b. Edit agent-rules/docs/rules/make-files.md, then run `make rules`; local edits here are not kept. -->
# Make Files

make should be used for forgettable tasks that are common development and production workflows.
Every project should have a make file. The make file should provide all initial provisioning and installing dependencies in make setup.

Some examples are:

- make setup - Setup the environment. Install dependencies. Require everything needed to run up.
- make up - Non destructive setup. If running, `make down`. Build and run in development. Keep running attached. Delete previous build if it exists. No need to delete anything if previous build is removed automatically.
- make dev - Run `make dev` and open it.
- make build - Build for development once.
- make running - Check to see if its running.
- make test - Run every test suite.
- make clean - Clean existing builds and artifacts.
- make down - kill app. Stop any containers or background processes it started.
- make help - help for all make commands, grouped by category.
- make all - alias for `make help`
- make deploy - If theres a deployment script that isnt in CI, deploy the app directly.
- make release - Run the checks, bump the version in the version file and commit it to main (`PART=patch|minor`), push main, then fast-forward the `release` branch to main and push it; CI deploys and tags (see [versioning.md](versioning.md) and [release-model.md](release-model.md)). Only for projects that version their releases.
