# Contributing

Thanks for helping improve the Appcues agent SDK. Here are a few guidelines.

## Before you start

Open an issue before a large change or anything that changes the public API, so we can agree on the approach first. This SDK has sibling SDKs in [JavaScript](https://github.com/appcues/appcues-agent-sdk-js) and [Python](https://github.com/appcues/appcues-agent-sdk-python) that send exactly the same requests. A behavior change usually has to land in all three, so the maintainers coordinate those.

Keep pull requests small: one feature or fix each.

## Getting started

```bash
git clone https://github.com/appcues/appcues-agent-sdk-elixir.git
cd appcues-agent-sdk-elixir
mix deps.get
```

## Before you open a pull request

```bash
mix format --check-formatted
mix test
mix credo
mix dialyzer
```

CircleCI runs the same: the tests on OTP 26, 27 and 28, credo and dialyzer on 28.

- Add tests for new behavior. A bug fix should come with a test that fails without it.
- Update the README when the public API or behavior changes.
- Add a line under **Unreleased** in `CHANGELOG.md`.
- Write commit messages in the imperative mood ("Add retry for activity posts").

Never rename an event or attribute the SDK sends without calling it out: Appcues analytics reads them.

## Review

A maintainer must approve each pull request, and all checks must pass. Changes to what the SDK sends get the closest review.

## Releasing (maintainers)

Releases are published from a maintainer's machine, logged in to hex.pm (`mix hex.user auth`, with publish rights on `appcues_agent`) and to GitHub (`gh auth login`). On a clean, up-to-date `main`, with the changes under **Unreleased** in `CHANGELOG.md`:

```sh
scripts/release.sh 0.2.0 --dry-run   # the checks and the tests, no changes
scripts/release.sh 0.2.0
```

The script checks both logins, the branch and the version, runs the tests, asks to confirm, sets the version in `mix.exs` and the `CHANGELOG.md` heading, commits, and runs `mix hex.publish`, which publishes the package and its HexDocs; only then does it push and create the GitHub release with the commits since the last one. If the publish fails, nothing is pushed. The package is public on hex.pm.
