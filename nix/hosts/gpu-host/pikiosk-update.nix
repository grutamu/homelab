# Weekly updates for pikiosk, which has too little memory to update itself.
# Same idea as homelab.autoUpgrade: whatever is on main, with main's flake.lock.
{ config, pkgs, ... }:
let
  target = "root@100.86.212.93";

  # ffmpeg and mpv, compiled by .github/workflows/nix-cache.yml. Unsigned, hence
  # `trusted`: whoever can write there can also change main, which is deployed as is.
  mpvCache = "https://github.com/grutamu/homelab/releases/download/nix-cache?trusted=1";

  update = pkgs.writeShellApplication {
    name = "pikiosk-update";
    runtimeInputs = [
      config.nix.package
      config.system.build.nixos-rebuild
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
    ];
    text = ''
      export NIX_SSHOPTS="-o BatchMode=yes -o ConnectTimeout=20 -o StrictHostKeyChecking=accept-new"
      pi() {
        # shellcheck disable=SC2086,SC2029 # options and commands are meant to split
        ssh $NIX_SSHOPTS ${target} "$@"
      }

      # The link keeps the build from being garbage collected, so an unchanged
      # system costs nothing next week.
      nix build --refresh --out-link "$STATE_DIRECTORY/system" \
        --option extra-substituters "https://nixos-raspberrypi.cachix.org ${mpvCache}" \
        --option extra-trusted-public-keys nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI= \
        "github:grutamu/homelab/main#nixosConfigurations.pikiosk.config.system.build.toplevel"
      system=$(readlink -f "$STATE_DIRECTORY/system")

      if [[ $(pi readlink -f /run/current-system) != "$system" ]]; then
        nixos-rebuild switch --store-path "$system" --target-host ${target}
      fi

      # A new kernel needs a restart. Only while the screen is off: a run that was
      # missed at night catches up in the daytime, and then waits a week.
      if [[ $(pi readlink -f /run/booted-system/kernel) == $(pi readlink -f /run/current-system/kernel) ]]; then
        echo "up to date"
        exit
      fi
      if [[ $(pi pikiosk-display state) != OFF ]]; then
        echo "a new kernel is installed; restarting next time the screen is off"
        exit
      fi
      before=$(pi cat /proc/sys/kernel/random/boot_id)
      pi systemctl reboot || true
      for _ in {1..30}; do
        sleep 10
        after=$(pi cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "$before")
        if [[ $after != "$before" ]]; then
          echo "restarted into the new kernel"
          exit
        fi
      done
      echo "pikiosk did not come back after its restart" >&2
      exit 1
    '';
  };
in
{
  # Runs the ARM parts of the build.
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  systemd.services.pikiosk-update = {
    description = "Update pikiosk from main";
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "tailscaled.service"
      "nixos-upgrade.service"
    ];
    restartIfChanged = false;
    unitConfig.OnFailure = "homelab-notify-failure@%n.service";
    environment.HOME = "/root";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${update}/bin/pikiosk-update";
      StateDirectory = "pikiosk-update";
      TimeoutStartSec = "3h";
    };
  };
  # After gpu-host's own upgrade at 05:15, and done before the screen turns on
  # at 07:00. Persistent, because this box also boots Windows.
  systemd.timers.pikiosk-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Wed *-*-* 05:45:00";
      Persistent = true;
    };
  };
}
