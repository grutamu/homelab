{
  config,
  lib,
  pkgs,
  ...
}:
{
  # Break-in alarm. Nothing here has a reason to contact a private address that
  # the rules do not allow, so every blocked attempt is logged and alerted on
  # (docker/monitoring/loki/rules/). Two layers log separately:
  #   - firewall.nix logs containers. Someone with root on this VM can stop that.
  #   - Proxmox logs whatever leaves the VM, out of reach from in here.

  # rsyslog gets everything from journald except kernel messages, which is where
  # the firewall logs.
  services.rsyslogd.extraConfig = lib.mkBefore ''
    module(load="imklog")
  '';

  # A daily harmless attempt through each layer, to a port nothing listens on.
  # The main alert ignores it. A second alert fires if it stops showing up,
  # because then the alarm itself is broken.
  systemd.services.edge-alarm-test = {
    description = "Make two blocked connections that the alarm must see";
    after = [ "edge-stack.service" ];
    path = [
      config.virtualisation.docker.package
      pkgs.bash
      pkgs.coreutils
    ];
    # Failing to connect is the point. If one succeeds, the isolation is broken.
    script = ''
      if timeout 5 bash -c 'exec 3<>/dev/tcp/192.168.10.10/9'; then
        echo "edge-01 reached Proxmox" >&2
        exit 1
      fi
      if docker exec seerr wget -q -T 3 -t 1 -O /dev/null http://192.168.10.10:9; then
        echo "a container reached Proxmox" >&2
        exit 1
      fi
    '';
    serviceConfig.Type = "oneshot";
    unitConfig.OnFailure = "homelab-notify-failure@%n.service";
  };

  systemd.timers.edge-alarm-test = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 09:00:00";
      Persistent = true;
    };
  };
}
