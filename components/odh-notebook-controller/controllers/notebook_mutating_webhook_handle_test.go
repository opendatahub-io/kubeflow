/*

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package controllers

import (
	"context"
	"encoding/json"
	"reflect"
	"testing"

	jsonpatch "github.com/evanphx/json-patch/v5"
	"github.com/go-logr/logr"
	nbv1 "github.com/kubeflow/kubeflow/components/notebook-controller/api/v1"
	"go.opentelemetry.io/otel/trace"
	"go.opentelemetry.io/otel/trace/noop"
	admissionv1 "k8s.io/api/admission/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"
)

// Handle-level admission tests for the kube-rbac-proxy --upstream-timeout flag
// (RHOAIENG-103124): they exercise the interplay of InjectKubeRbacProxy with
// maybeRestartRunningNotebook on Update requests, which the direct
// InjectKubeRbacProxy unit tests do not cover.

const (
	testProxyImage      = "test-kube-rbac-proxy-image"
	handleTestNamespace = "default"
	handleTestImage     = "test-image"
	handleTestImageV2   = "test-image:v2"
)

// fixedWorkbench returns a Notebook with the inject-auth annotation and the
// kube-rbac-proxy sidecar already injected, as stored by a controller that
// includes --upstream-timeout=0.
func fixedWorkbench(t *testing.T) *nbv1.Notebook {
	t.Helper()
	notebook := &nbv1.Notebook{
		ObjectMeta: metav1.ObjectMeta{
			Name:      testNotebookName,
			Namespace: handleTestNamespace,
			Annotations: map[string]string{
				AnnotationInjectAuth: trueString,
			},
			Labels: map[string]string{},
		},
		Spec: nbv1.NotebookSpec{
			Template: nbv1.NotebookTemplateSpec{
				Spec: corev1.PodSpec{
					Containers: []corev1.Container{{Name: testNotebookName, Image: handleTestImage}},
				},
			},
		},
	}
	if err := InjectKubeRbacProxy(notebook, KubeRbacProxyConfig{ProxyImage: testProxyImage}); err != nil {
		t.Fatal(err)
	}
	return notebook
}

// legacyWorkbench returns the same notebook as stored by a controller version
// without --upstream-timeout=0.
func legacyWorkbench(t *testing.T) *nbv1.Notebook {
	t.Helper()
	notebook := fixedWorkbench(t)
	container := rbacProxyContainerOf(notebook)
	if container == nil {
		t.Fatal("kube-rbac-proxy container not found")
	}
	args := make([]string, 0, len(container.Args))
	for _, arg := range container.Args {
		if arg == "--upstream-timeout=0" {
			continue
		}
		args = append(args, arg)
	}
	container.Args = args
	return notebook
}

func rbacProxyContainerOf(notebook *nbv1.Notebook) *corev1.Container {
	for i := range notebook.Spec.Template.Spec.Containers {
		if notebook.Spec.Template.Spec.Containers[i].Name == ContainerNameKubeRbacProxy {
			return &notebook.Spec.Template.Spec.Containers[i]
		}
	}
	return nil
}

// handleUpdate runs the mutating webhook Handle on an Update admission request
// where old is the stored Notebook and submitted is the user-sent Notebook.
func handleUpdate(t *testing.T, old, submitted *nbv1.Notebook) admission.Response {
	t.Helper()
	// Keep the real tracer cache untouched: getWebhookTracer is a sync.OnceValue
	// over the global provider, and the envtest suite (TestAPIs) installs its own
	// provider later. Calling Handle here first would freeze the noop provider
	// and the suite's span-event assertions would see nothing.
	prevTracer := getWebhookTracer
	getWebhookTracer = func() trace.Tracer {
		return noop.NewTracerProvider().Tracer("handle-test")
	}
	defer func() { getWebhookTracer = prevTracer }()
	scheme := runtime.NewScheme()
	for _, add := range []func(*runtime.Scheme) error{nbv1.AddToScheme, corev1.AddToScheme} {
		if err := add(scheme); err != nil {
			t.Fatal(err)
		}
	}
	c := fake.NewClientBuilder().WithScheme(scheme).Build()
	w := &NotebookWebhook{
		Log:                 logr.Discard(),
		Client:              c,
		APIReader:           c,
		Decoder:             admission.NewDecoder(scheme),
		KubeRbacProxyConfig: KubeRbacProxyConfig{ProxyImage: testProxyImage},
		Namespace:           "test-ns",
	}
	req := admission.Request{
		AdmissionRequest: admissionv1.AdmissionRequest{
			Operation: admissionv1.Update,
			Object:    runtime.RawExtension{Raw: mustMarshal(t, submitted)},
			OldObject: runtime.RawExtension{Raw: mustMarshal(t, old)},
			Name:      submitted.Name,
			Namespace: submitted.Namespace,
		},
	}
	return w.Handle(context.Background(), req)
}

// mutated applies the admission response patches to the submitted Notebook.
func mutated(t *testing.T, submitted *nbv1.Notebook, resp admission.Response) *nbv1.Notebook {
	t.Helper()
	if !resp.Allowed {
		t.Fatalf("admission not allowed: %v", resp.Result)
	}
	patchBytes, err := json.Marshal(resp.Patches)
	if err != nil {
		t.Fatal(err)
	}
	patch, err := jsonpatch.DecodePatch(patchBytes)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := patch.Apply(mustMarshal(t, submitted))
	if err != nil {
		t.Fatal(err)
	}
	notebook := &nbv1.Notebook{}
	if err := json.Unmarshal(raw, notebook); err != nil {
		t.Fatal(err)
	}
	return notebook
}

func mustMarshal(t *testing.T, object runtime.Object) []byte {
	t.Helper()
	raw, err := json.Marshal(object)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func hasTimeoutFlag(notebook *nbv1.Notebook) bool {
	container := rbacProxyContainerOf(notebook)
	if container == nil {
		return false
	}
	for _, arg := range container.Args {
		if arg == "--upstream-timeout=0" {
			return true
		}
	}
	return false
}

// assertTimeoutFlagKept fails unless the mutated notebook keeps the flag.
func assertTimeoutFlagKept(t *testing.T, result *nbv1.Notebook) {
	t.Helper()
	if !hasTimeoutFlag(result) {
		t.Error("expected the kube-rbac-proxy container to keep --upstream-timeout=0")
	}
}

// assertNoPendingUpdate fails if the update-pending annotation is set.
func assertNoPendingUpdate(t *testing.T, result *nbv1.Notebook) {
	t.Helper()
	if reason, pending := result.Annotations[AnnotationUpdatePending]; pending {
		t.Errorf("unexpected %s annotation: %q", AnnotationUpdatePending, reason)
	}
}

// A metadata-only update of an already-fixed running notebook keeps the flag
// and does not mark a pending update.
func TestHandleUpdateKeepsTimeoutFlagOnMetadataOnlyUpdate(t *testing.T) {
	old := fixedWorkbench(t)
	submitted := old.DeepCopy()
	submitted.Labels["changed"] = trueString

	result := mutated(t, submitted, handleUpdate(t, old, submitted))

	assertTimeoutFlagKept(t, result)
	assertNoPendingUpdate(t, result)
}

// A pod-template edit (image change) of an already-fixed running notebook
// keeps the flag: the user-caused restart must not lose the fix.
func TestHandleUpdateKeepsTimeoutFlagOnImageEdit(t *testing.T) {
	old := fixedWorkbench(t)
	submitted := old.DeepCopy()
	submitted.Spec.Template.Spec.Containers[0].Image = handleTestImageV2

	result := mutated(t, submitted, handleUpdate(t, old, submitted))

	assertTimeoutFlagKept(t, result)
	if result.Spec.Template.Spec.Containers[0].Image != handleTestImageV2 {
		t.Error("expected the user image edit to be applied")
	}
	assertNoPendingUpdate(t, result)
}

// A metadata-only update of a legacy (pre-fix) running notebook leaves the
// pod template unchanged and records the pending update instead.
func TestHandleUpdateDefersTimeoutFlagOnLegacyMetadataOnlyUpdate(t *testing.T) {
	old := legacyWorkbench(t)
	submitted := old.DeepCopy()
	submitted.Labels["changed"] = trueString

	result := mutated(t, submitted, handleUpdate(t, old, submitted))

	if hasTimeoutFlag(result) {
		t.Error("expected the legacy pod template to stay unchanged (no --upstream-timeout=0)")
	}
	if !reflect.DeepEqual(old.Spec.Template.Spec, result.Spec.Template.Spec) {
		t.Error("expected the pod template to be unchanged on a metadata-only update")
	}
	if reason, pending := result.Annotations[AnnotationUpdatePending]; !pending {
		t.Errorf("expected the %s annotation to record the deferred change", AnnotationUpdatePending)
	} else if reason == "" {
		t.Error("expected a non-empty pending-update reason")
	}
}

// A pod-template edit of a legacy running notebook applies the flag: the
// restart the user already caused carries the fix.
func TestHandleUpdateAppliesTimeoutFlagOnLegacyImageEdit(t *testing.T) {
	old := legacyWorkbench(t)
	submitted := old.DeepCopy()
	submitted.Spec.Template.Spec.Containers[0].Image = handleTestImageV2

	result := mutated(t, submitted, handleUpdate(t, old, submitted))

	if !hasTimeoutFlag(result) {
		t.Error("expected --upstream-timeout=0 to ride along with the user-caused restart")
	}
	assertNoPendingUpdate(t, result)
}
