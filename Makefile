IMAGE   := homelab-ansible
DOCKER  := scripts/run-ansible.sh --no-ssh $(IMAGE)
ANSIBLE := scripts/run-ansible.sh $(IMAGE)
TOFU    := scripts/run-tofu.sh $(IMAGE)
STACK   ?= cloudflare

.PHONY: build ping bootstrap bootstrap-runner check run playbook lint test vault edit-vault view-vault edit-reminders view-reminders edit-adguard view-adguard adguard-diff adguard-pull gitops-status gitops-logs gitops-sync gitops-check reminders-status tofu-fmt tofu-validate tofu-init tofu-plan tofu-apply tofu explain

## Build the Ansible Docker image
build:
	docker build -t $(IMAGE) .

## Test connectivity — ansible all -m ping
ping: build
	$(ANSIBLE) ansible all -m ping

## First-time setup: create the ansible user on the server.
## Usage: make bootstrap REMOTE_USER=youruser [PRIVATE_KEY=~/.ssh/yourkey]
## Without PRIVATE_KEY, falls back to password auth (--ask-pass).
bootstrap: build
	$(ANSIBLE) ansible-playbook playbooks/bootstrap.yml \
	  -u $(REMOTE_USER) --ask-become-pass \
	  $(if $(PRIVATE_KEY),--private-key=$(PRIVATE_KEY),--ask-pass)

## Dry-run: show what would change without applying
check: build
	$(ANSIBLE) ansible-playbook site.yml --check --diff

## Apply all playbooks
run: build
	$(ANSIBLE) ansible-playbook site.yml

## Run a single playbook. Usage: make playbook PLAYBOOK=playbooks/foo.yml [ARGS=--ask-vault-pass]
playbook: build
	$(ANSIBLE) ansible-playbook $(PLAYBOOK) $(ARGS)

## Lint the repo with ansible-lint and OpenTofu validation (same checks as CI)
lint: build tofu-validate
	$(DOCKER) ansible-lint

## Format all OpenTofu files in place
tofu-fmt: build
	$(DOCKER) tofu fmt -recursive tofu

## Check OpenTofu formatting and validate every stack (no remote state needed)
tofu-validate: build
	$(DOCKER) bash -euo pipefail -c '\
	  [ -d tofu ] || exit 0; \
	  export TF_VAR_state_encryption_passphrase="validate-only-not-a-real-passphrase"; \
	  tofu fmt -check -recursive -diff tofu; \
	  for dir in tofu/*/; do \
	    [ -d "$$dir" ] || continue; \
	    echo "==> Validating $$dir"; \
	    TF_DATA_DIR="/tmp/tofu-validate/$$(basename "$$dir")" tofu -chdir="$$dir" init -backend=false -input=false -no-color >/dev/null; \
	    TF_DATA_DIR="/tmp/tofu-validate/$$(basename "$$dir")" tofu -chdir="$$dir" validate -no-color; \
	  done'

## Initialize an OpenTofu stack against encrypted B2 remote state. Usage: make tofu-init [STACK=cloudflare]
tofu-init: build
	$(TOFU) $(STACK) init

## Plan OpenTofu changes for a stack. Usage: make tofu-plan [STACK=cloudflare]
tofu-plan: build
	$(TOFU) $(STACK) plan

## Apply OpenTofu changes for a stack. Usage: make tofu-apply [STACK=cloudflare]
tofu-apply: build
	$(TOFU) $(STACK) apply

## Run an arbitrary OpenTofu command. Usage: make tofu [STACK=cloudflare] CMD="state list"
tofu: build
	$(TOFU) $(STACK) $(CMD)

## Run all tests: lint, then the knowledge store checks on the server over ssh.
## scripts/zfs-scrub-test.sh is not included: it runs as root on the server and
## creates a scratch pool, so run it by hand.
test: lint
	scripts/knowledge-store-test.sh

## Run ansible-vault commands. Usage: make vault CMD="create group_vars/homelab_vault.yml"
vault: build
	$(DOCKER) ansible-vault $(CMD)

## Edit group_vars/homelab/vault.yml in $EDITOR (decrypts and re-encrypts)
edit-vault: build
	$(DOCKER) ansible-vault edit group_vars/homelab/vault.yml

## Print the decrypted group_vars/homelab/vault.yml (read-only)
view-vault: build
	$(DOCKER) ansible-vault view group_vars/homelab/vault.yml

## Edit group_vars/homelab/reminders.yml in $EDITOR (decrypts and re-encrypts)
edit-reminders: build
	$(DOCKER) ansible-vault edit group_vars/homelab/reminders.yml

## Print the decrypted group_vars/homelab/reminders.yml (read-only)
view-reminders: build
	$(DOCKER) ansible-vault view group_vars/homelab/reminders.yml

