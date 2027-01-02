# gpu-host: Ubuntu → NixOS migration

gpu-host is the bare-metal RTX 3090 box (also `hermes`). Unlike every other
host in this repo it is not a Proxmox VM, so there is no `tofu apply`, no
`qm terminal`, and no snapshot to fall back on. This runbook is the
one-time cut-over; after it, the box is managed like the others with
`make deploy-gpu-host` / `make test-gpu-host`.

Config: [`nix/hosts/gpu-host/`](../../nix/hosts/gpu-host/).

## What exists today (surveyed 2026-12-20)

| | |
|---|---|
| Board / CPU / RAM | Gigabyte Z790 AORUS ELITE X AX (BIOS F7), i7-14700K, 32 GiB |
| GPU | EVGA RTX 3090 FTW3 Ultra, driver 595.112.07 **open**, power limit 290 W |
| Linux disk | Micron 2200S 512 GB — `nvme-eui.000000000000000100a0752027232ddd`. ESP 1 G + ext4 `/` (216 G used) |
| Windows disk | Samsung 990 PRO 1 TB — **own ESP**, untouched by this migration |
| Boot | Ubuntu GRUB, timeout 0, no Windows entry. Windows is chosen from the firmware boot menu (F12). Secure Boot off |
| Network | I225-V `enp4s0`, DHCP on 192.168.1.0/24 (currently `.44`). Tailscale `100.123.167.70` |
| Login | Tailscale SSH only — no `authorized_keys` for root or zbardwell |
| Docker | 29.10.1, nvidia runtime + CDI |
| System units | `gpu-power-limit`, `corsair-lights-off.timer`, `openrgb-lights-off.timer`, `nvidia-persistenced`, `thermald` |
| User units (linger) | `t3code` |
| Exporters | node-exporter + nvidia_gpu_exporter containers (`~/gpu-host-monitoring`) |

## What carries over

Only two things are restored. Everything else on the Ubuntu install
(hermes, containerlab / clab-api-server, AzerothCore, strata, Ollama) is
**deliberately dropped** and survives only in the optional rollback image.

| Path | Size | Why |
|---|---|---|
| `~/club-3090` | 89 GB (`models-cache` is nearly all of it) | The model estate. Restored rather than re-cloned: it carries the untracked `*.metrics.local.yml` overlays the Prometheus QEngine/llama.cpp jobs depend on, and the cache avoids an 89 GB re-download |
| `~/.local/share/club-3090`, `~/.cache/club-3090`, `~/qengine-up.sh` | < 1 MB | Compose label overlay and engine cache dir that `qengine-up.sh` passes in |
| `~/.t3`, `~/.config/systemd/user/t3code.service` (+ its `default.target.wants` link) | 550 MB | T3 Code server and its self-managed unit |
| `/etc/ssh/ssh_host_*`, `/var/lib/tailscale` | — | Host identity: sops-nix decrypts with the ed25519 key, and the Tailscale state keeps `100.123.167.70` |

## What maps to what

| Ubuntu | NixOS |
|---|---|
| `nvidia-driver-595-open`, `nvidia-persistenced` | `hardware.nvidia` (open, `production` = 620.73.04 on nixpkgs 26.11), `nvidiaPersistenced` |
| `gpu-power-limit.service` | same name, `hardware.nix` |
| nvidia runtime in `daemon.json` | CDI: `hardware.nvidia-container-toolkit` + `nvidia-cdi-hook` on dockerd's PATH. Compose's `driver: nvidia` (all 267 club-3090 files) keeps working |
| node-exporter / nvidia-gpu-exporter containers | native `prometheus-node-exporter` / `prometheus-nvidia-gpu-exporter` on the same ports |
| corsair / openrgb timers + `/usr/local/bin/openrgb` AppImage | same timers, nixpkgs `liquidctl` + `openrgb` 1.1; profile committed at `nix/hosts/gpu-host/openrgb/lights_off.json` |
| `t3code` user unit | unchanged, restored with `~/.t3`; `nix-ld` runs the prebuilt `t3` binary; `linger = true` |
| ufw (inactive) | nftables firewall: 22 + Tailscale UDP open, `tailscale0` trusted. Docker-published ports (8090, 9393) bypass it as before |
| — | new: Discord `OnFailure` alerts, syslog → Alloy over Tailscale, zram |

