# Silta Build & Push Image

This GitHub Action builds and pushes Docker images to the Harbor registry following Silta platform conventions. It handles image tagging, registry authentication, and automatic project creation in Harbor. New projects are created private, with vulnerability scanning and SBOM generation on push.

## Usage

You can use this action in two ways:

1.  **With Artifacts (Recommended for multi-stage builds):** Use this if a previous job builds assets (e.g., Composer install, NPM build) and uploads them as an artifact. The action downloads the artifact before building the Docker image.
2.  **With Checkout:** This works for simple projects where the Docker build context is just the repository content. You must run `actions/checkout` before this action.

## Inputs

| Input | Description | Required | Default |
| :--- | :--- | :--- | :--- |
| `image-name` | Image identifier (e.g., `php`, `nginx`, `node`). | Yes | |
| `dockerfile` | Path to the Dockerfile (e.g., `silta/php.Dockerfile`). | Yes | |
| `registry` | Harbor registry hostname without `https://` (e.g., `registry.example.com`). | Yes | |
| `registry-username` | Harbor registry username. | Yes | |
| `registry-password` | Password for the Harbor registry. | Yes | |
| `repository` | Name of the Harbor project or repository. It defaults to the repository name from `GITHUB_REPOSITORY`. | No | |
| `build-context` | Docker build context path. | No | `.` |
| `artifact-name` | Artifact name to download before building. If empty, assumes checkout already happened. | No | |

## Outputs

| Output | Description |
| :--- | :--- |
| `image-tag` | Full computed image tag (e.g., `main-20260519T120000-abc1234`). |
| `image-url` | Complete image URL (e.g., `registry.example.com/my-project/php:main-20260519T120000-abc1234`). |
| `branch` | Normalized branch name used in the tag. |

## Examples

### 1. Drupal Project (Matrix)
Builds multiple images (PHP, Nginx, Shell) using a matrix strategy and a shared codebase artifact.

```yaml
build-images:
  name: "Build: ${{ matrix.image.name }}"
  runs-on: ubuntu-latest
  needs: build-assets
  permissions:
    contents: read
  strategy:
    fail-fast: false
    matrix:
      image:
        - name: php
          dockerfile: silta/php.Dockerfile
        - name: nginx
          dockerfile: silta/nginx.Dockerfile
        - name: shell
          dockerfile: silta/shell.Dockerfile
  steps:
    - uses: wunderio/argocd-actions/build-push-image@v2
      with:
        image-name: ${{ matrix.image.name }}
        dockerfile: ${{ matrix.image.dockerfile }}
        artifact-name: built-codebase
        registry: ${{ vars.REGISTRY_HOST }}
        registry-username: ${{ secrets.REGISTRY_USERNAME }}
        registry-password: ${{ secrets.REGISTRY_PASSWORD }}
```

### 2. Frontend / Next.js Project
Builds a single Node.js image using an artifact from a previous build step.

```yaml
build-image:
  name: "Build: node"
  runs-on: ubuntu-latest
  needs: build-assets
  permissions:
    contents: read
  steps:
    - uses: wunderio/argocd-actions/build-push-image@v2
      with:
        image-name: node
        dockerfile: silta/node.Dockerfile
        artifact-name: built-site
        registry: ${{ vars.REGISTRY_HOST }}
        registry-username: ${{ secrets.REGISTRY_USERNAME }}
        registry-password: ${{ secrets.REGISTRY_PASSWORD }}
```

### 3. Simple Project
Builds a single image directly from the repository content without using artifacts.

```yaml
build-image:
  name: "Build: nginx"
  runs-on: ubuntu-latest
  needs: validate
  permissions:
    contents: read
  steps:
    - uses: actions/checkout@v4
    - uses: wunderio/argocd-actions/build-push-image@v2
      with:
        image-name: nginx
        dockerfile: silta/nginx.Dockerfile
        registry: ${{ vars.REGISTRY_HOST }}
        registry-username: ${{ secrets.REGISTRY_USERNAME }}
        registry-password: ${{ secrets.REGISTRY_PASSWORD }}
```
