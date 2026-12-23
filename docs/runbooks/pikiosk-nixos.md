# pikiosk: install, update, roll back

Raspberry Pi Zero 2 W photo kiosk. Config: [`nix/hosts/pikiosk/`](../../nix/hosts/pikiosk/)
and [`nix/modules/pikiosk/`](../../nix/modules/pikiosk/). It ran DietPi until
2026-12-23.

## Day to day

| Task | How |
|---|---|
| Photos or YouTube, display on or off | The **Pi Kiosk** device in Home Assistant. For YouTube, set **YouTube link** first, then **Mode**. `https://www.youtube.com/@channel/live` follows whatever the channel is streaming |
| Change photo settings | `sops.templates."pikiosk-frame.yaml"` in `nix/hosts/pikiosk/default.nix`, then deploy |
| Change albums, wifi, Immich or MQTT login | `make sops-edit-pikiosk`, then deploy |
| Deploy now | `make deploy-pikiosk` |
| Automatic updates | `pikiosk-update.timer` on gpu-host deploys `main` every Wednesday at 05:45. It restarts the Pi for a new kernel if the screen is off, and alerts Discord if it fails |
| Health check | `make test-pikiosk` |
| What happened | `journalctl -u pikiosk-player`, `-u pikiosk-netwatch`, `-u pikiosk-mqtt` |
| Why it reset | `/var/lib/pikiosk-rsts.log`: `1000` is a power-on reset (or the old mystery resets), `1020` a normal reboot or the watchdog |

A display switched by hand stays that way until the next 07:00 or 22:00.

Deploy over a cable if you can (the USB Ethernet adapter takes over from wifi by
itself). A big copy is the heaviest thing this wifi chip ever does, and the box
has a history of resetting that was never fully explained.

## Test without the Pi

```bash
nix build .#checks.x86_64-linux.pikiosk -L
```

This runs the module in VMs with a fake Immich and a real MQTT broker. It does
not cover the vendor kernel, the wifi chip or hardware video decoding.

## Flash a card

Run on a host with Nix and ARM emulation (gpu-host).

1. Build the image. It holds no secrets.

   ```bash
   nix build .#packages.aarch64-linux.pikiosk-image -o pikiosk-image \
     --option extra-substituters https://nixos-raspberrypi.cachix.org \
     --option extra-trusted-public-keys nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI=
   ```

2. Prepare a restore directory, owned by root. It is copied over `/`:

   | Path | Needed for |
   |---|---|
   | `etc/ssh/ssh_host_ed25519_key` (required) | Decrypting `secrets/pikiosk.yaml`, so without it there is no wifi |
   | `var/lib/tailscale/` | Keeping `100.86.212.93`, which Prometheus uses |
   | `var/lib/node_exporter/pikiosk_*`, `var/lib/pikiosk-netwatch/`, `var/lib/pikiosk-rsts.log` | Lifetime counters and reset history |

   With a new host key, put its `ssh-to-age` recipient in `.sops.yaml` and run
   `sops updatekeys secrets/pikiosk.yaml` before building.

3. Find the card with `lsblk`, then:

   ```bash
   sudo scripts/flash-pikiosk.sh pikiosk-image/sd-image/pikiosk.img /dev/sdX <restore dir>
   ```

   The script refuses disks that are not removable, are mounted, or are not SD
   card sized, and reads the card back to check it.

4. Boot the Pi and leave it powered for five minutes while it sets itself up.

## Roll back

**To an older NixOS version**, if the Pi is reachable:
`ssh root@pikiosk nixos-rebuild switch --rollback`. If it is not, put the card in
a computer, open the FIRMWARE partition, and point `os_prefix` in `config.txt` at
another directory under `nixos/`, such as `nixos/3-default/`.

**To DietPi**: the whole old card is saved on gpu-host. Write it back with

```bash
zstd -dc ~/.local/share/pikiosk-provision/dietpi-2026-12-23.img.zst | sudo dd of=/dev/sdX bs=4M conv=fsync
```

## Things that look odd but are deliberate

- **`cma-128`**: the video memory reservation. At DietPi's 256 MB, the kernel runs
  out of memory unpacking the initrd and never boots.
- **`cgroup_enable=memory`**: the firmware disables memory limits by default, so
  every `MemoryMax` is silently ignored without it.
- **The `nolpo` wifi settings**: the default ones for this chip hang it far more often.
- **`pikiosk-netwatch` has `FailureAction=reboot-force`**: it only fails when it
  hangs, which means the wifi bus is dead.
