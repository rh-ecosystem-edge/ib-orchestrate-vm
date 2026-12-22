# Disable built-in rules
MAKEFLAGS += --no-builtin-rules

IMAGE_BASED_DIR = .
SNO_DIR = ./bip-orchestrate-vm

-include .config-override

# Define precache mode (partition or directory)
PRECACHE_MODE ?= partition

# Set to Disabled to disable IBU rollback (case sensitive)
IBU_ROLLBACK ?= Enabled

include network.env

default: help

.PHONY: check-ip-stack
check-ip-stack:
	@if [[ "$(IP_STACK)" != "v4" && "$(IP_STACK)" != "v6" && "$(IP_STACK)" != "v4v6" && "$(IP_STACK)" != "v6v4" ]]; then \
		echo "ERROR: Invalid IP_STACK=$(IP_STACK). Expected one of: v4, v6, v4v6, v6v4" >&2; \
		exit 1; \
	fi

.PHONY: checkenv
checkenv:
ifndef PULL_SECRET
	$(error PULL_SECRET must be defined)
endif

AGENT_CONFIG_TEMPLATE = agent-config-template.yaml

VIRSH_CONNECT ?= qemu:///system
virsh = sudo virsh --connect=$(VIRSH_CONNECT)

SEED_VM_NAME  ?= seed
SEED_DOMAIN ?= $(NET_SEED_DOMAIN)
IP_STACK ?= v4

# Cluster/service network defaults (override as needed)
CLUSTER_NETWORK_V4 ?= 10.128.0.0/14
CLUSTER_NETWORK_V6 ?= fd01::/48
CLUSTER_SVC_NETWORK_V4 ?= 172.30.0.0/16
CLUSTER_SVC_NETWORK_V6 ?= fd02::/112
CLUSTER_NETWORK_HOST_PREFIX_V4 ?= 23
CLUSTER_NETWORK_HOST_PREFIX_V6 ?= 64

SEED_VM_IP_V4  ?= 192.168.126.10
SEED_VM_IP_V6  ?= fd00:126::10
SEED_VERSION ?= 4.21.0
SEED_MAC ?= 52:54:00:ee:42:e1

TARGET_VM_NAME ?= target
TARGET_DOMAIN ?= $(NET_TARGET_DOMAIN)
TARGET_VM_IP_V4  ?= 192.168.127.99
TARGET_VM_IP_V6  ?= fd00:127::99
TARGET_VERSION ?= 4.20.0
TARGET_MAC ?= 52:54:00:fa:ba:da

UPGRADE_TIMEOUT ?= 30m

LIBVIRT_IMAGE_PATH := $(or ${LIBVIRT_IMAGE_PATH},/var/lib/libvirt/images)

CPU_CORE ?= 16
RAM_MB ?= 32768
DISK_GB ?= 140

# use this var to deploy the lifecycle-agent operator from an operator-sdk bundle image
LCA_OPERATOR_BUNDLE_IMAGE ?=
LCA_IMAGE ?= quay.io/openshift-kni/lifecycle-agent-operator:latest
LCA_GIT_REPO ?= https://github.com/openshift-kni/lifecycle-agent
LCA_GIT_BRANCH ?= main

# CI-only: commit SHA under test (presubmit maps PULL_PULL_SHA from lifecycle-agent).
CI_LCA_GIT_REF ?=
# CI-only: upstream PR number; fetch pull/N/head when CI_LCA_GIT_REF is not directly reachable (fork PRs).
CI_LCA_GIT_PULL ?=

# If CI_LCA_GIT_REF is set, use it to checkout lifecycle-agent, otherwise use LCA_GIT_BRANCH.
LCA_GIT_RAW_REF = $(or $(CI_LCA_GIT_REF),$(LCA_GIT_BRANCH))

# If CI_LCA_GIT_REF is set, use lifecycle-agent-ci, otherwise use lifecycle-agent.
LCA_CHECKOUT = $(if $(CI_LCA_GIT_REF),lifecycle-agent-ci,lifecycle-agent)

RELEASE_ARCH ?= x86_64
DEFAULT_RELEASE_IMAGE ?= quay.io/openshift-release-dev/ocp-release:$(RELEASE_VERSION)-$(RELEASE_ARCH)
SEED_RELEASE_IMAGE ?= $(DEFAULT_RELEASE_IMAGE)
TARGET_RELEASE_IMAGE ?= $(DEFAULT_RELEASE_IMAGE)
RECERT_IMAGE ?= quay.io/edge-infrastructure/recert:v0

SSH_KEY_DIR = $(SNO_DIR)/ssh-key
SSH_KEY_PUB_PATH = $(SSH_KEY_DIR)/key.pub
SSH_KEY_PRIV_PATH = $(SSH_KEY_DIR)/key
# SSH_KEY can be supplied by user
SSH_KEY ?= $(SSH_KEY_PUB_PATH)

SSH_FLAGS = -o IdentityFile=$(SSH_KEY_PRIV_PATH) \
 			-o UserKnownHostsFile=/dev/null \
 			-o StrictHostKeyChecking=no

STACK_PRIMARY_FAM = $(if $(filter v6 v6v4,$(IP_STACK)),V6,V4)
STACK_SECONDARY_FAM = $(if $(filter v4v6,$(IP_STACK)),V6,$(if $(filter v6v4,$(IP_STACK)),V4,))

HOST_IP ?= $(SEED_VM_IP_$(STACK_PRIMARY_FAM))
HOST_IP_SECONDARY ?= $(if $(STACK_SECONDARY_FAM),$(SEED_VM_IP_$(STACK_SECONDARY_FAM)),)
SSH_HOST = core@$(HOST_IP)

