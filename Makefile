.PHONY: help tofu-init tofu-fmt tofu-validate tofu-plan \
	deploy-nas deploy-docker-01 deploy-tailscale-home deploy-adguard deploy-games deploy-edge-01 deploy-gpu-host deploy-pikiosk deploy-guides \
	eval eval-nas eval-docker-01 eval-tailscale-home eval-adguard eval-games eval-edge-01 eval-gpu-host eval-pikiosk \
	test-nas test-docker-01 test-tailscale-home test-adguard test-games test-edge-01 test-gpu-host test-pikiosk \
	sops-edit-nas sops-edit-docker-01 sops-edit-tailscale-home sops-edit-adguard sops-edit-games sops-edit-edge-01 sops-edit-gpu-host sops-edit-pikiosk sops-edit-tofu \
	ops-doctor ops-preflight ops-test ops-eval

SOPS_AGE_KEY_FILE ?= $(HOME)/.config/sops/age/keys.txt
SSH_FLAGS ?=
SOPS_RUN = SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops exec-env secrets/tofu.yaml
# The one script under scripts/ is read by nix/modules/common/ro-ssh.nix.
RSYNC_FLAKE = rsync -avz --delete --delete-excluded --include='/flake.nix' --include='/flake.lock' --include='/nix' --include='/nix/**' --include='/secrets' --include='/secrets/**' --include='/scripts' --include='/scripts/ops' --include='/scripts/ops/homelab-ro-ssh-wrapper.sh' --exclude='*' -e "ssh $(SSH_FLAGS)" ./

NAS_IP ?= 192.168.99.10
DOCKER_01_IP ?= 192.168.99.41
TAILSCALE_HOME_IP ?= 192.168.99.20
ADGUARD_IP ?= 192.168.99.5
GAMES_IP ?= 192.168.99.30
EDGE_01_IP ?= 192.168.30.10
# Tailscale: the LAN address is DHCP on 192.168.1.0/24, the Tailscale one is pinned.
GPU_HOST_IP ?= 100.123.167.70
PIKIOSK_IP ?= 100.86.212.93
EVAL_HOST ?= root@$(NAS_IP)

HOSTS = nas docker-01 tailscale-home adguard games edge-01 gpu-host pikiosk

