#!/usr/bin/env bash
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Regenerates openapi.json - the OpenAPI (Swagger 2.0) schema consumed by
# applyconfiguration-gen through --applyconfig-openapi-schema (see
# hack/update-codegen.sh).
#
# The schema must contain definitions for this repository's API types under
# their REST-friendly names, e.g.
#   com.github.openshift.secondary-scheduler-operator.pkg.apis.secondaryscheduler.v1.SecondaryScheduler
# plus every type they reference. It is generated with the vendored
# kube-openapi openapi-gen tool from the local API package and the vendored
# packages it references, so it can be regenerated fully offline.

set -o errexit
set -o nounset
set -o pipefail

SCRIPT_ROOT=$(unset CDPATH && cd $(dirname "${BASH_SOURCE[0]}")/.. && pwd)
cd "${SCRIPT_ROOT}"

# NOTE: the runner below hardcodes this directory name in its import path;
# keep the two in sync when renaming.
TMP_DIR="openapi-gen-tmp"
OUTPUT_FILE="openapi.json"

# Packages to generate OpenAPI definitions for. The first entry is this
# repository's API package; the rest are vendored packages holding types it
# transitively references. openapi-gen only emits definitions for types
# carrying the +k8s:openapi-gen=true marker (directly or via their package).
INPUT_PACKAGES=(
	github.com/openshift/secondary-scheduler-operator/pkg/apis/secondaryscheduler/v1
	github.com/openshift/api/operator/v1
	github.com/openshift/api/config/v1
	k8s.io/api/core/v1
	k8s.io/api/authorization/v1
	k8s.io/apimachinery/pkg/apis/meta/v1
	k8s.io/apimachinery/pkg/runtime
	k8s.io/apimachinery/pkg/api/resource
	k8s.io/apimachinery/pkg/util/intstr
	k8s.io/apimachinery/pkg/version
)

cleanup() {
	rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

mkdir -p "${TMP_DIR}/bin"

# Build openapi-gen from the vendored kube-openapi.
go build -mod=vendor -o "${TMP_DIR}/bin/openapi-gen" k8s.io/kube-openapi/cmd/openapi-gen

# Generate the OpenAPI definitions as Go code into a temporary package inside
# this module so it compiles against the vendored dependencies.
#
# The generator's `go list` inherits GOFLAGS (e.g. -mod=readonly from make);
# appending -mod=vendor (the last -mod flag wins) keeps package discovery on vendor/.
GOFLAGS="${GOFLAGS:-} -mod=vendor" "${TMP_DIR}/bin/openapi-gen" \
	--output-dir "${TMP_DIR}/defs" \
	--output-pkg "github.com/openshift/secondary-scheduler-operator/${TMP_DIR}/defs" \
	--output-file zz_generated.openapi.go \
	--go-header-file hack/boilerplate.go.txt \
	--report-filename "${TMP_DIR}/api-rule-violations.txt" \
	"${INPUT_PACKAGES[@]}"

# One-shot runner that assembles the swagger JSON from the generated
# definitions.
mkdir -p "${TMP_DIR}/runner"
cat > "${TMP_DIR}/runner/main.go" <<'EOF'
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

// One-shot runner: assembles the swagger JSON from the generated OpenAPI
// definitions. Names containing "/" are raw Go package-qualified names and
// are mapped to their REST-friendly form (util.ToRESTFriendlyName), the same
// mapping applyconfiguration-gen applies when it resolves root types; names
// without "/" (e.g. OpenAPIModelName values) are already REST-friendly.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"k8s.io/kube-openapi/pkg/util"
	"k8s.io/kube-openapi/pkg/validation/spec"

	defs "github.com/openshift/secondary-scheduler-operator/openapi-gen-tmp/defs"
)

func restName(name string) string {
	if strings.Contains(name, "/") {
		return util.ToRESTFriendlyName(name)
	}
	return name
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: runner <output.json>")
		os.Exit(1)
	}
	out := os.Args[1]

	definitions := defs.GetOpenAPIDefinitions(func(path string) spec.Ref {
		return spec.MustCreateRef("#/definitions/" + restName(path))
	})

	swagger := spec.Swagger{
		SwaggerProps: spec.SwaggerProps{
			Swagger: "2.0",
			Info: &spec.Info{
				InfoProps: spec.InfoProps{
					Title:   "Kubernetes",
					Version: "unversioned",
				},
			},
			Definitions: spec.Definitions{},
		},
	}
	for name, def := range definitions {
		swagger.Definitions[restName(name)] = def.Schema
	}

	data, err := json.MarshalIndent(swagger, "", "  ")
	if err != nil {
		panic(err)
	}
	data = append(data, '\n')
	if err := os.WriteFile(out, data, 0o644); err != nil {
		panic(err)
	}
	fmt.Printf("wrote %d definitions to %s\n", len(definitions), out)
}
EOF

go run -mod=vendor "./${TMP_DIR}/runner" "${OUTPUT_FILE}"

# Sanity check: the local API types must be present under their REST-friendly
# names, otherwise applyconfiguration-gen silently falls back to an untyped
# schema for the Extract* functions.
if ! grep -q 'com.github.openshift.secondary-scheduler-operator.pkg.apis.secondaryscheduler.v1.SecondaryScheduler' "${OUTPUT_FILE}"; then
	echo "ERROR: ${OUTPUT_FILE} does not contain the SecondaryScheduler definition." >&2
	echo "Is the +k8s:openapi-gen=true marker still set on pkg/apis/secondaryscheduler/v1?" >&2
	exit 1
fi
