# ArgoCD Actions

Composite GitHub Actions for the [Silta](https://github.com/wunderio/silta) ArgoCD deployment path.

On this path, GitHub Actions only builds images. ArgoCD handles deployment. The actions here cover the CI half of that split: they build and push images to a [Harbor](https://goharbor.io/) registry and write the resulting tags into the project's `k8s/<overlay>/values/` files. ArgoCD picks up that commit and syncs the environment. Together they replace the CircleCI `silta/silta` orb and ArgoCD Image Updater.

The Silta project templates (`drupal-project`, `frontend-project`, `nextjs-project`, `simple-project`) consume these actions in `.github/workflows/build.yml`.

## Actions

| Action | Purpose |
| :--- | :--- |
| [`build-push-image`](build-push-image/README.md) | Build a Docker image and push it to Harbor with a Silta tag (`<branch>-<timestamp>-<sha>`). Creates the Harbor project on first push. |
| [`update-image-tags`](update-image-tags/README.md) | Look up the newest branch tag in Harbor, write it into `k8s/<overlay>/values/*.yaml`, and push the commit. With `argocdBranch: true` in the overlay's `apps.yaml`: publish the values files with the tags set to the repository's `argocd` branch instead, with no commit to the working branch. |

## Tests

```bash
bash tests/run.sh
```

Needs bash, git, jq and [mikefarah yq](https://github.com/mikefarah/yq) v4. The tests run the action's own scripts against a local git repository with the registry and the GitHub API stubbed.

## Versioning

Reference the actions by their major tag, e.g. `wunderio/argocd-actions/build-push-image@v2`.

To release a new version, tag the release and move the major tag to the same commit:

```bash
git tag v2.1.0 && git push origin v2.1.0
git tag -f v2 v2.1.0 && git push -f origin v2
```

Breaking input or behaviour changes need a new major tag.

## Secrets and variables

The actions don't read secrets or variables directly. Calling workflows pass them in as inputs, typically from GitHub organization or repository settings. The examples use these names:

| Name | Kind | Used for |
| :--- | :--- | :--- |
| `REGISTRY_HOST` | Variable | `registry` input of both actions: the bare Harbor hostname without `https://`, e.g. `registry.example.com`. Keep it a variable rather than a secret, or GitHub masks it in logs and outputs |
| `REGISTRY_USERNAME` | Secret | `registry-username` input of both actions: a Harbor robot account with push, pull and list permissions on the project, and permission to create projects if `build-push-image` should create them |
| `REGISTRY_PASSWORD` | Secret | `registry-password` input of both actions: the robot account's secret |
| `ARGOCD_APP_ID`, `ARGOCD_APP_PRIVATE_KEY` | Secrets | Optional. A GitHub App used to mint a token for the `token` input of `update-image-tags` |

The GitHub App token only matters when the tag-update commit has to get past branch protection, which the default `github.token` can't do. Add the app to the branch's bypass list, then:

```yaml
- uses: actions/create-github-app-token@v2
  id: app-token
  with:
    app-id: ${{ secrets.ARGOCD_APP_ID }}
    private-key: ${{ secrets.ARGOCD_APP_PRIVATE_KEY }}

- uses: wunderio/argocd-actions/update-image-tags@v2
  with:
    image-names: "php nginx shell"
    registry: ${{ vars.REGISTRY_HOST }}
    registry-username: ${{ secrets.REGISTRY_USERNAME }}
    registry-password: ${{ secrets.REGISTRY_PASSWORD }}
    token: ${{ steps.app-token.outputs.token }}
```

## License

[MIT](LICENSE)
