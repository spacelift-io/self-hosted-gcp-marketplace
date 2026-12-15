# Local build and checks for the Marketplace deployer.
#
#   make test     lint the chart, then render it with and without a license,
#                 and with the Secrets created by the customer
#   make build    build the deployer image for linux/amd64
#   make verify   run `mpdev verify` with the built image on the current cluster
#   make verify-kind  the same on a new kind cluster, deleted after the run (CI)
#   make release  build the deployer and the root image and push them to
#                 $(REGISTRY) with the track and version tags; run it from a
#                 clean checkout of the release tag
#
# Needs: helm 4, python3 with PyYAML (for the render checks), docker (for build).

CHART    := deployer/chart/spacelift-mp
VERSION  ?= $(shell sed -n 's/^version: //p' $(CHART)/Chart.yaml)
# The listing's repository: the Artifact Registry repository, then the product.
# Artifact Registry needs an image name after the repository, so the root
# image cannot sit at the repository itself.
REGISTRY ?= us-docker.pkg.dev/spacelift-public/spacelift-gcp-kubernetes-byol/spacelift-gcp-kubernetes-byol
DEPLOYER_IMAGE ?= $(REGISTRY)/deployer:$(VERSION)
# The release track: the minor version (7.4 for 7.4.0 and 7.4.0-gcp.1).
TRACK    := $(shell echo '$(VERSION)' | cut -d. -f1-2)
# Every image we push carries the product's service name in its manifest.
SERVICE_NAME := spacelift-gcp-kubernetes-byol.endpoints.spacelift-public.cloud.goog
PYTHON   ?= python3
BUILD    := build

.PHONY: test deps lint template build verify verify-kind release

test: lint template

deps:
	helm dependency build $(CHART)

# The flags deploy.sh adds to the form: fullnameOverride is the install name,
# useExistingSecrets is false (the chart creates the Secrets from the form),
# and installSpacelift is false without a license.
form_name = $$(sed -n 's/^name: //p' $(1))
deploy_flags = --set-string spacelift.fullnameOverride=$(call form_name,$(1)) --set useExistingSecrets=false \
	$$($(PYTHON) -c 'import sys, yaml; f = yaml.safe_load(open(sys.argv[1])) or {}; print("" if (f.get("license") or {}).get("token") else "--set installSpacelift=false")' $(1))

# Renders the chart the way deploy.sh calls Helm.
$(BUILD)/%.yaml: deployer/test/form-%.yaml deps
	@mkdir -p $(BUILD)
	helm template $(call form_name,$<) $(CHART) --namespace $$(sed -n 's/^namespace: //p' $<) \
		--values $< $(call deploy_flags,$<) > $@

# The full form with the ClusterIssuer left empty.
$(BUILD)/no-issuer.yaml: deployer/test/form-full.yaml deps
	@mkdir -p $(BUILD)
	helm template spacelift $(CHART) --namespace spacelift \
		--values $< $(call deploy_flags,$<) --set ingress.clusterIssuer= > $@

# helm lint renders the chart as the release "test-release".
lint: deps
	helm lint $(CHART) --namespace spacelift \
		--values deployer/test/form-full.yaml --set-string spacelift.fullnameOverride=test-release

# The full form with two extra root CAs (test certificates, no keys).
$(BUILD)/root-cas.yaml: deployer/test/form-full.yaml deployer/test/root-ca.pem deployer/test/root-ca-2.pem deps
	@mkdir -p $(BUILD)
	helm template spacelift $(CHART) --namespace spacelift --values $< $(call deploy_flags,$<) \
		--set-file 'additionalRootCAs[0]=deployer/test/root-ca.pem' \
		--set-file 'additionalRootCAs[1]=deployer/test/root-ca-2.pem' > $@

# The command-line install with the chart's defaults (useExistingSecrets:
# true), the customer creates the Secrets. The secret values of the full form
# stay in: the chart must leave them out of the render.
$(BUILD)/own-secrets.yaml: deployer/test/form-full.yaml deps
	@mkdir -p $(BUILD)
	helm template spacelift $(CHART) --namespace spacelift --values $< \
		--set-string spacelift.fullnameOverride=spacelift > $@

# NOTES.txt: helm template doesn't print it, a client dry run does, without a
# cluster. The console install, the way deploy.sh calls Helm.
$(BUILD)/notes-%.txt: deployer/test/form-%.yaml deps
	@mkdir -p $(BUILD)
	helm install $(call form_name,$<) $(CHART) --dry-run=client --namespace $$(sed -n 's/^namespace: //p' $<) \
		--values $< $(call deploy_flags,$<) | sed -n '/^NOTES:/,$$p' > $@