# Default cluster is seed cluster, you can change easily by setting CLUSTER=target on the command line
CLUSTER ?= $(SEED_VM_NAME)
SNO_KUBECONFIG ?= $(SNO_DIR)/workdir-$(CLUSTER)/auth/kubeconfig
oc = oc --kubeconfig $(SNO_KUBECONFIG)

$(SSH_KEY_PRIV_PATH):
	@echo "No private key $@ found, generating a private-public pair"
	@mkdir -p $(SSH_KEY_DIR)
	# -N "" means no password
	ssh-keygen -f $@ -N ""
	chmod 400 $@

$(SSH_KEY_PUB_PATH): $(SSH_KEY_PRIV_PATH)
	@if [ ! -e $(SSH_KEY_PUB_PATH) ]; then \
		echo "SSH private key found, but no public key found on $(SSH_KEY_PUB_PATH)"; \
		echo "Generating public SSH key using the private key $(SSH_KEY_PRIV_PATH) as a source"; \
		ssh-keygen -f $(SSH_KEY_PRIV_PATH) -q -y > $(SSH_KEY_PUB_PATH); \
	fi

.PHONY: bip-orchestrate-vm
bip-orchestrate-vm:
	@if [ -d $@ ]; then \
		git -C $@ pull ;\
	else \
		git clone https://github.com/rh-ecosystem-edge/bip-orchestrate-vm ;\
	fi

