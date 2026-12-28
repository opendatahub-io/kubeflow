# Contributing to ODH Kubeflow

## Getting started

For local builds and tests, install Git, Bash, Make, and [Go](https://go.dev/dl/).
Use a toolchain that satisfies the `go` directives in the
[upstream controller](./components/notebook-controller/go.mod),
[ODH controller](./components/odh-notebook-controller/go.mod), and
[shared module](./components/common/go.mod). The controller tests use envtest
and don't require a running cluster.

1. Fork and clone the repository, then branch from `main`.
2. Make your changes in the relevant component and run its tests and checks.
3. Regenerate and commit any affected generated files.
4. Push to your fork and open a PR against `main`. Explain what changed and how
   you tested it.

Request review from the reviewers listed in [OWNERS](./OWNERS). The repository's
review convention is two reviews and an `/approve` from a listed approver.
Ensure the required CI checks pass before merging.

## Build and test

There is no root Makefile. From the repository root, run the commands for the
controller you changed:

```sh
make -C components/notebook-controller manager test
make -C components/odh-notebook-controller build test
```

## Code quality

Use the [golangci-lint](https://golangci-lint.run/) version pinned in the
[code-quality workflow](./.github/workflows/code-quality.yaml). Run these
commands in each changed controller module (using the ODH module as an example):

```sh
(
  cd components/odh-notebook-controller &&
  go fmt ./... &&
  golangci-lint run --timeout=5m ./... &&
  go mod verify &&
  go mod tidy -diff
)
```

If a change touches shared module dependencies, run the two `go mod` commands
in `components/common` too.

Optional: install [pre-commit](https://pre-commit.com/#install) and run these
commands from the repository root. See the [hook configuration](./.pre-commit-config.yaml)
for the available hook IDs and which files they check. Run `go fmt` separately
for Go formatting.

```sh
pre-commit install
pre-commit run --all-files
```

## Code generation

Run the same script used by CI from the repository root and commit the generated
changes alongside their sources:

```sh
bash ci/generate_code.sh
```

A component's `make generate` only regenerates Go helper code; the script also
regenerates controller manifests and upstream controller component metadata.

## Further reading

- [Architecture](./ARCHITECTURE.md): components, deployment overlays, and CI/CD.
- [Upstream controller](./components/notebook-controller/README.md#build-run-deploy)
  and [ODH controller](./components/odh-notebook-controller/README.md#developer-docs):
  component-specific setup, deployment, and debugging.
- [ODH end-to-end tests](./components/odh-notebook-controller/README.md#run-e2e-tests)
  and [chaos validation](./components/odh-notebook-controller/README.md#chaos-validation-operator-chaos).
- [Konflux pipelines](./.tekton/README.md) and
  [Notebook CRD compatibility checks](./.github/workflows/api-contract.yml).
- [Dependency updates](./DEPENDENCIES.md) and [upstream rebases](./REBASE.md).
