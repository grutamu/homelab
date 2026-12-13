.PHONY: help tofu-init tofu-fmt tofu-validate tofu-plan tofu-plan-test tofu-apply-test tofu-destroy-test deploy-nas-home deploy-nas-home-staging deploy-nas-test test-nas sops-edit-nas-home sops-edit-tofu

SOPS_AGE_KEY_FILE ?= $(HOME)/.config/sops/age/keys.txt
SSH_FLAGS ?=
SOPS_RUN = SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops exec-env secrets/tofu.yaml

help:
	@echo "Homelab IaC targets:"
	@echo "  make tofu-init            Initialize OpenTofu providers and encrypted state"
	@echo "  make tofu-validate        Format-check and validate OpenTofu configs"
	@echo "  make tofu-plan            Plan production infrastructure (enable_nas_home=false by default)"
	@echo "  make tofu-plan-test       Plan throwaway nas-test VM (VMID 950)"
	@echo "  make tofu-apply-test      Provision nas-test VM (VMID 950)"
	@echo "  make tofu-destroy-test    Destroy nas-test VM (VMID 950)"
	@echo "  make deploy-nas-test      Sync flake and switch NixOS on nas-test (192.168.99.19)"
	@echo "  make deploy-nas-home-staging  Sync flake and switch NixOS on staged nas-home (192.168.99.19)"
	@echo "  make deploy-nas-home          Sync flake and switch NixOS on prod nas-home (192.168.99.10)"
	@echo "  make test-nas             Run end-to-end verification suite against nas-test"
	@echo "  make sops-edit-nas-home   Edit encrypted production secrets for nas-home"
	@echo "  make sops-edit-tofu       Edit encrypted OpenTofu / Proxmox API secrets"

tofu-init:
	$(SOPS_RUN) 'tofu -chdir=tofu init'

tofu-fmt:
	tofu -chdir=tofu fmt -recursive

tofu-validate:
	$(SOPS_RUN) 'tofu -chdir=tofu fmt -check -recursive && tofu -chdir=tofu validate'

tofu-plan:
	$(SOPS_RUN) 'tofu -chdir=tofu plan'

tofu-plan-test:
	$(SOPS_RUN) 'tofu -chdir=tofu plan -var=enable_nas_test=true -var=enable_nas_home=false'

tofu-apply-test:
	$(SOPS_RUN) 'tofu -chdir=tofu apply -var=enable_nas_test=true -var=enable_nas_home=false'

tofu-destroy-test:
	$(SOPS_RUN) 'tofu -chdir=tofu apply -var=enable_nas_test=false -var=enable_nas_home=false'

deploy-nas-test:
	rsync -avz --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' \
		-e "ssh $(SSH_FLAGS)" ./ root@192.168.99.19:/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@192.168.99.19 'nixos-rebuild switch --flake /etc/nixos-flake#nas-test'

deploy-nas-home-staging:
	rsync -avz --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' \
		-e "ssh $(SSH_FLAGS)" ./ root@192.168.99.19:/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@192.168.99.19 'nixos-rebuild switch --flake /etc/nixos-flake#nas-home'

deploy-nas-home:
	rsync -avz --delete --exclude='.terraform' --exclude='.git' --exclude='tofu/terraform.tfstate*' \
		-e "ssh $(SSH_FLAGS)" ./ root@192.168.99.10:/etc/nixos-flake/
	ssh $(SSH_FLAGS) root@192.168.99.10 'nixos-rebuild switch --flake /etc/nixos-flake#nas-home'

test-nas:
	./tests/verify_nas.sh

sops-edit-nas-home:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/nas-home.yaml

sops-edit-tofu:
	SOPS_AGE_KEY_FILE="$(SOPS_AGE_KEY_FILE)" sops secrets/tofu.yaml
