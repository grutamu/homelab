.PHONY: help tofu-init tofu-fmt tofu-validate tofu-plan tofu-plan-test tofu-apply-test tofu-destroy-test tofu-plan-docker-01-staging deploy-nas-home deploy-nas-home-staging deploy-nas-test deploy-docker-01-staging deploy-docker-01 test-nas test-docker-01-staging test-docker-01 eval-docker-01 docker-01-status docker-01-preflight docker-01-cutover docker-01-rollback sops-edit-nas-home sops-edit-docker-01 sops-edit-tofu

SOPS_AGE_KEY_FILE ?= $(HOME)/.config/sops/age/keys.txt
SSH_FLAGS ?=
SOPS_RUN = SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops exec-env secrets/tofu.yaml
RSYNC_FLAKE = rsync -avz --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' -e "ssh $(SSH_FLAGS)" ./

DOCKER_01_STAGING_IP ?= 192.168.99.49
DOCKER_01_IP ?= 192.168.99.41

help:
	@echo "Homelab IaC targets:"
	@echo "  make tofu-init            Initialize OpenTofu providers and encrypted state"
	@echo "  make tofu-validate        Format-check and validate OpenTofu configs"
	@echo "  make tofu-plan            Plan production infrastructure (defaults describe live nas-home & docker-01; expect no changes)"
	@echo "  make tofu-plan-test       Plan throwaway nas-test VM (VMID 950)"
	@echo "  make tofu-apply-test      Provision nas-test VM (VMID 950)"
	@echo "  make tofu-destroy-test    Destroy nas-test VM (VMID 950)"
	@echo "  make tofu-plan-docker-01-staging  Plan staged docker-01 VM (VMID 106, no GPU)"
	@echo "  make deploy-nas-test      Sync flake and switch NixOS on nas-test (192.168.99.19)"
	@echo "  make deploy-nas-home-staging  Sync flake and switch NixOS on staged nas-home (192.168.99.19)"
	@echo "  make deploy-nas-home          Sync flake and switch NixOS on prod nas-home (192.168.99.10)"
	@echo "  make deploy-docker-01-staging Sync flake and switch staged docker-01 to #docker-01-staging ($(DOCKER_01_STAGING_IP))"
	@echo "  make deploy-docker-01         Sync flake and switch NixOS on prod docker-01 ($(DOCKER_01_IP))"
	@echo "  make eval-docker-01       Evaluate the docker-01 system on a host with nix (EVAL_HOST=root@192.168.99.10)"
	@echo "  make test-nas             Run end-to-end verification suite against nas-test"
	@echo "  make test-docker-01-staging  Verify staged docker-01 host plumbing (no production stacks)"
	@echo "  make test-docker-01       Verify production docker-01 after cutover (host + every stack)"
	@echo "  make sops-edit-nas-home   Edit encrypted production secrets for nas-home"
	@echo "  make sops-edit-docker-01  Edit encrypted secrets for docker-01"
	@echo "  make sops-edit-tofu       Edit encrypted OpenTofu / Proxmox API secrets"
	@echo "  make docker-01-status     Where the docker01 -> docker-01 cutover stands (read-only)"
	@echo "  make docker-01-preflight  Every cutover go/no-go check (read-only)"
	@echo "  make docker-01-cutover    Unattended cutover with auto-rollback (DRY_RUN=1 to rehearse)"
	@echo "  make docker-01-rollback   Put production back on Ubuntu VM 102"

tofu-init:
	$(SOPS_RUN) 'tofu -chdir=tofu init'

tofu-fmt:
	tofu -chdir=tofu fmt -recursive

tofu-validate:
	$(SOPS_RUN) 'tofu -chdir=tofu fmt -check -recursive && tofu -chdir=tofu validate'

tofu-plan:
	$(SOPS_RUN) 'tofu -chdir=tofu plan'

# nas-home is production and its defaults in variables.tf keep it managed;
# never pass enable_nas_home=false here (that destroys VM 105).
tofu-plan-test:
	$(SOPS_RUN) 'tofu -chdir=tofu plan -var=enable_nas_test=true'

tofu-apply-test:
	$(SOPS_RUN) 'tofu -chdir=tofu apply -var=enable_nas_test=true'

tofu-destroy-test:
	$(SOPS_RUN) 'tofu -chdir=tofu apply -var=enable_nas_test=false'

tofu-plan-docker-01-staging:
	$(SOPS_RUN) 'tofu -chdir=tofu plan -var=enable_docker_01=true -var=docker_01_attach_gpu=false'

deploy-nas-test:
	$(RSYNC_FLAKE) root@192.168.99.19:/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@192.168.99.19 'nixos-rebuild switch --flake /etc/nixos-flake#nas-test'

deploy-nas-home-staging:
	$(RSYNC_FLAKE) root@192.168.99.19:/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@192.168.99.19 'nixos-rebuild switch --flake /etc/nixos-flake#nas-home'

deploy-nas-home:
	$(RSYNC_FLAKE) root@192.168.99.10:/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@192.168.99.10 'nixos-rebuild switch --flake /etc/nixos-flake#nas-home'

deploy-docker-01-staging:
	$(RSYNC_FLAKE) root@$(DOCKER_01_STAGING_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(DOCKER_01_STAGING_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#docker-01-staging'

deploy-docker-01:
	$(RSYNC_FLAKE) root@$(DOCKER_01_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(DOCKER_01_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#docker-01'

# Evaluation only (instantiates .drv files, builds nothing), for workstations
# without nix. nas-home already has this flake's pinned nixpkgs in its store.
EVAL_HOST ?= root@192.168.99.10
eval-docker-01:
	ssh $(SSH_FLAGS) $(EVAL_HOST) 'rm -rf /tmp/homelab-iac-eval && mkdir -p /tmp/homelab-iac-eval'
	$(RSYNC_FLAKE) $(EVAL_HOST):/tmp/homelab-iac-eval/
	ssh $(SSH_FLAGS) $(EVAL_HOST) 'cd /tmp/homelab-iac-eval && for o in docker-01 docker-01-staging; do printf "%s " $$o; nix eval --raw .#nixosConfigurations.$$o.config.system.build.toplevel.drvPath; echo; done; rm -rf /tmp/homelab-iac-eval'

test-nas:
	./tests/verify_nas.sh

test-docker-01-staging:
	MODE=staging DOCKER_HOST_IP=$(DOCKER_01_STAGING_IP) ./tests/verify_docker.sh

test-docker-01:
	MODE=production DOCKER_HOST_IP=$(DOCKER_01_IP) ./tests/verify_docker.sh

sops-edit-nas-home:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/nas-home.yaml

sops-edit-docker-01:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/docker-01.yaml

sops-edit-tofu:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/tofu.yaml

# Cutover (docs/docker-01-cutover-plan.md). Runs from this workstation with file
# keys only, so it keeps working while docker01's cliproxyapi/MCP/Pocket-ID are down.
CUTOVER = ./scripts/docker-01-cutover.sh
docker-01-status:
	$(CUTOVER) status

docker-01-preflight:
	$(CUTOVER) preflight $(ARGS)

docker-01-cutover:
	$(CUTOVER) run $(if $(DRY_RUN),--dry-run,) $(ARGS)

docker-01-rollback:
	$(CUTOVER) rollback $(if $(DRY_RUN),--dry-run,) $(ARGS)
