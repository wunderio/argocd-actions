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

## Requirements

- The workflow **must** use `paths-ignore: ["k8s/**"]` on push triggers to prevent infinite loops
- The job **must** have `permissions: contents: write` to push commits
- `yq` and `jq` must be available (pre-installed on `ubuntu-latest`)
