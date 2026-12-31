# Digest-pinned for reproducibility; this is fedora:43 as of 2026-07-26.
FEDORA_IMAGE := registry.fedoraproject.org/fedora@sha256:af06c24b2e90bef115bba80e428ac21466db8869ad544f3424b969513b67eeae
# quay.io rather than docker.io: Docker Hub rate-limits anonymous pulls,
# which bites on shared CI runner IPs. Digest-pinned for reproducibility;
# this is rockylinux:10 as of 2026-07-25.
ROCKY_IMAGE  := quay.io/rockylinux/rockylinux@sha256:827d37bc128288ccf160ee318bb3cb92d591164cb217e92f8bc61e3982ae1834

# netavark's nftables firewall rules fail on WSL2 kernels; they are not
# needed for these rootless test containers, so tell netavark to skip them
# there. Elsewhere (including CI runners, whose older netavark rejects the
# "none" backend) leave the default firewall driver alone.
IS_WSL := $(shell grep -qi microsoft /proc/version 2>/dev/null && echo 1)
ifeq ($(IS_WSL),1)
TMT := NETAVARK_FW=none tmt
else
TMT := tmt
endif

# `make fmt` and `make check-fmt` call mdtablefix directly. `--git` selects the
# Markdown files Git tracks and `--include-untracked` adds the untracked files
# Git does not ignore, so a new document is formatted before it is staged.
# Both modes need mdtablefix 0.6.1 or later.
MDLINT ?= markdownlint-cli2
MDTABLEFIX ?= mdtablefix
MDTABLEFIX_SELECT = --git --include-untracked
MDTABLEFIX_RULES = --wrap --renumber --breaks --ellipsis --fences

.PHONY: all rpms rpm-fedora-43 rpm-rocky-10 test test-fedora-43 test-rocky-10 unit interrogate lint clean fmt check-fmt yamllint actionlint

# The test targets share podman resources, so keep them ordered within a
# single make process. Cross-process safety does not rely on this: the
# tarball cache is checksum-gated, output is published atomically under a
# per-target lock, and clean takes the activity lock exclusively.
.NOTPARALLEL:

all: test

rpms: rpm-fedora-43 rpm-rocky-10

rpm-fedora-43:
	scripts/build-rpm.sh $(FEDORA_IMAGE) dist/fedora-43

rpm-rocky-10:
	scripts/build-rpm.sh $(ROCKY_IMAGE) dist/rocky-10

# Host-side tests for the build and clean scripts. No network, no container
# runtime: their curl, podman and publication-move seams are pointed at
# stubs. The fixed cases come first, then the bounded state-space sweep.
unit:
	scripts/tests/test-build-rpm.sh
	scripts/tests/model_check.py

# Test plans run sequentially, one podman container per plan. Both depend on
# unit, which make therefore runs exactly once per invocation — including for
# a single-target run such as the one CI uses.
test: test-fedora-43 test-rocky-10

test-fedora-43: unit rpm-fedora-43
	$(TMT) run -v --scratch --id fedora-43 plan --name /plans/fedora-43

test-rocky-10: unit rpm-rocky-10
	$(TMT) run -v --scratch --id rocky-10 plan --name /plans/rocky-10

# The repository's Python is the model checker under scripts/tests and the
# vendored uv helper, scripts/uv_gate.py.
# Interrogate scans each target recursively, subject to its default exclusions.
INTERROGATE_VERSION ?= 1.7.0
INTERROGATE_TARGETS ?= scripts
# Level 2 prints a MISSED row per undocumented definition, which the
# `interrogate` recipe below looks for: the rounded percentage alone can pass a
# lone gap.
INTERROGATE_FLAGS ?= -vv --fail-under 100
# Every uv call goes through the vendored helper, which cleans the environment,
# uses the global uv cache, runs offline first and goes online at most once. See
# https://github.com/leynos/shared-actions/tree/main/uv_gate for the contract.
# `scripts/uv_gate.py` is the shared-actions helper, vendored byte for byte, so
# update it by copying the canonical file, never by editing it here.
UV_GATE ?= python3 scripts/uv_gate.py
INTERROGATE ?= $(UV_GATE) tool --python 3.13 --from 'interrogate==$(INTERROGATE_VERSION)' -- interrogate

# Interrogate rounds its percentage to one decimal, so `--fail-under 100` alone
# can pass a lone gap in a large repository. This recipe also fails when `grep`
# finds a MISSED row in the report on standard output, which `-vv` or higher
# prints for each undocumented definition.
interrogate:
	@report="$$($(INTERROGATE) $(INTERROGATE_FLAGS) $(INTERROGATE_TARGETS))"; \
	  status=$$?; \
	  printf '%s\n' "$$report"; \
	  test "$$status" -eq 0 || exit "$$status"; \
	  if printf '%s\n' "$$report" | grep -q '| *MISSED *|'; then \
	    printf '%s\n' 'interrogate: undocumented definitions remain; see the MISSED rows above' >&2; \
	    exit 1; \
	  fi

lint: interrogate yamllint actionlint
	tmt lint

# Serialized against builds via .build/locks/activity.lock; keeps that lock
# directory so a waiting build cannot end up locking an unlinked inode.
clean:
	scripts/clean.sh

fmt: ## Format Markdown sources
	$(MDTABLEFIX) --in-place $(MDTABLEFIX_SELECT) $(MDTABLEFIX_RULES)
	$(MDLINT) --fix "**/*.md"

check-fmt: ## Verify Markdown formatting
	$(MDTABLEFIX) --check $(MDTABLEFIX_SELECT) $(MDTABLEFIX_RULES)

YAMLLINT ?= yamllint
ACTIONLINT ?= actionlint

# yamllint reads `.yamllint.yml`, which extends `.yamllint-estate.yml`, and
# resolves that path against the working directory, so it runs from the root.
yamllint: ## Lint every tracked YAML file strictly
	git ls-files -z '*.yml' '*.yaml' | xargs -0 -r $(YAMLLINT) --strict --

actionlint: ## Lint the GitHub Actions workflows, including their shell scripts
	$(ACTIONLINT)