**Changes in behaviour worth knowing:**

- node_exporter answers on all interfaces but the firewall only admits
  Tailscale and `192.168.99.0/24`; it used to bind the Tailscale IP only.
- Docker goes back to the overlay2 graph driver (Ubuntu had switched to the
  containerd image store). Images are re-pulled, not migrated — the QEngine
  image is ~11 GB, pulled by digest.

## Prerequisites

- No monitor or USB stick. The install runs headless: nixos-anywhere kexecs
  the running Ubuntu into an in-memory NixOS installer over SSH. Run it from
  **games**, which has Nix and can reach gpu-host's LAN address
  (`192.168.1.44` today; tailscaled does not exist inside the installer).
- Someone able to hold the power button. Until disko runs (step 2d), a hard
  power-off boots straight back into the untouched Ubuntu install.
- Free space on nas `/mnt/hdd-pool/backups`: ~90 GB for the restore set,
  plus 150–250 GB if you take the rollback image.
- This PR merged, so the flake synced to games is `main`.

## 1. Stage the restore set (on Ubuntu, while it still runs)

Stop the model and T3 Code so the copies are consistent:

```bash
ssh root@gpu-host '
  runuser -u zbardwell -- env XDG_RUNTIME_DIR=/run/user/1000 systemctl --user stop t3code
  docker stop $(docker ps -q)
'
```

Stream the restore set to nas. It goes through the workstation, which holds
keys for both ends (gpu-host has none for nas):

```bash
ssh root@nas 'install -d -m 0700 /mnt/hdd-pool/backups/gpu-host'

ssh root@gpu-host 'tar -C / --numeric-owner --xattrs --acls -cf - \
    etc/ssh/ssh_host_ed25519_key etc/ssh/ssh_host_ed25519_key.pub \
    etc/ssh/ssh_host_rsa_key etc/ssh/ssh_host_rsa_key.pub \
    etc/ssh/ssh_host_ecdsa_key etc/ssh/ssh_host_ecdsa_key.pub \
    var/lib/tailscale \
  | zstd -T0' | ssh root@nas 'cat > /mnt/hdd-pool/backups/gpu-host/identity.tar.zst'

ssh root@gpu-host 'tar -C / --numeric-owner --xattrs --acls -cf - \
    home/zbardwell/club-3090 \
    home/zbardwell/.local/share/club-3090 \
    home/zbardwell/.cache/club-3090 \
    home/zbardwell/qengine-up.sh \
    home/zbardwell/.t3 \
    home/zbardwell/.config/systemd/user/t3code.service \
    home/zbardwell/.config/systemd/user/default.target.wants/t3code.service \
  | zstd -T0' | ssh root@nas 'cat > /mnt/hdd-pool/backups/gpu-host/home.tar.zst'
```

Model weights are already compressed, so expect `home.tar.zst` to stay close
to 89 GB. Sanity-check both archives before going further:

```bash
ssh root@nas 'cd /mnt/hdd-pool/backups/gpu-host && for f in *.tar.zst; do echo "$f $(zstd -dc $f | tar -tf - | wc -l)"; done'
```

## 2. Install (headless, from games)

All of this runs as root on games. `GPU=192.168.1.44` throughout; confirm the
current DHCP lease first with `ssh root@gpu-host ip -4 -br a show enp4s0`.

### 2a. One-time SSH access to the LAN address