# The command-line install, as for own-secrets.yaml.
$(BUILD)/notes-own-secrets.txt: deployer/test/form-full.yaml deps
	@mkdir -p $(BUILD)
	helm install spacelift $(CHART) --dry-run=client --namespace spacelift --values $< \
		--set-string spacelift.fullnameOverride=spacelift \
		--set-string license.token= --set-string registry.password= --set-string encryption.rsaPrivateKey= \
		--set-string admin.username= --set-string admin.password= | sed -n '/^NOTES:/,$$p' > $@

template: $(BUILD)/notes-own-secrets.txt $(BUILD)/notes-renamed.txt $(BUILD)/notes-placeholder.txt \
		$(BUILD)/own-secrets.yaml $(BUILD)/full.yaml $(BUILD)/renamed.yaml $(BUILD)/placeholder.yaml $(BUILD)/no-issuer.yaml $(BUILD)/root-cas.yaml
	@echo "Without a license: only the Application and the placeholder ConfigMap."
	@test "$$(grep -c '^kind:' $(BUILD)/placeholder.yaml)" = 2
	@grep -q '^kind: ConfigMap' $(BUILD)/placeholder.yaml
	@grep -q 'helm.sh/resource-policy: keep' $(BUILD)/placeholder.yaml
	@! grep -q 'oci.spacelift.io' $(BUILD)/placeholder.yaml
	@echo "  ok"
	@echo "With a license:"
	@$(PYTHON) deployer/test/check_render.py --form deployer/test/form-full.yaml --rendered $(BUILD)/full.yaml
	@echo "With a license, under a name without \"spacelift\" in it:"
	@$(PYTHON) deployer/test/check_render.py --form deployer/test/form-renamed.yaml --rendered $(BUILD)/renamed.yaml
	@echo "Without a ClusterIssuer: no cert-manager annotations on the Ingresses."
	@test "$$(grep -c 'kubernetes.io/ingress.global-static-ip-name' $(BUILD)/no-issuer.yaml)" = 2
	@! grep -qE 'cert-manager.io/cluster-issuer|http01-edit-in-place' $(BUILD)/no-issuer.yaml
	@echo "  ok"
	@echo "First install without the admin login in the form: the chart refuses to render."
	@! helm template spacelift $(CHART) --namespace spacelift --values deployer/test/form-full.yaml \
		$(call deploy_flags,deployer/test/form-full.yaml) --set-string admin.password= >/dev/null 2>$(BUILD)/no-admin.err
	@grep -q 'admin.password' $(BUILD)/no-admin.err
	@echo "  ok"
	@echo "Upgrade without the admin login: the chart renders, the login can be removed after SSO is set up."
	@helm template spacelift $(CHART) --namespace spacelift --is-upgrade --values deployer/test/form-full.yaml \
		$(call deploy_flags,deployer/test/form-full.yaml) --set-string admin.username= --set-string admin.password= >$(BUILD)/upgrade-no-admin.yaml
	@grep -q 'ADMIN_PASSWORD: ""' $(BUILD)/upgrade-no-admin.yaml
	@echo "  ok"
	@echo "Without a service account in the form: the chart refuses to render."
	@! helm template spacelift $(CHART) --namespace spacelift --values deployer/test/form-full.yaml \
		$(call deploy_flags,deployer/test/form-full.yaml) --set-string spacelift.serviceAccount.name= >/dev/null 2>$(BUILD)/no-sa.err
	@grep -q 'spacelift.serviceAccount.name' $(BUILD)/no-sa.err
	@echo "  ok"
	@echo "With extra root CAs: the server and the drain get them."
	@$(PYTHON) deployer/test/check_render.py --form deployer/test/form-full.yaml --rendered $(BUILD)/root-cas.yaml \
		--root-cas deployer/test/root-ca.pem deployer/test/root-ca-2.pem
	@echo "An extra root CA that is not a PEM certificate: the chart refuses to render."
	@! helm template spacelift $(CHART) --namespace spacelift --values deployer/test/form-full.yaml \
		$(call deploy_flags,deployer/test/form-full.yaml) --set-string 'additionalRootCAs[0]=not-a-certificate' >/dev/null 2>$(BUILD)/bad-root-cas.err
	@grep -q 'additionalRootCAs\[0\]' $(BUILD)/bad-root-cas.err
	@echo "  ok"
	@echo "Extra root CAs as one string instead of a list: the chart refuses to render."
	@! helm template spacelift $(CHART) --namespace spacelift --values deployer/test/form-full.yaml \
		$(call deploy_flags,deployer/test/form-full.yaml) --set-file additionalRootCAs=deployer/test/root-ca.pem >/dev/null 2>$(BUILD)/string-root-cas.err
	@grep -q 'must be a list' $(BUILD)/string-root-cas.err
	@echo "  ok"
	@echo "Command-line install (useExistingSecrets: true by default): the chart needs no secret values."
	@helm template spacelift $(CHART) --namespace spacelift --values deployer/test/form-full.yaml \
		--set-string spacelift.fullnameOverride=spacelift \
		--set-string license.token= --set-string registry.password= --set-string encryption.rsaPrivateKey= \
		--set-string admin.username= --set-string admin.password= >/dev/null
	@echo "  ok"
	@echo "Command-line install with the secret values still in the values file: the chart creates no Secret for them and none of them is in the render."
	@$(PYTHON) deployer/test/check_render.py --form deployer/test/form-full.yaml --rendered $(BUILD)/own-secrets.yaml --own-secrets
	@echo "NOTES.txt, command-line install: the mode, the Secrets each Deployment reads and the restart command."
	@grep -qx 'useExistingSecrets: true' $(BUILD)/notes-own-secrets.txt
	@grep -qx '  - server: spacelift-shared, spacelift-server, spacelift-credentials' $(BUILD)/notes-own-secrets.txt
	@grep -qx '  - drain: spacelift-shared, spacelift-drain, spacelift-credentials' $(BUILD)/notes-own-secrets.txt
	@grep -qx '  - image pull: spacelift-registry' $(BUILD)/notes-own-secrets.txt
	@grep -qx '  kubectl rollout restart deployment/spacelift-server deployment/spacelift-drain --namespace spacelift' $(BUILD)/notes-own-secrets.txt
	@echo "  ok"
	@echo "NOTES.txt, console install: the release and the mode, no restart command, and none of the secret values from the form."
	@grep -qx 'Spacelift .* is installed as the Helm release sl-prod in the namespace tools.' $(BUILD)/notes-renamed.txt
	@grep -qx 'useExistingSecrets: false' $(BUILD)/notes-renamed.txt
	@! grep -q 'rollout restart' $(BUILD)/notes-renamed.txt
	@! grep -qE 'test-license-token|test-registry-password|dGVzdC1yc2Eta2V5|test-admin-password' $(BUILD)/notes-renamed.txt
	@echo "  ok"
	@echo "NOTES.txt without a license: only the placeholder."
	@grep -qx 'Spacelift is not installed because the license is empty. Only a placeholder is installed.' $(BUILD)/notes-placeholder.txt
	@echo "  ok"

