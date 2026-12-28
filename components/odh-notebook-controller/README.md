# ODH Notebook Controller

The controller will watch the **Kubeflow Notebook** custom resource events to
extend the Kubeflow notebook controller behavior with the following
capabilities:

- Openshift ingress controller integration.
- Kubernetes RBAC proxy sidecar injection.

It has been developed using **Golang** and
**[Kubebuilder](https://book.kubebuilder.io/quick-start.html)**.

## Implementation detail

By default, when the ODH notebook controller is deployed along with the
Kubeflow notebook controller, it will expose the notebook through the Gateway API
by creating an `HTTPRoute` object that routes traffic to the notebook service.

If the notebook annotation `notebooks.opendatahub.io/inject-auth` is set to
true, the kube-rbac-proxy will be injected as a sidecar proxy in the notebook
deployment to provide RBAC-based authorization:

```yaml
apiVersion: kubeflow.org/v1
kind: Notebook
metadata:
  name: example
  annotations:
    notebooks.opendatahub.io/inject-auth: "true"
```

A [mutating webhook](./controllers/notebook_webhook.go) is part of the ODH
notebook controller, it will add the sidecar to the notebook deployment. The
controller will create all the objects needed by the proxy as explained in the
following diagram:

![ODH Notebook Controller kube-rbac-proxy injection
diagram](./assets/odh-notebook-controller-auth-diagram.png)

When accessing the notebook, you will have to authenticate with your Openshift
user, and you will only be able to access it if you have the necessary
permissions.

### kube-rbac-proxy Authorization

For kube-rbac-proxy injection, the authorization is delegated to Kubernetes RBAC through
the kube-rbac-proxy configuration. The proxy performs `SubjectAccessReview` checks
against the Kubernetes API to verify that the user has the necessary permissions.

The kube-rbac-proxy is configured with the following authorization rules:

```yaml
authorization:
  resourceAttributes:
    verb: get
    resource: notebooks
    apiGroup: kubeflow.org
    name: example
    namespace: opendatahub
```

This means users will only be able to access the notebook if they have the `get`
permission on the specific notebook resource in the specified namespace:

```shell
oc get notebook example -n <YOUR_NAMESPACE>
```

## NetworkPolicy contract compliance

The controller owns the NetworkPolicies for every Notebook pod in the user
project namespace. They are created with an owner reference to the Notebook and
repaired in place when modified; the policy names are part of the lifecycle
contract and are never renamed or deleted/recreated.

| Policy | Purpose | Behaviour |
|--------|---------|-----------|
| `<notebook>-ctrl-np` | Notebook HTTP port `8888` | Allows the controller namespace (`redhat-ods-applications` on RHOAI) |
| `<notebook>-kube-rbac-proxy-np` | kube-rbac-proxy port `8443` | Unrestricted sources, known port (documented compatibility rule) |
| `<notebook>-egress-np` | Outbound traffic from the Notebook pod | `egress: - {}` (unrestricted egress) |

The `8888` peer intentionally covers the whole controller namespace. That
namespace is shared by the upstream notebook-controller, whose idle culler calls
the Notebook Service on `8888`, this controller, and other platform workloads.
Narrowing the peer requires an administrator-selected profile that must be
passed down from the `Workbenches` CR by the Workbenches operator. That plumbing
is not part of this component today, so the controller preserves the existing
namespace-scoped behaviour.

The `8443` rule has no `from` peer because gateway caller identity differs per
platform (OpenShift router/HAProxy, Gateway API/istio, or host-network
implementations). Control in depth is provided by kube-rbac-proxy, which
terminates TLS and performs authentication and authorization before proxying to
the Notebook on `8888`.

The egress policy is required even though outbound traffic is unrestricted:
notebooks reach external object storage, package and model registries, managed
databases, and arbitrary user Services, which cannot be expressed as stable
NetworkPolicy peers. The policy therefore documents the allow-all-egress
carve-out and makes sure every Notebook workload is selected by an egress
policy even when the namespace has no blanket platform policy. External
controls (platform egress firewall/infrastructure policy) remain responsible
for restricting outbound traffic.

### Failure reporting

If a required policy cannot be created or repaired, the controller emits a
`NetworkPolicyReconcileFailed` Warning event on the Notebook and returns the
error so the reconciliation is retried. This controller does not write Notebook
readiness; readiness is reported independently by the upstream
notebook-controller from StatefulSet and Pod status.

If a same-named NetworkPolicy is controlled by another resource, the controller
emits a `NetworkPolicyOwnershipConflict` Warning event and refuses to overwrite
it. An unowned policy with that name is adopted by setting the Notebook
controller reference and is then repaired to the desired spec and labels, so it
is garbage-collected with the Notebook. This preserves the pre-existing behavior
for same-named policies created outside the controller without taking over a
policy that another resource owns. A same-named owner is only treated as a stale
Notebook when its API version belongs to the `kubeflow.org` group and a
supported Notebook version; an owner with the same kind and name from another
API group is still reported as a conflict.

Adopting an existing policy requires changing its owner references. OpenShift's
`OwnerReferencesPermissionEnforcement` admission requires the `delete` verb on
the policy for any owner-reference change, even when `blockOwnerDeletion` is
false. The controller therefore keeps `delete` permission on NetworkPolicies,
but it never deletes or recreates them; background garbage collection removes
them with the Notebook.

Because Kubernetes NetworkPolicy allow rules are additive, the unrestricted
egress rule in `<notebook>-egress-np` can override a namespace-level deny-all
egress policy for Notebook pods. Administrators must enforce outbound
restrictions with platform-level controls (for example, an egress firewall)
rather than relying solely on a namespace default-deny policy.

### Verification

```shell
oc get networkpolicy -n <user-project> \
  <notebook>-ctrl-np <notebook>-kube-rbac-proxy-np <notebook>-egress-np
oc get networkpolicy -n <user-project> <notebook>-egress-np -o yaml
```

## Developer docs

Follow the instructions below if you want to extend the controller
functionality:

### Run unit tests

Unit tests have been developed using the [**Kubernetes envtest
framework**](https://pkg.go.dev/sigs.k8s.io/controller-runtime/pkg/envtest).

Run the following command to execute them:

```shell
make test
```

Useful options for running tests (that are already included in the above `make` command) are

| Option                     | Description                                                                                   |
|----------------------------|-----------------------------------------------------------------------------------------------|
| KUBEBUILDER_ASSETS        | Environment variable that specifies path to where Kubebuilder has downloaded envtest binaries |
| -ginkgo.v -ginkgo.progress | Enables verbose output from Ginkgo                                                            |
| -test.v                    | Enables verbose output from Go tests (*testing.T)                                             |

The following environment variables are used to enable additional debug options for the tests

| Environment variable   | Description                                                                                                                                  |
|------------------------|----------------------------------------------------------------------------------------------------------------------------------------------|
| DEBUG_WRITE_KUBECONFIG | Writes a Kubeconfig file to disk. It can be used with `kubectl` or `k9s` to examine the envtest cluster when test is paused on a breakpoint. |
| DEBUG_WRITE_AUDITLOG   | Writes kube-apiserver auditlogs to disk. The config is in `envtest-audit-policy.yaml`, set the namespace of interest there.                  |

### Run locally

Install the `notebooks.kubeflow.org` CRD from the [Kubeflow notebook
controller](../notebook-controller) repository as a requirement.

When running the controller locally, the [admission webhook](./config/webhook)
will be running in your local machine. The requests made by the Openshift API
have to be redirected to the local port.

This will be solved by deploying the [Ktunnel
application](https://github.com/omrikiei/ktunnel) in your cluster instead of the
controller manager, it will create a reverse tunnel between the cluster and your
local machine:

```shell
make deploy-dev -e K8S_NAMESPACE=<YOUR_NAMESPACE>
```

Run the controller locally:

```shell
make run -e K8S_NAMESPACE=<YOUR_NAMESPACE>
```

### Deploy local changes

Build a new image with your local changes and push it to `<YOUR_IMAGE>` (by
default `quay.io/opendatahub/odh-notebook-controller`).

```shell
make image -e IMG=<YOUR_IMAGE>
```

Deploy the manager using the image in your registry:

```shell
make deploy -e K8S_NAMESPACE=<YOUR_NAMESPACE> -e IMG=<YOUR_IMAGE>
```

`make deploy` builds `config/overlays/odh` (OpenShift TLS/metrics layer plus
distribution params). For xKS-safe base-only deployment without OpenShift RBAC,
use `make deploy-base` instead. Kustomize overlays are layered as
`base` → `openshift` → `odh`|`rhoai`; image and runtime parameters are defined
in `config/overlays/odh/params.env` and `config/overlays/rhoai/params.env`.

### Run e2e Tests

A user can run the e2e tests in the same namespace as the controllers. To deploy
kubeflow notebook controller and ODH Notebook controller refer to [this](#run-locally) section. The
following environment variables must be set when running locally:

```shell
export KUBECONFIG=/path/to/kubeconfig
```

Once the above variables are set, run the following:

```shell
make e2e-test -e K8S_NAMESPACE=<YOUR_NAMESPACE>
```

Additional flags that can be passed to e2e-tests by setting up `E2E_TEST_FLAGS`
variable. Following table lists all the available flags to run the tests:

| Flag            | Description                                                                                                                                         | Default value |
|-----------------|-----------------------------------------------------------------------------------------------------------------------------------------------------|---------------|
| --skip-deletion | To skip running  of `notebook-deletion` test that includes deleting `Notebook` resources. Assign this variable to `true` to skip Notebook deletion. | false         |



Example command to run full test suite in a custom namespace, skipping the test
for Notebook deletion.

```shell
make e2e-test -e K8S_NAMESPACE=<YOUR_NAMESPACE> -e E2E_TEST_FLAGS="--skip-deletion=true"
```

Konflux group testing uses `make run-ci-e2e-tests` instead. This wrapper
**deletes and recreates the `odh-notebook-controller-system` project** before
running the suite and deletes it again during cleanup. Use the wrapper only
against a disposable test cluster. For an existing test project, use
`make e2e-test` as shown above.

### Chaos validation (operator-chaos)

This controller integrates
[operator-chaos](https://github.com/opendatahub-io/operator-chaos) for
shift-left upgrade and resilience validation. The integration currently covers
maturity **Levels 1–3**:

| Level | What it does | Artifacts |
|-------|-------------|-----------|
| L1 | Schema validation of knowledge model and experiment definitions | `chaos/knowledge/*.yaml`, `chaos/experiments/*.yaml` |
| L2 | Breaking-change detection (knowledge diffs, CRD schema diffs, upgrade simulation) | CI workflow diffs against base branch |
| L3 | ChaosClient SDK integration tests — injects API-level faults into the reconciler | `chaostests/chaos_test.go` (both components) |

A GitHub Actions workflow (`.github/workflows/operator_chaos_validation.yaml`)
runs automatically on PRs that touch controllers, API types, CRDs, or chaos
artifacts.

**Experiment YAMLs** (`chaos/experiments/`) are declarative descriptions of
chaos scenarios (pod-kill, network-partition, webhook-disrupt, etc.). At the
current maturity level they are **schema-validated only** — they are not executed
against a live cluster. They are prepared for future L4 runtime execution via
`operator-chaos run`.

L3 tests are **per-component** because each controller has its own reconcile
loop and must independently handle API faults (retries, requeues, idempotency).
The ODH controller chaos tests run in an **isolated envtest** (separate
`chaostests/` package, no controller manager) so that the chaos reconciler is
the only actor touching the API server. This makes all fault scenarios —
including Create and Delete — fully deterministic.

#### Running locally

```shell
make chaos-validate   # validates all chaos/knowledge/*.yaml + preflight
make test-chaos       # runs ChaosClient SDK tests (isolated envtest, no manager)

# notebook-controller chaos tests:
cd ../notebook-controller
make test-chaos
```

#### Maintenance

When CRDs, webhooks, or managed resources change, update the knowledge model and
experiment YAMLs in the same PR:

- base/xKS resources → `chaos/knowledge/workbenches.yaml`
- OpenShift-only resources (TLS profile RBAC, metrics HTTPS auth) →
  `chaos/knowledge/workbenches-openshift-rbac.yaml`
- chaos scenarios → `chaos/experiments/`

If the reconciler gains new sub-reconcilers or API operations, add corresponding
chaos test scenarios in `chaostests/chaos_test.go`.