gpu-host has never had an `authorized_keys`, and Tailscale SSH disappears
once the box kexecs. Give root a temporary key. The kexec installer copies
`/root/.ssh/authorized_keys` and the host keys over from Ubuntu, so this key
(and the workstation's admin keys, for the optional image in 2c) keeps working
inside the installer:

```bash
# on games
install -d -m 0700 /root/gpu-migrate
ssh-keygen -t ed25519 -N '' -C gpu-migrate -f /root/gpu-migrate/id
cat /root/gpu-migrate/id.pub          # paste into the next command
```

```bash
# from the workstation
ssh root@gpu-host 'install -d -m 0700 /root/.ssh && cat >> /root/.ssh/authorized_keys' <<'KEYS'
<gpu-migrate public key from above>
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILVxsaX35RUbUYPyDjBSU24CtL6PLN8RO2XaQPNKamRy zach
KEYS
```

```bash
# on games: must print gpu-host without prompting
GPU=192.168.1.44
ssh -i /root/gpu-migrate/id -o StrictHostKeyChecking=accept-new root@$GPU hostname
```

Stage the Tailscale state for `--extra-files`, so the new install comes up as
the same node with the same `100.123.167.70`. (SSH host keys go over with
`--copy-host-keys`.)

```bash
install -d -m 0700 /root/gpu-migrate/extra
ssh -i /root/gpu-migrate/id root@$GPU 'tar -C / -cf - var/lib/tailscale' | tar -C /root/gpu-migrate/extra -xpf -
```

### 2b. kexec into the installer

Sync the flake to games from the workstation, the same way `make eval` does:

```bash
rsync -avz --delete --include='/flake.nix' --include='/flake.lock' --include='/nix' --include='/nix/**' \
  --include='/secrets' --include='/secrets/**' --include='/scripts' --include='/scripts/ops' \
  --include='/scripts/ops/homelab-ro-ssh-wrapper.sh' --exclude='*' ./ root@games:/root/gpu-migrate/flake/
```

```bash
# on games
cd /root/gpu-migrate/flake
NA="nix run nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6#nixos-anywhere --"
$NA --flake .#gpu-host -i /root/gpu-migrate/id --target-host root@$GPU --phases kexec
```

Then check, inside the installer, that it came back on the same address,
booted UEFI (efivars present, so systemd-boot can register itself), and
that the disko target really is the Micron:

```bash
ssh -i /root/gpu-migrate/id root@$GPU '
  test -d /sys/firmware/efi/efivars && echo efi-ok
  efibootmgr
  lsblk -o NAME,SIZE,MODEL
  readlink -f /dev/disk/by-id/nvme-eui.000000000000000100a0752027232ddd'
```

**Stop unless the link resolves to the 512 GB Micron.** disko wipes whatever
it points at; the Samsung holds Windows. If the installer never answers SSH,
hold the power button: nothing on disk has changed yet, and the box boots
Ubuntu again.

### 2c. Rollback image (optional)

The old root is unmounted now, so a raw image is consistent. It is the only
way back to the exact Ubuntu install — and the only copy of everything not
in the restore set (hermes, AzerothCore, containerlab labs). From the
workstation, which has keys for nas:

```bash
ssh root@192.168.1.44 'dd if=/dev/disk/by-id/nvme-eui.000000000000000100a0752027232ddd bs=16M status=progress | zstd -T0 -3' \
  | ssh root@nas 'cat > /mnt/hdd-pool/backups/gpu-host/micron-ubuntu.img.zst'
```

### 2d. Partition and install — the point of no return

The `reboot` phase is left off on purpose, so the boot entry can be checked
before the box restarts unattended:

```bash
$NA --flake .#gpu-host -i /root/gpu-migrate/id --target-host root@$GPU \
  --phases disko,install --build-on remote --copy-host-keys \
  --extra-files /root/gpu-migrate/extra
```

`--build-on remote` builds on gpu-host itself (28 threads, 31 GiB) rather
than games.

### 2e. Check the boot entry, then reboot

disko gives the Micron new partition GUIDs, so Ubuntu's firmware entry is
now dead. If `Linux Boot Manager` is not first in `BootOrder`, the firmware
falls through to the next entry — **Windows Boot Manager** — and a headless
box quietly boots Windows.

```bash
ssh -i /root/gpu-migrate/id root@$GPU efibootmgr
```

Expect a `Linux Boot Manager` entry pointing at `\EFI\systemd\systemd-bootx64.efi`
and listed first in `BootOrder`. If it is missing (EFI variable writes can
fail after kexec), create it and put it first:

```bash
ssh -i /root/gpu-migrate/id root@$GPU '
  disk=$(readlink -f /dev/disk/by-id/nvme-eui.000000000000000100a0752027232ddd)
  efibootmgr --create --disk "$disk" --part 1 --label "Linux Boot Manager" \
    --loader "\\EFI\\systemd\\systemd-bootx64.efi"
  efibootmgr'                    # then: efibootmgr -o <linux>,<windows>
```

Optionally drop the dead `ubuntu` entry (`efibootmgr -b <num> -B`). Then:

```bash
ssh -i /root/gpu-migrate/id root@$GPU reboot
rm -rf /root/gpu-migrate         # temp key + Tailscale state copy
```

Give it a couple of minutes, then `ssh root@gpu-host` from the workstation
should land on NixOS over Tailscale.

### Fallback: USB installer

If kexec does not work on this board after all, the same steps run from a
NixOS 26.11 minimal ISO at the console: boot it, `passwd`, then run 2c–2e
against the installer's address, with the old disk's
`/etc/ssh/ssh_host_*` and `/var/lib/tailscale` (from `identity.tar.zst`)
extracted into `/mnt` before `nixos-install --no-root-passwd --flake …#gpu-host`.

## 3. First boot and restore

From the workstation, over Tailscale (same IP as before). If Tailscale did
not come up, `root@<lan-ip>` works too with the admin keys from
`nix/modules/common/base.nix`.

```bash
ssh root@gpu-host 'nixos-version; tailscale ip -4; nvidia-smi -L'

# UID/GID 1000 are preserved by --numeric-owner and match the NixOS user.
ssh root@nas 'cat /mnt/hdd-pool/backups/gpu-host/home.tar.zst' \
  | ssh root@gpu-host 'zstd -dc | tar -C / --numeric-owner -xpf -'
```

Register the flake for future `make deploy-gpu-host` runs, then bring the
services back:

```bash
make deploy-gpu-host
ssh root@gpu-host 'passwd zbardwell'   # console login, for when Tailscale is down
ssh root@gpu-host 'runuser -u zbardwell -- env XDG_RUNTIME_DIR=/run/user/1000 sh -c "systemctl --user daemon-reload && systemctl --user restart t3code"'
ssh zbardwell@gpu-host 'bash ~/qengine-up.sh up -d'   # re-pulls ghcr.io/bpx03/qengine by digest
```

`qengine-up.sh` starts with `#!/bin/bash`, which does not exist on NixOS
(only `/bin/sh` and `/usr/bin/env`), so call it through `bash` — or change
its shebang to `#!/usr/bin/env bash` like the rest of club-3090's scripts.

The restore tar does not carry the parent directories `~/.config`,
`~/.local` and `~/.cache`, so they come back owned by root; hand them back:

```bash
ssh root@gpu-host 'cd /home/zbardwell && chown zbardwell: .cache .local .local/share .config .config/systemd .config/systemd/user .config/systemd/user/default.target.wants'
```

nas pulling from / pushing to gpu-host's LAN address directly is ~5× faster
than relaying through the workstation over Tailscale (~100 vs ~20 MB/s);
a throwaway key on nas in root's `~/.ssh/authorized_keys` on gpu-host does it.

## 4. Verify

```bash
make test-gpu-host
```

Then from the outside: the **GPU Host** Grafana dashboard has data again
(`gpu-host-node`, `gpu-host-gpu`, `gpu-host-qengine` up), and
`curl http://100.123.167.70:8090/v1/models` answers over Tailscale.

Things that need a human to look at:

- **RGB is actually off.** OpenRGB 1.1 is loading a profile saved by
  0.9+git2263. If a device does not take it, re-save `lights_off` from the
  OpenRGB GUI (or `openrgb --mode off`) and replace
  `nix/hosts/gpu-host/openrgb/lights_off.json`.
- **Windows still boots** from the F12 menu (next time a monitor is attached).

## Rollback

| Broken | Fix |
|---|---|
| A later NixOS change | Pick the previous generation in the systemd-boot menu, or `nixos-rebuild switch --rollback` |
| The migration itself (only if 2c was taken) | Boot the ISO (needs a monitor), then `ssh root@nas 'cat …/micron-ubuntu.img.zst' \| ssh root@<installer> 'zstd -dc \| dd of=/dev/disk/by-id/nvme-eui.000000000000000100a0752027232ddd bs=16M'`. The firmware's `ubuntu` boot entry still points at that ESP's shim |
| GPU containers fail with `could not select device driver "nvidia"` | `nvidia-cdi-hook` is missing from dockerd's PATH (`virtualisation.docker.extraPackages`), or `/var/run/cdi/nvidia-container-toolkit.json` was not generated — `systemctl status nvidia-container-toolkit-cdi-generator` |

Keep the nas copies until gpu-host has run cleanly for a couple of weeks.