help:
	@echo "Homelab IaC targets:"
	@echo "  make tofu-init               Initialize OpenTofu providers and encrypted remote state"
	@echo "  make tofu-fmt                Format OpenTofu configs in place"
	@echo "  make tofu-validate           Format-check and validate OpenTofu configs"
	@echo "  make tofu-plan               Plan Proxmox VM infrastructure"
	@echo "  make deploy-nas              Sync flake and switch NixOS on nas ($(NAS_IP))"
	@echo "  make deploy-docker-01        Sync flake and switch NixOS on docker-01 ($(DOCKER_01_IP))"
	@echo "  make deploy-tailscale-home   Sync flake and switch NixOS on tailscale-home ($(TAILSCALE_HOME_IP))"
	@echo "  make deploy-adguard          Sync flake and switch NixOS on adguard ($(ADGUARD_IP))"
	@echo "  make deploy-games            Sync flake and switch NixOS on games ($(GAMES_IP))"
	@echo "  make deploy-edge-01          Sync flake and switch NixOS on edge-01 ($(EDGE_01_IP))"
	@echo "  make deploy-gpu-host         Sync flake and switch NixOS on gpu-host ($(GPU_HOST_IP))"
	@echo "  make deploy-pikiosk          Build on gpu-host and switch NixOS on pikiosk ($(PIKIOSK_IP))"
	@echo "  make deploy-guides           Deploy static friend guides to https://guide.calzone.zone"
	@echo "  make eval                    Evaluate all NixOS host configs on $(EVAL_HOST)"
	@echo "  make eval-<host>             Evaluate a single host config (nas|docker-01|tailscale-home|adguard|games|edge-01|gpu-host|pikiosk)"
	@echo "  make test-nas                Verify production nas ($(NAS_IP))"
	@echo "  make test-docker-01          Verify production docker-01 ($(DOCKER_01_IP))"
	@echo "  make test-tailscale-home     Verify production tailscale-home ($(TAILSCALE_HOME_IP))"
	@echo "  make test-adguard            Verify production adguard ($(ADGUARD_IP))"
	@echo "  make test-games              Verify production games ($(GAMES_IP))"
	@echo "  make test-edge-01            Verify production edge-01 and its isolation ($(EDGE_01_IP))"
	@echo "  make test-gpu-host           Verify production gpu-host ($(GPU_HOST_IP))"
	@echo "  make test-pikiosk            Verify production pikiosk ($(PIKIOSK_IP))"
	@echo "  make sops-edit-nas           Edit encrypted secrets for nas"
	@echo "  make sops-edit-docker-01     Edit encrypted secrets for docker-01"
	@echo "  make sops-edit-tailscale-home Edit encrypted secrets for tailscale-home"
	@echo "  make sops-edit-adguard       Edit encrypted secrets for adguard"
	@echo "  make sops-edit-games         Edit encrypted secrets for games"
	@echo "  make sops-edit-edge-01       Edit encrypted secrets for edge-01"
	@echo "  make sops-edit-gpu-host      Edit encrypted secrets for gpu-host"
	@echo "  make sops-edit-pikiosk       Edit encrypted secrets for pikiosk"
	@echo "  make sops-edit-tofu          Edit encrypted OpenTofu / Proxmox API secrets"
	@echo "  make ops-doctor              Check operator environment & local gpu-host LLM health"
	@echo "  make ops-preflight           Run all offline PR validation & convention checks"
	@echo "  make ops-test                Run offline ops toolkit & skill consistency unit tests"
	@echo "  make ops-eval                Run live Qwen homelab-ops confidence benchmark (gpu-host :8090)"

tofu-init:
	$(SOPS_RUN) 'tofu -chdir=tofu init'

tofu-fmt:
	tofu -chdir=tofu fmt -recursive

tofu-validate:
	$(SOPS_RUN) 'tofu -chdir=tofu fmt -check -recursive && tofu -chdir=tofu validate'

tofu-plan:
	$(SOPS_RUN) 'tofu -chdir=tofu plan'

