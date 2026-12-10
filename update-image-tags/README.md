# Silta Update Image Tags

Updates image tags in ArgoCD values files after a successful image build. Queries the container registry for the latest tag matching the current branch, updates the Helm values YAML, and pushes the commit.

This action replaces ArgoCD Image Updater by moving tag updates into CI, giving immediate feedback and consistent behavior across all branch types.

## How it works

1. **Maps branch to overlay directory** using the ArgoCD ApplicationSet convention:
   - `main` / `master` → `k8s/staging/`
   - `develop` → `k8s/develop/`
   - `feature/*` / `hotfix/*` / `epic/*` → `k8s/feature/`
   - `production` → `k8s/production/`, only with `production: true` (otherwise skipped, so production tags stay manual)
2. **Queries the Harbor v2 API** for each image, filtering tags by branch prefix (`<branch>-YYYYMMDDTHHMMSS-<sha>`)
3. **Updates the values file** with the latest tag using `yq`
4. **Commits** the change through the GitHub GraphQL API (`createCommitOnBranch`) if any tags changed. GitHub attributes the commit to the owner of `token` and signs it, so no git identity is configured

The commit message includes `[skip ci]` to prevent re-triggering workflows. Additionally, workflows should use `paths-ignore: ["k8s/**"]` on push triggers to avoid loops.

A repository can instead keep CI's commits off its working branches: see [Publishing to an `argocd` branch](#publishing-to-an-argocd-branch).

## Inputs

