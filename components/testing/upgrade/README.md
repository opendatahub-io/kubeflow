# Notebook Controller Upgrade Test

This directory contains a lightweight, iterative upgrade test for:

- `components/notebook-controller`
- `components/odh-notebook-controller`

The goal is to validate that upgrading both controllers from a baseline image to
the current target images does not break existing workbench workloads.

## What This Covers

The test performs:

1. cluster mode selection (`kind`, `openshift`, or `auto`)
2. baseline controller deployment
3. workload seeding (running notebook, auth-injected running notebook, stopped notebook)
4. pre-upgrade snapshot capture
5. target controller rollout
6. wait for both target controllers to log successful reconciliation of each
   seeded notebook, then wait for the StatefulSets to converge and capture the
   post-upgrade snapshot
7. machine-checkable invariants:
   - running notebook pods are not recreated (UID/start time unchanged)
   - running notebook pods do not increase restart count
   - stopped notebook remains stopped
   - the target reconciles an egress NetworkPolicy for each existing notebook,
     including the stopped one
   - the auth notebook has its StatefulSet, Service, HTTPRoute, and current
     ingress NetworkPolicies (a legacy `-oauth-np` alone does not satisfy the check)
   - each controller rolls out with the requested image in both phases
   - optional strict log checks that require both controller logs to be
     successfully captured and non-empty before scanning for error patterns

## What This Does Not Cover

- Full RHOAI operator lifecycle and OLM bundle behavior.
- Full product integration with every dependent controller/service.
- Multi-version upgrade matrix (MVP uses one baseline at a time).
- Rollback validation (target to baseline).
- Baseline uses **current checkout manifests** with baseline **images** from the PR
  target branch's published tag, not old git-tag manifests.
- This tests a published branch baseline against the current checkout, not a
  pinned release N-1 matrix (override baselines via flags or `workflow_dispatch`
  when you need that).

## Files

- `run-upgrade-test.sh`: orchestrates baseline -> seed -> snapshot -> upgrade -> assert.
- `cluster_kind.sh`: KinD provisioning/prerequisites (Istio, ServiceMonitor CRD, fake OpenShift CRD, Gateway API).
- `cluster_openshift.sh`: validates an existing `oc` login/session.
- `deploy_controllers.sh`: deploy helpers for baseline/target images (`config/overlays/odh` + `kubeflow`/`openshift`).
- `seed-workbenches.sh`: reusable workload seeding script.
- `snapshot-state.sh`: deterministic pre/post snapshots and logs/events capture.
- `assert-invariants.sh`: upgrade assertions.
- `ci-baselines.sh`: CI baseline selection and dispatch override validation.
- `test-harness.sh`: cluster-free checks for baseline selection, image pull policy, and upgrade assertions.

## Baseline images

CI chooses the Quay baseline tag for both controllers from the PR's target branch:

| Target branch | Quay tag (both controllers) |
|---|---|
| `main` | `main` |
| `stable` | `odh-stable` |
| `v1.10-branch` | `1.10` |

The `v1.10-branch` Konflux pipelines push versioned tags (for example,
`v1.10.0-19`); CI uses the published `1.10` release alias so it follows new releases
without a workflow edit. These tags track published builds, not necessarily the
latest Git commits. Manual CI runs use the selected branch's mapping above (or
`main` on other refs). Each controller can be overridden independently using
`workflow_dispatch` with an immutable digest in its approved repository:

- `quay.io/opendatahub/kubeflow-notebook-controller@sha256:<digest>`
- `quay.io/opendatahub/odh-notebook-controller@sha256:<digest>`

Local runs default to `:main` and allow other references via
`--baseline-kf-image`, `--baseline-odh-image`, or the `BASELINE_*_IMAGE` variables.
Remote tags are pulled on each controller rollout; digest references and images
loaded locally into KinD can use the node cache.

Both phases deploy with **current-checkout manifests**, setting the controller
images and pull policies for each phase. Both use the proxy image pinned in
`config/overlays/odh/params.env` (override with
`DEFAULT_KUBE_RBAC_PROXY_IMAGE` when testing a different proxy).

## Local Usage

Prerequisites:

- `kubectl`, `kustomize`, `kind`, `podman` (or Docker), `openssl`, `curl`,
  `sha256sum`, `jq`, `grep`, `make`
- for OpenShift mode: `oc`, logged-in cluster, and a registry you can push to

KinD mode uses a temporary kubeconfig for the named test cluster, even when
reusing a cluster. It does not modify or use your current context.