build:
	docker buildx build --platform linux/amd64 \
		--build-arg VERSION=$(VERSION) \
		--file deployer/Dockerfile \
		--tag $(DEPLOYER_IMAGE) \
		--load .

# Google's verification: install with /data-test and no license, run the
# tester, delete the app and check that nothing is left. The image must be
# pushed to a registry the cluster can pull from.
verify:
	mpdev verify --deployer=$(DEPLOYER_IMAGE)

# The same check on a new kind cluster with a local registry; needs kind and
# a login to gcr.io. CI runs this on every pull request.
verify-kind:
	deployer/test/kind-verify.sh $(DEPLOYER_IMAGE)

# The version always comes from Chart.yaml, never from VERSION: an image built
# with another version fails at install. To test, set REGISTRY to a test
# repository. The images are built without provenance and SBOM, so each tag is
# one image manifest and the annotation sits on the manifest Google reads.
release:
	@set -e; \
	version=$$(sed -n 's/^version: //p' $(CHART)/Chart.yaml); \
	track=$$(echo "$$version" | cut -d. -f1-2); \
	flags="--platform linux/amd64 --provenance=false --sbom=false --push \
		--annotation manifest:com.googleapis.cloudmarketplace.product.service.name=services/$(SERVICE_NAME)"; \
	test "$$(git describe --tags --exact-match 2>/dev/null)" = "$$version" \
		|| { echo "HEAD is not the release tag $$version"; exit 1; }; \
	test -z "$$(git status --porcelain)" || { echo "The working tree has changes"; exit 1; }; \
	set -x; \
	docker buildx build $$flags --build-arg VERSION=$$version \
		--file deployer/Dockerfile --tag $(REGISTRY)/deployer:$$version --tag $(REGISTRY)/deployer:$$track .; \
	docker buildx build $$flags \
		--file deployer/root/Dockerfile --tag $(REGISTRY):$$version --tag $(REGISTRY):$$track .; \
	set +x; \
	for image in $(REGISTRY)/deployer:$$version $(REGISTRY)/deployer:$$track $(REGISTRY):$$version $(REGISTRY):$$track; do \
		docker buildx imagetools inspect --raw $$image \
			| $(PYTHON) -c 'import json, sys; m = json.load(sys.stdin); sys.exit(m.get("mediaType") != "application/vnd.oci.image.manifest.v1+json" or (m.get("annotations") or {}).get("com.googleapis.cloudmarketplace.product.service.name") != "services/$(SERVICE_NAME)")' \
			|| { echo "$$image: not a single image manifest with the service name annotation"; exit 1; }; \
		echo "$$image: ok"; \
	done