## Edit encrypted playbooks/files/adguard/AdGuardHome.yaml in $EDITOR
edit-adguard: build
	$(DOCKER) ansible-vault edit playbooks/files/adguard/AdGuardHome.yaml

## Print the decrypted AdGuard Home config (read-only)
view-adguard: build
	$(DOCKER) ansible-vault view playbooks/files/adguard/AdGuardHome.yaml

## Show plaintext diff between live AdGuard Home config on homeserver and repo
adguard-diff: build
	$(ANSIBLE) python3 scripts/adguard-config.py diff

## Pull live AdGuard Home config from homeserver and vault-encrypt it into the repo
adguard-pull: build
	$(ANSIBLE) python3 scripts/adguard-config.py pull

## One-time setup: deploy GitOps reconciler and register private runner on jofrb/homelab-deploy
bootstrap-runner: build
	@TOKEN="$$(gh api -X POST repos/jofrb/homelab-deploy/actions/runners/registration-token --jq .token)" && \
	$(ANSIBLE) ansible-playbook playbooks/gitops.yml playbooks/github-runner.yml -e "github_runner_reg_token=$$TOKEN"

## Show GitOps reconciler status on homeserver
gitops-status: build
	$(ANSIBLE) ansible homeserver -b -m ansible.builtin.command -a "/usr/local/bin/ansible-gitops --status"

## Print the last GitOps run log from homeserver
gitops-logs: build
	$(ANSIBLE) ansible homeserver -b -m ansible.builtin.command -a "cat /var/lib/ansible-gitops/last-run.log"

## Trigger an immediate GitOps sync of origin/main on homeserver
gitops-sync: build
	$(ANSIBLE) ansible homeserver -b -m ansible.builtin.command -a "/usr/local/bin/ansible-gitops --force"

## Run a GitOps drift check (--check --diff) on homeserver
gitops-check: build
	$(ANSIBLE) ansible homeserver -b -m ansible.builtin.command -a "/usr/local/bin/ansible-gitops --check"

## Show scheduled reminders and next alert dates on homeserver
reminders-status: build
	$(ANSIBLE) ansible homeserver -b -m ansible.builtin.command -a "/usr/local/bin/homelab-reminders --status"

## Show all available make targets with descriptions
explain:
	@echo ""
	@echo "Usage: make <target>"
	@echo ""
	@echo "  build                       Build the Ansible Docker image (auto-runs before other targets)"
	@echo "  ping                        Test SSH connectivity to all hosts (ansible all -m ping)"
	@echo "  bootstrap REMOTE_USER=      First-time setup: create the ansible user on the server"
	@echo "  check                       Dry-run: show what would change without applying anything"
	@echo "  run                         Apply all playbooks (site.yml)"
	@echo "  playbook PLAYBOOK=path.yml  Run a single playbook (optional: ARGS=...)"
	@echo "  lint                        Run ansible-lint and OpenTofu validate (same checks as CI)"
	@echo "  tofu-fmt                    Format all OpenTofu files under tofu/"
	@echo "  tofu-validate               Check OpenTofu formatting and validate all stacks"
	@echo "  tofu-init [STACK=cloudflare]  Initialize OpenTofu stack with encrypted B2 backend"
	@echo "  tofu-plan [STACK=cloudflare]  Preview OpenTofu changes for a stack"
	@echo "  tofu-apply [STACK=cloudflare] Apply OpenTofu changes for a stack"
	@echo "  tofu CMD='...' [STACK=...]  Run an arbitrary OpenTofu command"
	@echo "  test                        Run lint and the knowledge store checks on the server"
	@echo "  vault CMD='...'             Run an ansible-vault command"
	@echo "  edit-vault                  Edit group_vars/homelab/vault.yml in \$$EDITOR"
	@echo "  view-vault                  Print the decrypted group_vars/homelab/vault.yml"
	@echo "  edit-reminders              Edit group_vars/homelab/reminders.yml in \$$EDITOR"
	@echo "  view-reminders              Print the decrypted group_vars/homelab/reminders.yml"
	@echo "  edit-adguard                Edit encrypted AdGuardHome.yaml in \$$EDITOR"
	@echo "  view-adguard                Print the decrypted AdGuardHome.yaml"
	@echo "  adguard-diff                Diff live AdGuardHome.yaml on homeserver vs repo"
	@echo "  adguard-pull                Pull live AdGuardHome.yaml and vault-encrypt into repo"
	@echo "  bootstrap-runner            Deploy GitOps + register private GitHub Actions runner"
	@echo "  gitops-status               Show GitOps reconciler status on homeserver"
	@echo "  gitops-logs                 Print the last GitOps run log from homeserver"
	@echo "  gitops-sync                 Trigger an immediate GitOps sync of main on homeserver"
	@echo "  gitops-check                Run a GitOps drift check (--check --diff) on homeserver"
	@echo "  reminders-status            Show scheduled reminders and next alert dates on homeserver"
	@echo "  explain                     Show this help message"
	@echo ""