deploy-nas:
	$(RSYNC_FLAKE) root@$(NAS_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(NAS_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#nas'

deploy-docker-01:
	$(RSYNC_FLAKE) root@$(DOCKER_01_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(DOCKER_01_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#docker-01'

deploy-tailscale-home:
	$(RSYNC_FLAKE) root@$(TAILSCALE_HOME_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(TAILSCALE_HOME_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#tailscale-home'

deploy-adguard:
	$(RSYNC_FLAKE) root@$(ADGUARD_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(ADGUARD_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#adguard'

deploy-games:
	$(RSYNC_FLAKE) root@$(GAMES_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(GAMES_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#games'

deploy-edge-01:
	$(RSYNC_FLAKE) root@$(EDGE_01_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(EDGE_01_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#edge-01'

deploy-gpu-host:
	$(RSYNC_FLAKE) root@$(GPU_HOST_IP):/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@$(GPU_HOST_IP) 'nixos-rebuild switch --flake /etc/nixos-flake#gpu-host'

# The Pi cannot build anything, so gpu-host does (it emulates ARM; almost
# everything comes from the binary caches) and copies the result over.
PIKIOSK_FLAKE = /etc/nixos-flake-pikiosk
deploy-pikiosk:
	$(RSYNC_FLAKE) root@$(GPU_HOST_IP):$(PIKIOSK_FLAKE)/
	ssh $(SSH_FLAGS) root@$(GPU_HOST_IP) 'nixos-rebuild switch --flake $(PIKIOSK_FLAKE)#pikiosk --target-host root@$(PIKIOSK_IP) \
		--option extra-substituters "https://nixos-raspberrypi.cachix.org https://github.com/grutamu/homelab/releases/download/nix-cache?trusted=1" \
		--option extra-trusted-public-keys nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI='

deploy-guides:
	@set -eu; \
	stage=$$(mktemp -d); \
	trap 'rm -rf "$$stage"' EXIT; \
	mkdir -p "$$stage/.cloudflare/output/v0/workers/default"; \
	printf '{"buildContext":{"isPreview":false}}\n' > "$$stage/.cloudflare/output/v0/config.json"; \
	cp docs/worker.config.json "$$stage/.cloudflare/output/v0/workers/default/worker.config.json"; \
	cp -R docs/site "$$stage/.cloudflare/output/v0/workers/default/assets"; \
	(cd "$$stage" && cf deploy --prebuilt)

# Evaluation only (instantiates .drv files, builds nothing), for workstations
# without nix. nas already has this flake's pinned nixpkgs in its store.
eval:
	ssh $(SSH_FLAGS) $(EVAL_HOST) 'rm -rf /tmp/homelab-eval && mkdir -p /tmp/homelab-eval'
	$(RSYNC_FLAKE) $(EVAL_HOST):/tmp/homelab-eval/
	ssh $(SSH_FLAGS) $(EVAL_HOST) 'set -euo pipefail; trap "rm -rf /tmp/homelab-eval" EXIT; cd /tmp/homelab-eval; for o in $(HOSTS); do printf "%s " "$$o"; nix eval --raw ".#nixosConfigurations.$$o.config.system.build.toplevel.drvPath"; echo; done'

eval-nas eval-docker-01 eval-tailscale-home eval-adguard eval-games eval-edge-01 eval-gpu-host eval-pikiosk:
	ssh $(SSH_FLAGS) $(EVAL_HOST) 'rm -rf /tmp/homelab-eval-$(@:eval-%=%) && mkdir -p /tmp/homelab-eval-$(@:eval-%=%)'
	$(RSYNC_FLAKE) $(EVAL_HOST):/tmp/homelab-eval-$(@:eval-%=%)/
	ssh $(SSH_FLAGS) $(EVAL_HOST) 'set -euo pipefail; trap "rm -rf /tmp/homelab-eval-$(@:eval-%=%)" EXIT; cd /tmp/homelab-eval-$(@:eval-%=%); printf "%s " "$(@:eval-%=%)"; nix eval --raw ".#nixosConfigurations.$(@:eval-%=%).config.system.build.toplevel.drvPath"; echo'

test-nas:
	NAS_HOST=$(NAS_IP) ./tests/verify_nas.sh

test-docker-01:
	DOCKER_HOST_IP=$(DOCKER_01_IP) ./tests/verify_docker.sh

test-tailscale-home:
	TAILSCALE_HOME_IP=$(TAILSCALE_HOME_IP) ./tests/verify_tailscale_home.sh

test-adguard:
	ADGUARD_IP=$(ADGUARD_IP) ./tests/verify_adguard.sh

test-games:
	GAMES_IP=$(GAMES_IP) ./tests/verify_games.sh

test-edge-01:
	EDGE_01_IP=$(EDGE_01_IP) ./tests/verify_edge_01.sh

test-gpu-host:
	GPU_HOST_IP=$(GPU_HOST_IP) ./tests/verify_gpu_host.sh

test-pikiosk:
	PIKIOSK_IP=$(PIKIOSK_IP) ./tests/verify_pikiosk.sh

sops-edit-nas:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/nas.yaml

sops-edit-docker-01:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/docker-01.yaml

sops-edit-tailscale-home:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/tailscale-home.yaml

sops-edit-adguard:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/adguard.yaml

sops-edit-games:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/games.yaml

sops-edit-edge-01:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/edge-01.yaml

sops-edit-gpu-host:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/gpu-host.yaml

sops-edit-pikiosk:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/pikiosk.yaml

sops-edit-tofu:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/tofu.yaml

ops-doctor:
	python3 scripts/ops/homelab-ops.py doctor

ops-preflight:
	python3 scripts/ops/homelab-ops.py preflight

ops-test:
	python3 -m unittest discover -s scripts/ops/tests -v

ops-eval:
	python3 scripts/ops/eval_qwen.py
