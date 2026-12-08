# renovate

[Renovate](https://docs.renovatebot.com/) keeps dependencies current in the Equal-Vote repos the GitHub App is installed on. It runs from the [official chart](https://github.com/renovatebot/helm-charts) as a CronJob. Every hour on weekdays, at 33 minutes past in UTC, a Job starts one pod, which works through each repo and exits.

Its config comes from `apps/hacky-renovate-cronjobs/config.json5` in the worclustershire deploy repo, and lives here inline in `values.yaml` (`renovate.config`). Every installed repo gets the same settings, with no onboarding PR and no `renovate.json` needed. A repo that adds its own `renovate.json` overrides them.

- Patch updates, and minor updates from versions 1.0 and up, open on their own. Renovate puts all of a repo's in one PR and merges it once every status check passes.
- In a repo with no CI, Renovate's own 7-day wait check counts as passing (`internalChecksAsSuccess`), so those PRs merge unchecked. **This argocd repo has no CI, and ArgoCD deploys whatever reaches `main`.**
- Every other update waits on the repo's Dependency Dashboard issue until someone ticks its box. Renovate assigns the PR to the code owners from `CODEOWNERS`.
- Every update waits until its release is 7 days old. Security fixes skip both the wait and the dashboard.

## Setup

Renovate runs as its own GitHub App, owned by the Equal-Vote organization and installable only there. Create it from the repo root:

```shell
./utils/create_renovate_github_app.sh
```

The script opens a pre-filled "new app" page (click **Create GitHub App**) and then the install page (pick the repos and click **Install**). Creating an organization's app takes an owner of the organization or one of its GitHub App managers. The app is named `equal-vote-renovate` unless you pass `--name`. It has no webhook and these permissions, from [Renovate's GitHub docs](https://docs.renovatebot.com/modules/platform/github/#running-as-a-github-app):

| Permission                | Access         |
| ------------------------- | -------------- |
| Checks                    | Read and write |
| Commit statuses           | Read and write |
| Contents                  | Read and write |
| Issues                    | Read and write |
| Pull requests             | Read and write |
| Workflows                 | Read and write |
| Administration            | Read           |
| Dependabot alerts         | Read           |
| Metadata                  | Read           |
| Members (organization)    | Read           |

The script writes:

- the private key, SOPS-encrypted with the Key Vault key, to `secrets/renovate-secrets.enc.yaml`, and adds that file to `secrets/secret-generator.yaml`
- the App ID to `GITHUB_APP_ID` in `values.yaml`

It checks that SOPS can encrypt before it creates anything, because GitHub shows the private key only once. Renovate finds the installation by the org's login (`GITHUB_ACCOUNT`), so there's no installation ID to record. The installation's repo list is the only list to maintain.

Until the script has run, `GITHUB_APP_ID` is the placeholder `000000` and the Secret doesn't exist, so every run fails at its init container.

To start a run without waiting for the schedule:

```shell
kubectl -n renovate create job --from=cronjob/renovate "renovate-manual-$(date +%s)"
```

## Authentication

The `github-app-token` init container signs a JWT with the app's private key and mints a one-hour installation token. It passes the token to Renovate through an in-memory volume. The Renovate container runs package-manager commands from the repos it updates, so it never sees the key. `activeDeadlineSeconds` stops a run after 55 minutes, before the token expires.

## Monitoring

A failed run fires `KubeJobFailed` from kube-prometheus-stack. It keeps firing until the failed Job is deleted:

```shell
kubectl -n renovate logs job/<job-name> -c github-app-token   # or the renovate container
kubectl -n renovate delete job <job-name>
```

## Upgrading

Bump `revision` in `config.json`. Then set the init container's image in `values.yaml` to the new chart's `appVersion`, so both containers run the same Renovate release.