KinD provider: the harness uses Docker when `docker info` works; otherwise it sets
`KIND_EXPERIMENTAL_PROVIDER=podman`. On Podman-only hosts, ensure the socket is up:

```sh
systemctl --user enable --now podman.socket
# optional override:
# export KIND_EXPERIMENTAL_PROVIDER=podman
```

Rootless Podman/KinD often hits inotify limits (`couldn't initialize inotify: too many open files`
in controller logs). Raise them (see [kind known issues](https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files)):

```sh
sudo sysctl fs.inotify.max_user_watches=524288
sudo sysctl fs.inotify.max_user_instances=512
# persist:
# echo -e 'fs.inotify.max_user_watches=524288\nfs.inotify.max_user_instances=512' | sudo tee /etc/sysctl.d/99-kind-inotify.conf
```

Istio is installed only when `istiod` is missing or not ready. Force a reinstall with:

```sh
FORCE_ISTIO_INSTALL=true bash components/testing/upgrade/run-upgrade-test.sh --mode kind ...
```

The upgrade harness defaults to a **single-node** KinD config
(`components/testing/upgrade/kind-1-32-single.yaml`). Multi-node configs often fail
at worker join under rootless Podman. To force the CI 2-node config:

```sh
export KIND_CONFIG=components/testing/gh-actions/kind-1-32.yaml
```

To tear down the local cluster (with Podman-backed kind):

```sh
export KIND_EXPERIMENTAL_PROVIDER=podman
kind delete cluster --name odh-upgrade
```

If `kind delete` appears to do nothing, you likely need `KIND_EXPERIMENTAL_PROVIDER=podman`
(the harness sets it during the test run, but not in your shell for manual delete).

### KinD (simplest)

Omit both `--target-*` (or pass `--build-targets`) to build from the current checkout into
`localhost/notebook-controller:upgrade-test` and `localhost/odh-notebook-controller:upgrade-test`,
then run the upgrade:

```sh
bash components/testing/upgrade/run-upgrade-test.sh --mode kind
```
Equivalent explicit form:

```sh
bash components/testing/upgrade/run-upgrade-test.sh --mode kind --build-targets
```

After a build, the script prints a **re-run without rebuild** command. Example:

```sh
bash components/testing/upgrade/run-upgrade-test.sh \
  --mode kind \
  --target-kf-image localhost/notebook-controller:upgrade-test \
  --target-odh-image localhost/odh-notebook-controller:upgrade-test
```

Passing `--target-*` **without** `--build-targets` skips the image build (CI path
and fast local iterations). Prebuilt targets must include the debug-level
`Notebook reconciliation completed` message in both controllers so the harness
can distinguish target reconciliation from state left by the baseline.

### OpenShift

`localhost/*` images are not pullable by the cluster. Auto-build requires a registry prefix; images
are built, pushed, then used as targets:

```sh
bash components/testing/upgrade/run-upgrade-test.sh \
  --mode openshift \
  --build-targets \
  --target-image-registry quay.io/<your-org>
```

Or set `TARGET_IMAGE_REGISTRY`. Optional: `--target-image-tag <tag>` (default `upgrade-test`).

You can still pass prebuilt/pushed `--target-kf-image` / `--target-odh-image` and skip `--build-targets`.

Artifacts are written to (gitignored):

- `components/testing/upgrade/artifacts/<timestamp>/`

Webhook TLS private keys are generated under `/tmp` (or `CERT_DIR` if set) and are
**not** stored under the artifacts directory uploaded by CI.

## CI Workflow

Workflow file:

- `.github/workflows/odh_notebook_controller_upgrade_test.yaml`

Behavior:

- stock runner Podman with `runc` runtime (matches integration CI)
- builds local target controller images with `docker-build-no-test`; no registry
  credentials or package permissions are needed
- runs cluster-free harness tests with `bash components/testing/upgrade/test-harness.sh`
- runs KinD-based upgrade tests from the published target-branch baseline to the
  images built for the PR, without rebuilding them in the harness
- uploads only pod invariant TSVs (identity, start time, and restart counts);
  raw snapshots, controller logs, and events remain local to the runner
- supports digest-pinned `workflow_dispatch` baseline overrides

## Extending Later

- Add baseline matrix (N-1, N-2) in a scheduled workflow.
- Deploy baseline from an old git tag’s manifests (closer RHOAI fidelity).
- Add workload profiles (custom RBAC, additional notebook images, kueue profiles).
- Add optional rollback checks as non-blocking jobs first.