| Input | Description | Required | Default |
| :--- | :--- | :--- | :--- |
| `image-names` | Space-separated image names (e.g., `"php nginx shell"`). Use `name=path` for custom yq paths (e.g., `"node=services.node.image"`) | Yes | |
| `registry` | Harbor registry hostname without `https://` (e.g., `registry.example.com`) | Yes | |
| `registry-username` | Harbor registry username | Yes | |
| `registry-password` | Harbor registry password | Yes | |
| `repository` | Harbor project name (defaults to repo name) | No | |
| `values-file` | Values file path relative to overlay dir | No | `values/drupal.yaml` |
| `token` | GitHub token for checkout and commit. Pass a GitHub App token to bypass branch protection (see the [root README](../README.md#secrets-and-variables)) | No | `github.token` |
| `production` | `"true"` to also update `k8s/production/` on the `production` branch, so merging to `production` releases it. The tag commit needs a `token` that can bypass the branch's protection | No | `"false"` |

## Outputs

| Output | Description |
| :--- | :--- |
| `updated` | `"true"` if any tags were updated |
| `commit-sha` | SHA of the update commit (empty if no changes) |

## Usage

### Drupal project

```yaml
update-tags:
  name: Update Image Tags
  runs-on: ubuntu-latest
  needs: build-images
  permissions:
    contents: write
  steps:
    - uses: wunderio/argocd-actions/update-image-tags@v2
      with:
        image-names: "php nginx shell"
        registry: ${{ vars.REGISTRY_HOST }}
        registry-username: ${{ secrets.REGISTRY_USERNAME }}
        registry-password: ${{ secrets.REGISTRY_PASSWORD }}
```

### Frontend project

```yaml
update-tags:
  name: Update Image Tags
  runs-on: ubuntu-latest
  needs: build-image
  permissions:
    contents: write
  steps:
    - uses: wunderio/argocd-actions/update-image-tags@v2
      with:
        image-names: "node=services.node.image"
        values-file: values/frontend.yaml
        registry: ${{ vars.REGISTRY_HOST }}
        registry-username: ${{ secrets.REGISTRY_USERNAME }}
        registry-password: ${{ secrets.REGISTRY_PASSWORD }}
```

### Simple project

```yaml
update-tags:
  name: Update Image Tags
  runs-on: ubuntu-latest
  needs: build-image
  permissions:
    contents: write
  steps:
    - uses: wunderio/argocd-actions/update-image-tags@v2
      with:
        image-names: nginx
        values-file: values/simple.yaml
        registry: ${{ vars.REGISTRY_HOST }}
        registry-username: ${{ secrets.REGISTRY_USERNAME }}
        registry-password: ${{ secrets.REGISTRY_PASSWORD }}
```

### Releasing by merging to production

With `production: true`, a push to `production` builds `production-<timestamp>-<sha>` images and commits their tags to `k8s/production/`, so ArgoCD deploys the merge. Run the tag job on `production` as well as `main`:

```yaml
update-tags:
  if: github.ref_name == 'main' || github.ref_name == 'production'
  # ...
  steps:
    - uses: wunderio/argocd-actions/update-image-tags@v2
      with:
        image-names: "node=services.node.image"
        values-file: values/frontend.yaml
        production: true
        registry: ${{ vars.REGISTRY_HOST }}
        registry-username: ${{ secrets.REGISTRY_USERNAME }}
        registry-password: ${{ secrets.REGISTRY_PASSWORD }}
        token: ${{ steps.app-token.outputs.token }}
```

Turn it on in the same change that should start production: from then on, every push to `production` deploys.

## Publishing to an `argocd` branch

By default the action commits the new tags to the branch it built. Those commits fill the branch's history, and every local checkout is behind after each build. With `argocdBranch: true` the action commits nothing to the working branch. It copies the overlay's values files, with the image tags set, to a branch nobody works on, `argocd`, in the same repository, and Argo CD reads the values from there.

People keep editing `k8s/` on their working branch. The `argocd` branch is written by CI.

### Turning it on

Per overlay, in `k8s/<overlay>/apps.yaml` on that overlay's branch:

```yaml
argocdBranch: true
```

The action reads this switch itself; there is no input for it. The Argo CD side has to read the app's values from the `argocd` branch as well, at `<directory>/<valuesFile>`.

### What is written

`argocd` is an orphan branch, created on the first run. One directory per environment:

| Branch | Directory |
| :--- | :--- |
| `main` / `master` | `staging/` |
| `develop` | `develop/` |
| `production` | `production/` |
| `feature/*` / `hotfix/*` / `epic/*` | `branches/<slug>/` |

`<slug>` is the branch name in lower case with every character outside `a-z 0-9 . _ -` replaced by `-`, followed by `-` and the first 8 hex digits of the SHA-256 of the exact branch name (`feature/Login-Form` → `feature-login-form-28bb00e7`). The hash gives every branch a directory of its own, also branches whose names differ only in case or in special characters. To find a branch's directory: `printf '%s' 'feature/Login-Form' | sha256sum | cut -c1-8`.

A directory holds the `valuesFile` of every app listed in the overlay's `apps.yaml`, at the same relative path (`staging/values/frontend.yaml`), and a state file, `.argocd-branch.yaml`. Nothing else is copied: not `apps.yaml`, not `secrets/`. The file of an app removed from `apps.yaml` is deleted, and a `branches/<slug>/` directory is deleted once its branch is gone.

The state file records the source branch and commit of the copy and, per values file, which paths hold tags set by CI:

```yaml
sourceBranch: main
sourceCommit: 0123456789abcdef0123456789abcdef01234567
tagPaths:
  values/frontend.yaml:
    - services.node.image.tag
```

### Which tag is written

For each image in `image-names`:

1. If the registry's newest tag for the branch was built from this run's commit (it ends in the commit's short SHA), that tag.
2. Otherwise the tag of the previous copy on `argocd`.
3. On the very first run, the tag the values file has on the working branch. When there is none either, the run fails: a copy without a tag would deploy the chart's default image.

So a push that builds nothing (a change under `k8s/` only) updates the values and leaves the tags alone. Values and the image built from the same push are published in one commit.

For `production`, tags follow rule 1 only with `production: true`. Without it the values are still copied, and the tags are whatever a person last set on `argocd`.

The paths listed in the state file keep their value from the previous copy when the file is copied again. Everything else in a copy comes from the working branch on each run, so a hand edit on `argocd` outside the tags is overwritten: change `k8s/` instead.

### Rolling back, pinning, promoting

By pull request against `argocd`:

- **Roll back or pin:** edit the tag in `<directory>/<valuesFile>`, or revert CI's commit. The tag stays until the next build of that branch.
- **Promote to production** (without `production: true`): copy the tested tags into `production/<valuesFile>`.

### Workflow requirements

They differ from the default mode's:

- The workflow must **also run on pushes that touch only `k8s/`**, or values changes never reach `argocd`. Drop `paths-ignore: ["k8s/**"]`: the action no longer commits to the branch, so there is no loop to prevent.
- Put a `concurrency` group per branch, with `cancel-in-progress: false`, on the job that runs this action, so runs of one branch publish in order. The action also refuses to overwrite a copy made from a newer commit. When it cannot find out which commit is newer (the GitHub API failed), the run fails and publishes nothing; run it again.
- `token` must be allowed to create and push to `argocd`. Protect that branch, because it decides what is deployed, and pass a GitHub App token that is on the rule's bypass list; see the [root README](../README.md#secrets-and-variables). With an App token the job needs no `contents: write` permission of its own.
- `gh`, `git`, `yq` and `jq` must be available (pre-installed on `ubuntu-latest`).

```yaml
on:
  push:
    branches: [main, develop, production, "feature/**", "hotfix/**", "epic/**"]

jobs:
  build-image:
    # ... build-push-image as before, on every push

  update-tags:
    name: Publish to argocd
    runs-on: ubuntu-latest
    needs: build-image
    concurrency:
      group: argocd-${{ github.ref }}
      cancel-in-progress: false
    steps:
      - uses: actions/create-github-app-token@v2
        id: app-token
        with:
          app-id: ${{ secrets.ARGOCD_APP_ID }}
          private-key: ${{ secrets.ARGOCD_APP_PRIVATE_KEY }}
      - uses: wunderio/argocd-actions/update-image-tags@v2
        with:
          image-names: "node=services.node.image"
          values-file: values/frontend.yaml
          registry: ${{ vars.REGISTRY_HOST }}
          registry-username: ${{ secrets.REGISTRY_USERNAME }}
          registry-password: ${{ secrets.REGISTRY_PASSWORD }}
          token: ${{ steps.app-token.outputs.token }}
```

A repository with several values files calls the action once per file; each call copies every app's file and sets the tags of its own.

The example builds on every push, also one that changes only `k8s/`. That is the safe default: the copy then always gets an image built from the commit it was copied from. Skipping the build for `k8s/`-only pushes saves time, but comparing against the push's previous commit (`github.event.before`) is not enough. When several pushes arrive close together GitHub cancels the waiting runs of a concurrency group, and a later `k8s/`-only push would then publish without the code of the cancelled run ever being built. A skip rule has to compare against the commit the directory was last copied from, `sourceCommit` in the state file on `argocd`.

### Limits

- `argocdBranch` must be the boolean `true` or `false`. A quoted `"true"`, `yes` or `1` stops the run.
- A `valuesFile` must be a plain relative path inside its overlay (letters, digits, `.`, `_`, `-`, `/`), a regular file, and not `.argocd-branch.yaml`. Symbolic links are refused, also for `k8s/` and the overlay directory.
- The paths in `image-names` must be keys of letters, digits, `_` and `-` joined by dots. The tag must be settable there: the run fails when a key on the way holds a plain value.
- The action cannot protect `production/` on `argocd` from other branches: every branch's workflow gets the same token. What protects it is who may change workflows and push branches, as for a `production` branch today.
- If GitHub Actions is down, nothing is published and nothing new deploys.

## Requirements

For the default mode:


- The workflow **must** use `paths-ignore: ["k8s/**"]` on push triggers to prevent infinite loops
- The job **must** have `permissions: contents: write` to push commits
- `yq` and `jq` must be available (pre-installed on `ubuntu-latest`)