.PHONY: bip-orchestrate-vm-apply-patches
bip-orchestrate-vm-apply-patches: bip-orchestrate-vm
	@set -euo pipefail; \
	repo="$(SNO_DIR)"; \
	patch_dir="$$(realpath "$(IMAGE_BASED_DIR)/patches")"; \
	if [ ! -d "$$repo/.git" ]; then \
		echo "ERROR: $$repo is not a git repo; run 'make bip-orchestrate-vm' first" >&2; \
		exit 1; \
	fi; \
	# Always start from a clean upstream base, then re-apply patches. \
	if ls -1 "$$patch_dir"/*.patch >/dev/null 2>&1; then \
		echo "Applying patches from $$patch_dir to $$repo..."; \
		git -C "$$repo" am --3way --keep-cr --whitespace=nowarn "$$patch_dir"/*.patch; \
	else \
		echo "No patches found under $$patch_dir; skipping"; \
	fi

.PHONY: bip-orchestrate-vm-patched
bip-orchestrate-vm-patched: bip-orchestrate-vm-apply-patches

.PHONY: lifecycle-agent
# Checkout lifecycle-agent from LCA_GIT_BRANCH for local usage
lifecycle-agent:
	@if [ -d $@ ]; then \
		git -C $@ fetch origin "$(LCA_GIT_BRANCH)" && \
		git -C $@ checkout "$(LCA_GIT_BRANCH)" && \
		git -C $@ pull --ff-only origin "$(LCA_GIT_BRANCH)" && \
		git -C $@ submodule sync --recursive && \
		git -C $@ submodule update --init --recursive --remote; \
	else \
		git clone $(LCA_GIT_REPO) --branch $(LCA_GIT_BRANCH) lifecycle-agent && \
		git -C lifecycle-agent submodule sync --recursive && \
		git -C lifecycle-agent submodule update --init --recursive --remote; \
	fi

.PHONY: lifecycle-agent-ci
# Pin lifecycle-agent to CI_LCA_GIT_REF (set CI_LCA_GIT_PULL for fork PRs) for CI usage
lifecycle-agent-ci:
	@if [ ! -d lifecycle-agent/.git ]; then \
		git clone $(LCA_GIT_REPO) lifecycle-agent; \
	fi
	@git -C lifecycle-agent fetch origin --tags
	@test -n "$(CI_LCA_GIT_REF)" || { echo "CI_LCA_GIT_REF must be set" >&2; exit 1; }; \
	if ! git -C lifecycle-agent cat-file -e "$(CI_LCA_GIT_REF)^{commit}" 2>/dev/null; then \
		git -C lifecycle-agent fetch origin "$(CI_LCA_GIT_REF)" 2>/dev/null || true; \
	fi; \
	if ! git -C lifecycle-agent cat-file -e "$(CI_LCA_GIT_REF)^{commit}" 2>/dev/null; then \
		test -n "$(CI_LCA_GIT_PULL)" || { echo "CI_LCA_GIT_REF=$(CI_LCA_GIT_REF) not reachable; set CI_LCA_GIT_PULL for fork PRs" >&2; exit 1; }; \
		git -C lifecycle-agent fetch origin "pull/$(CI_LCA_GIT_PULL)/head:pr-$(CI_LCA_GIT_PULL)"; \
	fi; \
	if ! git -C lifecycle-agent checkout "$(CI_LCA_GIT_REF)" 2>/dev/null; then \
		test -n "$(CI_LCA_GIT_PULL)" || { echo "CI_LCA_GIT_REF=$(CI_LCA_GIT_REF) checkout failed; set CI_LCA_GIT_PULL" >&2; exit 1; }; \
		git -C lifecycle-agent fetch origin "pull/$(CI_LCA_GIT_PULL)/merge:pr-$(CI_LCA_GIT_PULL)-merge"; \
		git -C lifecycle-agent checkout "$(CI_LCA_GIT_REF)"; \
	fi
	@git -C lifecycle-agent submodule sync --recursive
	@git -C lifecycle-agent submodule update --init --recursive

## VM provision in a single step
.PHONY: seed
seed: seed-vm-create wait-for-seed seed-cluster-prepare ## Provision and prepare seed VM

.PHONY: target
target: target-vm-create wait-for-target target-cluster-prepare ## Provision and prepare target VM

## Seed image management
# make seed-image-create SEED_IMAGE=quay.io/whatever/ostmagic:seed
.PHONY: seed-image-create
seed-image-create: CLUSTER=$(SEED_VM_NAME)
seed-image-create: trigger-seed-image-create wait-seed-image-create ## Create seed image

.PHONY: trigger-seed-image-create
trigger-seed-image-create: CLUSTER=$(SEED_VM_NAME)
trigger-seed-image-create:
	@echo "Triggering seed image creation"
	@< seedgenerator.yaml \
		SEED_AUTH=$(shell echo '$(BACKUP_SECRET)' | base64 -w0) \
		SEED_IMAGE=$(SEED_IMAGE) \
		RECERT_IMAGE=$(RECERT_IMAGE) \
		envsubst | \
		  $(oc) apply -f -

.PHONY: wait-seed-image-create
wait-seed-image-create: CLUSTER=$(SEED_VM_NAME)
wait-seed-image-create:
	@echo "Waiting for seed image to be completed"; \
	until $(oc) wait --timeout 30m seedgenerator seedimage --for=condition=SeedGenCompleted=true; do \
		echo "Cluster not yet available. Trying again";\
		sleep 15; \
	done; echo

.PHONY: sno-upgrade
sno-upgrade: CLUSTER=$(TARGET_VM_NAME)
sno-upgrade: lca-stage-idle lca-wait-for-idle lca-stage-prep lca-wait-for-prep lca-stage-upgrade lca-wait-for-upgrade ## Upgrade using seed image		make sno-upgrade SEED_IMAGE=quay.io/whatever/ostmagic:seed SEED_VERSION=4.13.5
	@echo "Seed image restoration process complete"

## Seed VM management

.PHONY: seed-vm-create
seed-vm-create: VM_NAME=$(SEED_VM_NAME)
seed-vm-create: HOST_IP=$(SEED_VM_IP_$(STACK_PRIMARY_FAM))
seed-vm-create: RELEASE_VERSION=$(SEED_VERSION)
seed-vm-create: RELEASE_IMAGE=$(SEED_RELEASE_IMAGE)
seed-vm-create: MAC_ADDRESS=$(SEED_MAC)
seed-vm-create: BASE_DOMAIN=$(SEED_DOMAIN)
seed-vm-create: NET_NAME=$(NET_SEED_NAME)
seed-vm-create: NET_BRIDGE_NAME=$(NET_SEED_BRIDGE_NAME)
seed-vm-create: NET_MAC=$(NET_SEED_MAC)
seed-vm-create: NET_UUID=$(NET_SEED_UUID)
seed-vm-create: HOST_IP_V4=$(SEED_VM_IP_V4)
seed-vm-create: HOST_IP_V6=$(SEED_VM_IP_V6)
seed-vm-create: MACHINE_NETWORK_V4=$(NET_SEED_NETWORK_V4)
seed-vm-create: MACHINE_NETWORK_V6=$(NET_SEED_NETWORK_V6)
seed-vm-create: start-iso-abi ## Install seed SNO cluster

.PHONY: wait-for-seed
wait-for-seed: CLUSTER=$(SEED_VM_NAME)
wait-for-seed: RELEASE_VERSION=$(SEED_VERSION)
wait-for-seed: RELEASE_IMAGE=$(SEED_RELEASE_IMAGE)
wait-for-seed: wait-for-install-complete ## Wait for seed cluster to complete installation

.PHONY: seed-ssh
seed-ssh: HOST_IP=$(SEED_VM_IP_$(STACK_PRIMARY_FAM))
seed-ssh: ssh ## ssh into seed VM

.PHONY: seed-vm-backup
seed-vm-backup: VM_NAME=$(SEED_VM_NAME)
seed-vm-backup: VERSION=$(SEED_VERSION)
seed-vm-backup: vm-backup ## Make a copy of seed VM disk image (qcow2 file)

.PHONY: seed-vm-restore
seed-vm-restore: VM_NAME=$(SEED_VM_NAME)
seed-vm-restore: VERSION=$(SEED_VERSION)
seed-vm-restore: vm-restore ## Restore a copy of seed VM disk image (qcow2 file)

.PHONY: seed-vm-recert
seed-vm-recert: VM_NAME=$(SEED_VM_NAME)
seed-vm-recert: vm-recert ## Run recert to extend certificates in seed VM

.PHONY: seed-vm-remove
seed-vm-remove: VM_NAME=$(SEED_VM_NAME)
seed-vm-remove: vm-remove ## Remove the seed VM and the storage associated with it

.PHONY: seed-lifecycle-agent-deploy
seed-lifecycle-agent-deploy: CLUSTER=$(SEED_VM_NAME)
seed-lifecycle-agent-deploy: lifecycle-agent-deploy

.PHONY: seed-cluster-prepare
seed-cluster-prepare: seed-directory-varlibcontainers seed-oadp-deploy seed-lifecycle-agent-deploy ## Prepare seed VM cluster

.PHONY: seed-directory-varlibcontainers
seed-directory-varlibcontainers: CLUSTER=$(SEED_VM_NAME)
seed-directory-varlibcontainers: directory-varlibcontainers

.PHONY: seed-oadp-deploy
seed-oadp-deploy: CLUSTER=$(SEED_VM_NAME)
seed-oadp-deploy: oadp-deploy

.PHONY: generate-dnsmasq-site-policy-section.sh
generate-dnsmasq-site-policy-section.sh:
	curl -fsSLO https://raw.githubusercontent.com/$(shell echo $(LCA_GIT_REPO) | awk -F 'github.com/' '{print $$NF}')/$(LCA_GIT_RAW_REF)/hack/generate-dnsmasq-site-policy-section.sh
	chmod +x $@

.PHONY: dnsmasq-workaround
# dnsmasq workaround until https://github.com/openshift/assisted-service/pull/5658 is in assisted
dnsmasq-workaround: generate-dnsmasq-site-policy-section.sh
	./generate-dnsmasq-site-policy-section.sh --name $(SEED_VM_NAME) --domain $(NET_SEED_DOMAIN) --ip $(SEED_VM_IP_$(STACK_PRIMARY_FAM)) --mc | $(oc) apply -f -

.PHONY: vdu
vdu: ## Apply VDU profile to seed VM
	KUBECONFIG=$(SNO_KUBECONFIG) \
		$(IMAGE_BASED_DIR)/vdu-profile.sh

## Target VM management
.PHONY: target-vm-create
target-vm-create: VM_NAME=$(TARGET_VM_NAME)
target-vm-create: HOST_IP=$(TARGET_VM_IP_$(STACK_PRIMARY_FAM))
target-vm-create: RELEASE_VERSION=$(TARGET_VERSION)
target-vm-create: RELEASE_IMAGE=$(TARGET_RELEASE_IMAGE)
target-vm-create: MAC_ADDRESS=$(TARGET_MAC)
target-vm-create: BASE_DOMAIN=$(TARGET_DOMAIN)
target-vm-create: NET_NAME=$(NET_TARGET_NAME)
target-vm-create: NET_BRIDGE_NAME=$(NET_TARGET_BRIDGE_NAME)
target-vm-create: NET_MAC=$(NET_TARGET_MAC)
target-vm-create: NET_UUID=$(NET_TARGET_UUID)
target-vm-create: HOST_IP_V4=$(TARGET_VM_IP_V4)
target-vm-create: HOST_IP_V6=$(TARGET_VM_IP_V6)
target-vm-create: MACHINE_NETWORK_V4=$(NET_TARGET_NETWORK_V4)
target-vm-create: MACHINE_NETWORK_V6=$(NET_TARGET_NETWORK_V6)
target-vm-create: start-iso-abi ## Install target SNO cluster

.PHONY: wait-for-target
wait-for-target: CLUSTER=$(TARGET_VM_NAME)
wait-for-target: RELEASE_VERSION=$(TARGET_VERSION)
wait-for-target: RELEASE_IMAGE=$(TARGET_RELEASE_IMAGE)
wait-for-target: wait-for-install-complete ## Wait for target cluster to complete installation

.PHONY: target-ssh
target-ssh: HOST_IP=$(TARGET_VM_IP_$(STACK_PRIMARY_FAM))
target-ssh: ssh ## ssh into target VM

.PHONY: target-vm-backup
target-vm-backup: VM_NAME=$(TARGET_VM_NAME)
target-vm-backup: VERSION=$(TARGET_VERSION)
target-vm-backup: vm-backup ## Make a copy of target VM disk image (qcow2 file)

.PHONY: target-vm-recert
target-vm-recert: VM_NAME=$(TARGET_VM_NAME)
target-vm-recert: vm-recert ## Run recert to extend certificates in target VM

.PHONY: target-vm-restore
target-vm-restore: VM_NAME=$(TARGET_VM_NAME)
target-vm-restore: VERSION=$(TARGET_VERSION)
target-vm-restore: vm-restore ## Restore a copy of target VM disk image (qcow2 file)

.PHONY: target-vm-remove
target-vm-remove: VM_NAME=$(TARGET_VM_NAME)
target-vm-remove: vm-remove ## Remove the target VM and the storage associated with it

.PHONY: target-lifecycle-agent-deploy
target-lifecycle-agent-deploy: CLUSTER=$(TARGET_VM_NAME)
target-lifecycle-agent-deploy: lifecycle-agent-deploy

.PHONY: target-cluster-prepare
target-cluster-prepare: CLUSTER=$(TARGET_VM_NAME)
target-cluster-prepare: LCA_OPERATOR_BUNDLE_IMAGE=$(TARGET_LCA_REF)
target-cluster-prepare: target-directory-varlibcontainers target-oadp-deploy target-lifecycle-agent-deploy ## Prepare target VM cluster

.PHONY: target-directory-varlibcontainers
target-directory-varlibcontainers: CLUSTER=$(TARGET_VM_NAME)
target-directory-varlibcontainers: directory-varlibcontainers

.PHONY: target-oadp-deploy
target-oadp-deploy: CLUSTER=$(TARGET_VM_NAME)
target-oadp-deploy: oadp-deploy

# OADP FBC (File-Based Catalog) configuration for pre-GA builds
# Set OADP_FBC_IMAGE to use pre-GA builds instead of official catalog
# Example: OADP_FBC_IMAGE=quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc:oadp-1.6__v4.22__oadp-rhel9-operator
OADP_FBC_IMAGE ?=
OADP_ART_PULL_SECRET ?=

.PHONY: oadp-deploy
oadp-deploy: ## Deploy OADP operator (use OADP_FBC_IMAGE for pre-GA builds)
ifdef OADP_FBC_IMAGE
	@echo "Deploying OADP from FBC: $(OADP_FBC_IMAGE)"
	$(MAKE) oadp-deploy-fbc
else
	@echo "Deploying OADP from official catalog"
	$(MAKE) oadp-deploy-official
endif

.PHONY: oadp-deploy-official
oadp-deploy-official:
	$(oc) apply -f oadp-operator.yaml
	@echo "Waiting for deployment openshift-adp-controller-manager to be available"; \
	until $(oc) wait deployment -n openshift-adp openshift-adp-controller-manager --for=condition=available=true --timeout=10m; do \
		echo -n .;\
		sleep 5; \
	done; echo

.PHONY: oadp-deploy-fbc
oadp-deploy-fbc:
ifndef OADP_FBC_IMAGE
	$(error OADP_FBC_IMAGE must be set for FBC deployment. Example: OADP_FBC_IMAGE=quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc:oadp-1.6__v4.22__oadp-rhel9-operator)
endif
	@echo "Step 1: Creating CatalogSource with FBC image"
	@OADP_FBC_IMAGE=$(OADP_FBC_IMAGE) envsubst < oadp-operator-fbc.yaml | $(oc) apply -f -
	@echo "Step 2: Creating art-images-share pull secret (if provided)"
ifdef OADP_ART_PULL_SECRET
	$(MAKE) oadp-create-art-secret
else
	@echo "WARNING: OADP_ART_PULL_SECRET not set. Set it if images fail to pull from art-images-share"
	@echo "Get access: https://rover.redhat.com/groups/group/art-images-share"
endif
	@echo "Step 3: Applying ImageDigestMirrorSet (IDMS)"
	@echo "NOTE: IDMS requires MachineConfig update and node reboot"
	@# Generate a stable IDMS name from the FBC image tag
	@FBC_HASH=$$(echo "$(OADP_FBC_IMAGE)" | sha256sum | cut -c1-8); \
	IDMS_NAME="oadp-images-mirror-$$FBC_HASH"; \
	echo "Using IDMS name: $$IDMS_NAME (based on FBC image)"; \
	if $(oc) get imagedigestmirrorset "$$IDMS_NAME" 2>/dev/null; then \
		echo "IDMS $$IDMS_NAME already exists, skipping..."; \
	else \
		echo "Creating new IDMS $$IDMS_NAME"; \
		sed "s/name: oadp-images-mirror-set/name: $$IDMS_NAME/" oadp-idms-template.yaml | $(oc) apply -f -; \
		echo "Cleaning up old OADP IDMS if any..."; \
		for old_idms in $$($(oc) get imagedigestmirrorset -o name | grep 'imagedigestmirrorset.config.openshift.io/oadp-images-mirror-' | grep -v "$$IDMS_NAME"); do \
			echo "Deleting old IDMS: $$old_idms"; \
			$(oc) delete "$$old_idms" || true; \
		done; \
		echo "Waiting for MachineConfigPool to update (this may take several minutes)..."; \
		until $(oc) wait mcp master --for=condition=updated=true --timeout=20m 2>/dev/null; do \
			echo -n .; sleep 10; \
		done; echo; \
	fi
	@echo "Step 4: Waiting for OADP operator deployment"
	@until $(oc) wait deployment -n openshift-adp openshift-adp-controller-manager --for=condition=available=true --timeout=10m 2>/dev/null; do \
		echo -n .;\
		sleep 5; \
	done; echo
	@echo "OADP FBC deployment complete"

.PHONY: oadp-create-art-secret
oadp-create-art-secret:
ifndef OADP_ART_PULL_SECRET
	$(error OADP_ART_PULL_SECRET must be set. Get access at https://rover.redhat.com/groups/group/art-images-share)
endif
	@echo "Creating art-images-share pull secret in openshift-marketplace"
	@echo '$(OADP_ART_PULL_SECRET)' | $(oc) create secret generic art-images-share-pull-secret \
		-n openshift-marketplace \
		--from-file=.dockerconfigjson=/dev/stdin \
		--type=kubernetes.io/dockerconfigjson \
		--dry-run=client -o yaml | $(oc) apply -f -
	@echo "Linking secret to default service account"
	@$(oc) secrets link default art-images-share-pull-secret -n openshift-marketplace --for=pull || true

.PHONY: oadp-discover-images
oadp-discover-images: ## Discover images from OADP FBC and generate IDMS (requires opm, jq)
ifndef OADP_FBC_IMAGE
	$(error OADP_FBC_IMAGE must be set. Example: OADP_FBC_IMAGE=quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc:oadp-1.6__v4.22__oadp-rhel9-operator)
endif
	./discover-oadp-images.sh $(OADP_FBC_IMAGE)

.PHONY: oadp-remove
oadp-remove: ## Remove OADP operator and related resources
	@echo "Removing OADP subscription and operator"
	-$(oc) delete subscription openshift-adp -n openshift-adp
	-$(oc) delete csv -n openshift-adp -l operators.coreos.com/redhat-oadp-operator.openshift-adp
	-$(oc) delete operatorgroup openshift-adp -n openshift-adp
	-$(oc) delete namespace openshift-adp
	-$(oc) delete catalogsource oadp-fbc-catalog -n openshift-marketplace
	@echo "Removing all OADP IDMS (including versioned ones)"
	-for idms in $$($(oc) get imagedigestmirrorset -o name | grep 'imagedigestmirrorset.config.openshift.io/oadp-images-mirror-'); do \
		echo "Deleting $$idms"; \
		$(oc) delete "$$idms" || true; \
	done
	@echo "Removing art-images-share pull secret"
	-$(oc) secrets unlink default art-images-share-pull-secret -n openshift-marketplace --for=pull 2>/dev/null || true
	-$(oc) delete secret art-images-share-pull-secret -n openshift-marketplace
	@echo "OADP removal complete"

## Extra
.PHONY: lca-logs
lca-logs: CLUSTER=$(TARGET_VM_NAME)
lca-logs: ## Tail through LifeCycle Agent logs	make lca-logs CLUSTER=seed
	$(oc) logs -f -c manager -n openshift-lifecycle-agent -l app.kubernetes.io/component=lifecycle-agent

start-iso-abi: checkenv check-ip-stack bip-orchestrate-vm-patched check-old-net network
	if [[ "$(PRECACHE_MODE)" == "partition" ]]; then \
		cp 98_varlibcontainers_as_partition.yaml $(SNO_DIR)/manifests; \
	fi
	@VM_NAME="$(VM_NAME)" \
	HOST_MAC="$(MAC_ADDRESS)" \
	IP_STACK="$(IP_STACK)" \
	HOST_IP_V4="$(HOST_IP_V4)" \
	HOST_IP_V6="$(HOST_IP_V6)" \
	MACHINE_NETWORK_V4="$(MACHINE_NETWORK_V4)" \
	MACHINE_NETWORK_V6="$(MACHINE_NETWORK_V6)" \
	python3 $(IMAGE_BASED_DIR)/scripts/render-agent-config.py > $(shell pwd)/agent-config-$(VM_NAME).yaml
	make -C $(SNO_DIR) $@ \
		VM_NAME=$(VM_NAME) \
		IP_STACK=$(IP_STACK) \
		HOST_IP_V4=$(HOST_IP_V4) \
		HOST_IP_V6=$(HOST_IP_V6) \
		MACHINE_NETWORK_V4=$(MACHINE_NETWORK_V4) \
		MACHINE_NETWORK_V6=$(MACHINE_NETWORK_V6) \
		CLUSTER_NETWORK_V4=$(CLUSTER_NETWORK_V4) \
		CLUSTER_NETWORK_V6=$(CLUSTER_NETWORK_V6) \
		CLUSTER_SVC_NETWORK_V4=$(CLUSTER_SVC_NETWORK_V4) \
		CLUSTER_SVC_NETWORK_V6=$(CLUSTER_SVC_NETWORK_V6) \
		CLUSTER_NETWORK_HOST_PREFIX_V4=$(CLUSTER_NETWORK_HOST_PREFIX_V4) \
		CLUSTER_NETWORK_HOST_PREFIX_V6=$(CLUSTER_NETWORK_HOST_PREFIX_V6) \
		CLUSTER_NAME=$(VM_NAME) \
		HOST_MAC=$(MAC_ADDRESS) \
		AGENT_CONFIG=$(shell pwd)/agent-config-$(VM_NAME).yaml \
		INSTALLER_WORKDIR=workdir-$(VM_NAME) \
		RELEASE_VERSION=$(RELEASE_VERSION) \
		RELEASE_IMAGE=$(RELEASE_IMAGE) \
		CPU_CORE=$(CPU_CORE) \
		DISK_GB=$(DISK_GB) \
		RELEASE_ARCH=$(RELEASE_ARCH) \
		RAM_MB=$(RAM_MB) \
		BASE_DOMAIN=$(BASE_DOMAIN) \
		NET_NAME=$(NET_NAME) \
		NET_BRIDGE_NAME=$(NET_BRIDGE_NAME) \
		NET_UUID=$(NET_UUID) \
		NET_MAC=$(NET_MAC)
	if [[ "$(PRECACHE_MODE)" == "partition" ]]; then \
		rm $(SNO_DIR)/manifests/98_varlibcontainers_as_partition.yaml; \
	fi

# Network used for the seed VM
seed-network: NET_NAME=$(NET_SEED_NAME)
seed-network: NET_UUID=$(NET_SEED_UUID)
seed-network: NET_BRIDGE_NAME=$(NET_SEED_BRIDGE_NAME)
seed-network: NET_MAC=$(NET_SEED_MAC)
seed-network: MACHINE_NETWORK_V4=$(NET_SEED_NETWORK_V4)
seed-network: MACHINE_NETWORK_V6=$(NET_SEED_NETWORK_V6)
seed-network: BASE_DOMAIN=$(NET_SEED_DOMAIN)
seed-network: network

# Network used for the targets (target and ibi)
target-network: NET_NAME=$(NET_TARGET_NAME)
target-network: NET_UUID=$(NET_TARGET_UUID)
target-network: NET_BRIDGE_NAME=$(NET_TARGET_BRIDGE_NAME)
target-network: NET_MAC=$(NET_TARGET_MAC)
target-network: MACHINE_NETWORK_V4=$(NET_TARGET_NETWORK_V4)
target-network: MACHINE_NETWORK_V6=$(NET_TARGET_NETWORK_V6)
target-network: BASE_DOMAIN=$(NET_TARGET_DOMAIN)
target-network: network

# Call network creation in bip-orchestrate-vm repo
network: check-old-net
network: bip-orchestrate-vm-patched
	make -C $(SNO_DIR) $@ \
		NET_NAME=$(NET_NAME) \
		NET_UUID=$(NET_UUID) \
		NET_BRIDGE_NAME=$(NET_BRIDGE_NAME) \
		NET_MAC=$(NET_MAC) \
		IP_STACK=$(IP_STACK) \
		MACHINE_NETWORK_V4=$(MACHINE_NETWORK_V4) \
		MACHINE_NETWORK_V6=$(MACHINE_NETWORK_V6) \
		BASE_DOMAIN=$(BASE_DOMAIN)

# Every cluster runs an image-pruner job at 00:00 UTC. On a cluster that is still installing
# at that time the job fails, because openshift-apiserver is not serving yet. image-registry
# then stays Degraded (ImagePrunerJobFailed) until the next run a day later, and the install
# never completes. Deleting the failed job clears the condition, and a new cluster has
# nothing to prune anyway.
failed_image_pruner_jobs = $(oc) -n openshift-image-registry get jobs -l created-by=image-pruner \
	-o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Failed")].status}{"\n"}{end}' 2>/dev/null \
	| awk '$$2 == "True" {print $$1}'

.PHONY: wait-for-cluster-available
wait-for-cluster-available:
	echo "Waiting for installation to complete"
	@until [ "$$($(oc) get clusterversion -o jsonpath='{.items[*].status.conditions[?(@.type=="Available")].status}')" == "True" ]; do \
			for job in $$($(failed_image_pruner_jobs)); do \
				$(oc) -n openshift-image-registry delete job "$$job" || true; \
			done; \
			echo -n .; sleep 10; \
	done; \
	echo " DONE"

# ClusterVersion turns Available while operators are still rolling out. openshift-install also
# waits for them to settle, so nothing is deployed on the cluster too early. Pass RELEASE_IMAGE,
# or bip-orchestrate-vm uses the installer of an old release that does not check this. This only
# works for agent-based installs, so IBI uses wait-for-cluster-available.
# The installer prints the kubeadmin password, and CI removes a whole log that contains one.
.PHONY: wait-for-install-complete
wait-for-install-complete: wait-for-cluster-available
	@test -n "$(RELEASE_IMAGE)" || { echo "RELEASE_IMAGE is not set, use wait-for-seed or wait-for-target"; exit 1; }
	@set -o pipefail; \
	make -C $(SNO_DIR) abi-wait-complete \
		INSTALLER_WORKDIR=workdir-$(CLUSTER) \
		RELEASE_IMAGE=$(RELEASE_IMAGE) 2>&1 \
		| sed -u -E 's/(and password: [^A-Za-z0-9]*)[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){3}/\1REDACTED/'

.PHONY: credentials/backup-secret.json
credentials/backup-secret.json:
	@test '$(BACKUP_SECRET)' || { echo "BACKUP_SECRET must be defined"; exit 1; }
	@mkdir -p credentials
	@echo '$(BACKUP_SECRET)' > credentials/backup-secret.json

.PHONY: credentials/pull-secret.json
credentials/pull-secret.json:
	@test '$(PULL_SECRET)' || { echo "PULL_SECRET must be defined"; exit 1; }
	@mkdir -p credentials
	@echo '$(PULL_SECRET)' > credentials/pull-secret.json

.PHONY: lifecycle-agent-deploy
lifecycle-agent-deploy: $(LCA_CHECKOUT)
	@export KUBECONFIG=$$(realpath $(SNO_KUBECONFIG)); \
	if [ -n "$(LCA_OPERATOR_BUNDLE_IMAGE)" ]; then \
		mkdir -p lifecycle-agent/bin; \
		make -C lifecycle-agent operator-sdk; \
		echo "lifecycle-agent checkout: $$(git -C lifecycle-agent rev-parse HEAD)"; \
		BUNDLE_IMG=$(LCA_OPERATOR_BUNDLE_IMAGE) \
			make -C lifecycle-agent bundle-run ;\
	else \
		IMG=$(LCA_IMAGE) \
			make -C lifecycle-agent install deploy ;\
		echo "Waiting for deployment lifecycle-agent-controller-manager to be available"; \
		until $(oc) wait deployment -n openshift-lifecycle-agent lifecycle-agent-controller-manager --for=condition=available=true; do \
			echo -n . ;\
			sleep 5 ;\
		done ;\
		echo ;\
	fi

.PHONY: lca-stage-idle
lca-stage-idle: CLUSTER=$(TARGET_VM_NAME)
lca-stage-idle: credentials/backup-secret.json
	# DISABLE_IBU_ROLLBACK
	$(oc) create secret generic seed-pull-secret -n openshift-lifecycle-agent --from-file=.dockerconfigjson=credentials/backup-secret.json \
		--type=kubernetes.io/dockerconfigjson --dry-run=client -oyaml \
		| $(oc) apply -f -
	SEED_VERSION=$(SEED_VERSION) SEED_IMAGE=$(SEED_IMAGE) IBU_ROLLBACK=$(IBU_ROLLBACK) envsubst < imagebasedupgrade.yaml | $(oc) apply -f -

.PHONY: lca-wait-for-idle
lca-wait-for-idle: CLUSTER=$(TARGET_VM_NAME)
lca-wait-for-idle:
	$(oc) wait --timeout=10m --for=condition=Idle=true ibu upgrade

.PHONY: lca-stage-prep
lca-stage-prep: CLUSTER=$(TARGET_VM_NAME)
lca-stage-prep:
	$(oc) patch --type=json ibu upgrade --type merge -p '{"spec": { "stage": "Prep"}}'

.PHONY: lca-wait-for-prep
lca-wait-for-prep: CLUSTER=$(TARGET_VM_NAME)
lca-wait-for-prep:
	$(oc) wait --timeout=30m --for=condition=PrepCompleted=true ibu upgrade

.PHONY: lca-stage-upgrade
lca-stage-upgrade: CLUSTER=$(TARGET_VM_NAME)
lca-stage-upgrade:
	$(oc) patch --type=json ibu upgrade --type merge -p '{"spec": { "stage": "Upgrade"}}'

.PHONY: lca-wait-for-upgrade
lca-wait-for-upgrade: CLUSTER=$(TARGET_VM_NAME)
lca-wait-for-upgrade:
	$(oc) wait --timeout=$(UPGRADE_TIMEOUT) --for=condition=UpgradeCompleted=true ibu upgrade

.PHONY: ssh
ssh: $(SSH_KEY_PRIV_PATH)
	ssh $(SSH_FLAGS) $(SSH_HOST)

.PHONY: directory-varlibcontainers
directory-varlibcontainers:
	if [[ "$(PRECACHE_MODE)" == "directory" ]]; then \
		$(oc) apply -f ostree-var-lib-containers-machineconfig.yaml; \
		echo "Waiting for 98-var-lib-containers to be present in running rendered-master MachineConfig"; \
		until $(oc) get mcp master -ojson | jq -r .status.configuration.source[].name | grep -xq 98-var-lib-containers; do \
			echo -n .;\
			sleep 30; \
		done; echo; \
		$(oc) wait --timeout=20m --for=condition=updated=true mcp master; \
	fi

.PHONY: vm-backup
vm-backup:
	scp $(SSH_FLAGS) recert_script.sh core@$(VM_NAME):/var/tmp
	ssh $(SSH_FLAGS) core@$(VM_NAME) sudo RECERT_IMAGE=$(RECERT_IMAGE) /var/tmp/recert_script.sh backup
	$(virsh) shutdown $(VM_NAME)
	@until $(virsh) domstate $(VM_NAME) | grep -qx 'shut off' ; do echo -n . ; sleep 5; done; echo
	sudo cp "$(LIBVIRT_IMAGE_PATH)/$(VM_NAME).qcow2" "$(LIBVIRT_IMAGE_PATH)/$(VM_NAME)-$(VERSION)-$(PRECACHE_MODE)-backup.qcow2"
	$(virsh) start $(VM_NAME)

.PHONY: vm-restore
vm-restore:
	-$(virsh) destroy $(VM_NAME)
	@until $(virsh) domstate $(VM_NAME) | grep -qx 'shut off' ; do echo -n . ; sleep 5; done; echo
	sudo cp "$(LIBVIRT_IMAGE_PATH)/$(VM_NAME)-$(VERSION)-$(PRECACHE_MODE)-backup.qcow2" "$(LIBVIRT_IMAGE_PATH)/$(VM_NAME).qcow2"
	$(virsh) start $(VM_NAME)

.PHONY: vm-recert
vm-recert: CLUSTER=$(VM_NAME)
vm-recert:
	echo "Waiting for $(VM_NAME) to start"
	@until ssh $(SSH_FLAGS) core@$(VM_NAME) true; do sleep 5; echo -n .; done
	ssh $(SSH_FLAGS) core@$(VM_NAME) sudo RECERT_IMAGE=$(RECERT_IMAGE) /var/tmp/recert_script.sh recert
	echo "Waiting for openshift to start"
	@until [ "$$($(oc) get clusterversion -o jsonpath='{.items[*].status.conditions[?(@.type=="Available")].status}')" == "True" ]; do \
			echo -n .; sleep 10; \
	done; \
	echo " DONE"

.PHONY: vm-remove
vm-remove:
	echo "Destroying and unregistering $(VM_NAME)"
	-$(virsh) destroy $(VM_NAME)
	-$(virsh) undefine $(VM_NAME) --remove-all-storage

# Delete check-old-net and clean-old-net targets after some time, when everyone has already switched to the new networks
.PHONY: check-old-net
check-old-net:
	@if $(virsh) net-dumpxml test-net 2> /dev/null | grep -q "<uuid>a29bce40-ce15-43c8-9142-fd0a3cc37f9a</uuid>"; then \
		echo ERROR; \
		echo Old test-net network found; \
		echo; \
		echo In order to work with the new network names you need to delete the existing VMs attached to that network, and then the network:; \
		echo You can do this by running; \
		echo "   make clean-old-net"; \
		echo; \
		echo; \
		false; \
	fi

.PHONY: clean-old-net
clean-old-net: seed-vm-remove target-vm-remove
	make -C $(SNO_DIR) destroy-libvirt-net NET_NAME=test-net

.PHONY: clean-libvirt
clean-libvirt:
	-for host in $(SEED_VM_NAME) $(TARGET_VM_NAME) $(IBI_VM_NAME); do \
		$(virsh) destroy $$host; \
		$(virsh) undefine --remove-all-storage $$host; \
	done
	-for net in test-net $(NET_SEED_NAME) $(NET_TARGET_NAME); do \
		make -C $(SNO_DIR) destroy-libvirt-net NET_NAME=$$net; \
	done

.PHONY: clean-all
clean-all: clean-libvirt
	-rm -fr $(SNO_DIR) lifecycle-agent ibi-iso-work-dir bin ibi-certs kubeconfig.ibi credentials

.PHONY: help
help:
	@gawk -vG=$$(tput setaf 6) -vR=$$(tput sgr0) ' \
		match($$0,"^(([^:]*[^ :]) *:)?([^#]*)## (.*)",a) { \
			if (a[2]!="") {printf "%s%-30s%s %s\n",G,a[2],R,a[4];next}\
			if (a[3]=="") {print a[4];next}\
			printf "\n%-30s %s\n","",a[4]\
		}\
	' $(MAKEFILE_LIST)

include Makefile.ibi
include ipc/Makefile
