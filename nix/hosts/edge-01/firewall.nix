{ ... }:
{
  # Rules for container traffic. Published Docker ports are forwarded, not
  # delivered to the host, so networking.firewall never sees them.
  #
  # This is the inner of three layers. The Proxmox firewall (tofu/edge-01.tf)
  # and the router enforce the same limits from outside the VM, where someone
  # with root in here cannot switch them off.
  #
  # Runs before Docker's own chains. An accept here still has to pass Docker's
  # rules; a drop is final.
  networking.nftables.tables.edge-containers = {
    family = "inet";
    content = ''
      chain forward {
        type filter hook forward priority filter - 10; policy accept;
        ct state established,related accept

        # In: Plex for everyone, Seerr for docker-01 (Maintainerr) only.
        iifname "en*" meta l4proto tcp ct original proto-dst 32400 accept
        iifname "en*" ip saddr 192.168.99.41 meta l4proto tcp ct original proto-dst 5055 accept
        iifname "en*" drop

        # Out: the internet, plus one private address (Seerr's limited route to
        # Radarr and Sonarr). The NAS is missing on purpose: the host mounts the
        # media share, so no container ever needs to reach it.
        oifname "en*" ip daddr 192.168.99.41 tcp dport 8444 accept
        # Logged for the break-in alarm (alarm.nix). The limit is on the log only.
        oifname "en*" ip daddr { 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 } limit rate 30/minute burst 10 packets log prefix "edge-blocked-out: "
        oifname "en*" ip daddr { 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 } drop
      }
    '';
  };
}
