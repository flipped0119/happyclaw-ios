# Self-hosted Mac runner

The Apple workflows prefer a self-hosted Mac runner with the label `hc-apple-mini` and fall back
to the GitHub-hosted `xcode-27` runner. `.github/workflows/pick-runner.yml` makes the choice:

| Situation | Runner |
| --- | --- |
| Heartbeat ≤120 s old says online and idle, nothing queued or running on it, actor trusted | self-hosted |
| Heartbeat says offline or busy, or other jobs are queued or running on it | `xcode-27` |
| Heartbeat missing, unparsable or older than 120 s (Mac or heartbeat down) | `xcode-27` |
| Actor not trusted (fork pull requests, collaborators) | `xcode-27` |
| Repository variable `RUNNER_PREFERENCE=hosted` | `xcode-27` (kill switch) |
| Repository variable `RUNNER_PREFERENCE=self-hosted` | self-hosted without a heartbeat check (trusted actors only) |

The picker uses no secrets. The heartbeat (`heartbeat.sh`, a LaunchAgent on the Mac running
every 30 s) reads the runner status with the Mac user's own `gh` login and writes the repository
variable `HC_MINI_RUNNER` as `{"online":bool,"busy":bool,"ts":<unix seconds>}` when the value
changes or at least once a minute. It uses about 120 API reads and at most 60 variable writes
per hour. The heartbeat can lag by up to a minute, so two runs may both pick the Mac; the later
one then waits in the runner queue.

Trusted actors are `HC_MINI_TRUSTED_ACTORS` (repository variable, space or comma separated),
defaulting to the repository owner.

## Security boundary

Runner selection in the workflow is not a security control: a fork pull request can rewrite
`runs-on`. The runner itself refuses such jobs through `job-started.sh`, which only accepts
`push`, `workflow_dispatch`, `schedule`, and `pull_request` events whose head repository is this
repository, started by an actor listed in `HC_TRUSTED_ACTORS` (runner `.env`, default
`flipped0119`). Keep that hook installed.

Collaborators with write access are refused as well: job code runs as the Mac user, which also
holds the `gh` login the heartbeat uses, so anyone whose code runs there could read that login.
To open the Mac to more people, run the runner as a separate macOS user without the `gh` login
and keep the heartbeat under the main user.

## TestFlight on the self-hosted Mac

TestFlight uses the self-hosted runner only when the repository variable
`TESTFLIGHT_SELF_HOSTED` is `true`. Before enabling it, provision the reusable development
certificate (`ruby ci/provision_reusable_dev_cert.rb`) so `APPLE_DEV_CERT_P12_BASE64` and
`APPLE_DEV_CERT_PASSWORD` exist in the `ios-testflight` environment: without them Xcode would
create a new signing identity in the Mac user's default keychain, so the job refuses to run.
With them the certificate is imported into a temporary keychain that is only added to the
search list (never made the default) and deleted after the job.

## Installing the hooks

Install the hooks outside the runner and job directories, so job code cannot change them, and
point the runner at them:

```sh
HOOK_DIR=/Users/Shared/hc-apple-runner/hooks
RUNNER_DIR=~/actions-runner-happyclaw-apple
mkdir -p "$HOOK_DIR"
cp ci/self-hosted/job-started.sh ci/self-hosted/job-completed.sh "$HOOK_DIR/"
chmod 755 "$HOOK_DIR" "$HOOK_DIR"/*.sh
cat >> "$RUNNER_DIR/.env" <<ENV
ACTIONS_RUNNER_HOOK_JOB_STARTED=$HOOK_DIR/job-started.sh
ACTIONS_RUNNER_HOOK_JOB_COMPLETED=$HOOK_DIR/job-completed.sh
HC_TRUSTED_ACTORS=flipped0119
ENV
(cd "$RUNNER_DIR" && ./svc.sh stop && ./svc.sh start)
```

Jobs fail early on the self-hosted runner if the job-started hook is not configured.

## Installing the heartbeat

Copy `heartbeat.sh` to `<runner>/heartbeat.sh` and load a LaunchAgent
(`com.flipped.hc-apple-runner-heartbeat`) that runs `/bin/bash <runner>/heartbeat.sh` with
`StartInterval` 30 and `RunAtLoad`. It needs `gh` logged in for the Mac user with access to this
repository; the log is `~/Library/Logs/hc-apple-runner-heartbeat.log`. `xcodegen`
and `jq` must be installed with Homebrew; jobs do not install packages on the Mac.

## What the jobs do on the self-hosted Mac

- Build caches live in `<runner>/DerivedData` (DerivedData, SourcePackages, SwiftPM scratch);
  the whole directory is cleared when free disk space drops below 15 GB. Release archives
  (TestFlight, macOS release) always build in a fresh DerivedData under the job temp directory.
- iOS tests use two persistent simulators reserved for CI, `ci-iphone` and `ci-ipad`
  (created on first use, kept booted). Before each test run only the app and its test runners
  are terminated and uninstalled; the CI simulators are never erased or shut down, and other
  simulators on the Mac are never touched.
- The project builds once per configuration (`build-for-testing`); iPhone and iPad tests then
  run concurrently with `test-without-building` from the same products.
- The job-completed hook deletes App Store Connect key files and temporary signing keychains
  left by an interrupted job.
- Job logs of this public repository are public. The job-started hook masks the Mac user's home
  directory, but GitHub still shows the runner name and the machine name in "Set up job".
