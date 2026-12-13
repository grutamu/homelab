{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.storage.shares;
in
{
  options.homelab.storage.shares = {
    enable = lib.mkEnableOption "SMB and NFS shares with TrueNAS-compatible UIDs/GIDs";

    netbiosName = lib.mkOption {
      type = lib.types.str;
      default = "TRUENAS";
      description = "SMB NetBIOS name (keeping TRUENAS preserves existing client UNC paths).";
    };

    allowedSubnet = lib.mkOption {
      type = lib.types.str;
      default = "192.168.99.0/24";
      description = "Primary VLAN 99 server CIDR permitted to access NFS exports.";
    };

    allowedSmbSubnets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "192.168.99.0/24"
        "192.168.1.0/24"
      ];
      description = "CIDRs permitted to access SMB shares (LAN workstations + server VLAN; Tailscale is trusted globally).";
    };

    proxmoxIp = lib.mkOption {
      type = lib.types.str;
      default = "192.168.99.210";
      description = "Proxmox host IP on VLAN 99 allowed to mount backups/proxmox.";
    };

    proxmoxMgmtSubnet = lib.mkOption {
      type = lib.types.str;
      default = "192.168.10.0/24";
      description = "Proxmox management VLAN CIDR also allowed to mount backups/proxmox over NFS.";
    };

    dockerIp = lib.mkOption {
      type = lib.types.str;
      default = "192.168.99.41";
      description = "docker-01 VM IP on VLAN 99 allowed to mount backups/docker01.";
    };

    serverSid = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional Samba machine SID (preserves TrueNAS SID so Windows/Veeam clients see the same domain SID).";
    };

    smbPassdbFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to a sops-managed smbpasswd-format NT hash file imported via `pdbedit -i smbpasswd:` (preferred for zero-password migration from TrueNAS).";
    };

    smbVeeamPasswordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to plaintext password file for user 'veeam' (used when smbPassdbFile is null).";
    };

    smbZbardwellPasswordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to plaintext password file for user 'zbardwell' (used when smbPassdbFile is null).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          cfg.smbPassdbFile != null
          || (cfg.smbVeeamPasswordFile != null && cfg.smbZbardwellPasswordFile != null);
        message = "homelab.storage.shares requires either smbPassdbFile or both smbVeeamPasswordFile and smbZbardwellPasswordFile.";
      }
    ];
    # Exact UID/GID alignment with TrueNAS and docker-01 containers so existing ZFS
    # file ownership transfers without chowning terabytes of data.
    users.groups = {
      homelab.gid = 1000;
      veeam.gid = 3000;
      zbardwel.gid = 3001;
    };

    users.users = {
      homelab = {
        isSystemUser = true;
        uid = 1000;
        group = "homelab";
      };

      veeam = {
        isSystemUser = true;
        uid = 3000;
        group = "veeam";
        description = "Veeam backup SMB user";
      };

      zbardwell = {
        isSystemUser = true;
        uid = 3001;
        # Matches TrueNAS where zbardwell has primary GID 1000 and owns nas-data as 3001:3001.
        group = "homelab";
        extraGroups = [ "zbardwel" ];
        description = "Zach Bardwell";
      };
    };

    # SMB server (replaces TrueNAS SMB; uses upstream vfs_fruit + shadow_copy2 + acl_xattr).
    services.samba = {
      enable = true;
      openFirewall = false;
      settings = {
        global = {
          workgroup = "WORKGROUP";
          "netbios name" = cfg.netbiosName;
          "server string" = "${cfg.netbiosName} ZFS Storage";
          "server min protocol" = "SMB2";
          "restrict anonymous" = "2";
          "map to guest" = "Never";
          "load printers" = "no";
          "disable spoolss" = "yes";
          "printcap name" = "/dev/null";
          "create mask" = "0664";
          "directory mask" = "0775";
          "ea support" = "yes";
          # Upstream equivalents for TrueNAS fruit + shadow_copy_zfs + ixnas:
          "vfs objects" = "catia fruit streams_xattr shadow_copy2 acl_xattr";
          "fruit:metadata" = "stream";
          "fruit:resource" = "stream";
          "fruit:model" = "MacSamba";
          "fruit:posix_rename" = "yes";
          "fruit:veto_appledouble" = "no";
          "fruit:wipe_intentionally_left_blank_rfork" = "yes";
          "fruit:delete_empty_adfiles" = "yes";
          "shadow:snapdir" = ".zfs/snapshot";
          "shadow:sort" = "desc";
          "shadow:format" = "autosnap_%Y-%m-%d_%H:%M:%S_daily";
          "shadow:localtime" = "no";
        };

        "nas-data" = {
          path = "/mnt/ssd-pool/nas-data";
          browseable = "yes";
          "read only" = "no";
          "valid users" = "zbardwell";
          "force user" = "zbardwell";
          "force group" = "zbardwel";
          "create mask" = "0664";
          "directory mask" = "0775";
        };

        "consume" = {
          path = "/mnt/ssd-pool/apps/paperless/consume";
          browseable = "yes";
          "read only" = "no";
          "valid users" = "zbardwell";
          # Ensures Paperless (UID/GID 1000 on docker-01) can read and delete consumed docs.
          "force user" = "homelab";
          "force group" = "homelab";
          "create mask" = "0664";
          "directory mask" = "0775";
        };

        "veeam" = {
          path = "/mnt/hdd-pool/backups/veeam";
          browseable = "yes";
          "read only" = "no";
          "valid users" = "veeam";
          "force user" = "veeam";
          "force group" = "veeam";
          "create mask" = "0660";
          "directory mask" = "0770";
        };
      };
    };

    # Sync SOPS-managed SMB credentials into Samba's passdb.tdb before smbd starts.
    # Supports either NT-hash migration (`smbPassdbFile` via pdbedit) or plaintext password files.
    systemd.services.samba-sync-passwords = {
      description = "Provision declarative Samba user credentials from sops-nix";
      wantedBy = [ "multi-user.target" ];
      before = [ "samba-smbd.service" ];
      after = [ "local-fs.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        mkdir -p /var/lib/samba/private
        chmod 700 /var/lib/samba/private
        ${lib.optionalString (cfg.serverSid != null) ''
          ${pkgs.samba}/bin/net setlocalsid "${cfg.serverSid}" >/dev/null
        ''}
        ${
          if cfg.smbPassdbFile != null then
            ''
              passdb_file="${toString cfg.smbPassdbFile}"
              if [[ ! -r "$passdb_file" || ! -s "$passdb_file" ]]; then
                echo "ERROR: SMB passdb hash file missing or empty: $passdb_file" >&2
                exit 1
              fi
              ${pkgs.samba}/bin/pdbedit -i "smbpasswd:$passdb_file" >/dev/null
            ''
          else
            ''
              sync_smb_user() {
                local user="$1"
                local pass_file="$2"
                if [[ ! -r "$pass_file" ]]; then
                  echo "ERROR: SMB password file not readable for $user: $pass_file" >&2
                  exit 1
                fi
                local pass
                pass="$(tr -d '\r\n' < "$pass_file")"
                if [[ -z "$pass" ]]; then
                  echo "ERROR: Empty SMB password for $user" >&2
                  exit 1
                fi
                printf '%s\n%s\n' "$pass" "$pass" | ${pkgs.samba}/bin/smbpasswd -a -s "$user" >/dev/null
                ${pkgs.samba}/bin/smbpasswd -e "$user" >/dev/null
              }

              sync_smb_user "veeam" "${toString cfg.smbVeeamPasswordFile}"
              sync_smb_user "zbardwell" "${toString cfg.smbZbardwellPasswordFile}"
            ''
        }
      '';
    };

    # Windows and macOS LAN share discovery (replaces TrueNAS WSD + mDNS).
    services.samba-wsdd = {
      enable = true;
      openFirewall = false;
    };

    services.avahi = {
      enable = true;
      nssmdns4 = true;
      openFirewall = false;
      settings.publish = {
        disable-publishing = false;
        disable-user-service-publishing = false;
        publish-addresses = true;
      };
      extraServiceFiles.smb = ''
        <?xml version="1.0" standalone='no'?>
        <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
        <service-group>
          <name replace-wildcards="yes">%h</name>
          <service>
            <type>_smb._tcp</type>
            <port>445</port>
          </service>
        </service-group>
      '';
    };

    # NFSv3 + NFSv4 server matching all 9 TrueNAS export paths plus syncthing for docker-01.
    # Previously wildcard (*) exports are tightened to VLAN 99 (and VLAN 10 for Proxmox backups).
    services.nfs.server = {
      enable = true;
      nproc = 8;
      lockdPort = 4001;
      mountdPort = 4002;
      statdPort = 4000;
      exports = ''
        /mnt/hdd-pool/media                  ${cfg.allowedSubnet}(rw,sync,insecure,no_subtree_check)
        /mnt/hdd-pool/backups/proxmox        ${cfg.proxmoxIp}(rw,sync,insecure,no_subtree_check) ${cfg.proxmoxMgmtSubnet}(rw,sync,insecure,no_subtree_check)
        /mnt/hdd-pool/backups/docker01       ${cfg.dockerIp}(rw,sync,insecure,no_subtree_check,anonuid=0)
        /mnt/hdd-pool/apps/minio             ${cfg.allowedSubnet}(rw,sync,insecure,no_subtree_check,anonuid=0)
        /mnt/hdd-pool/backups/homeassistant  ${cfg.allowedSubnet}(rw,sync,insecure,no_subtree_check)
        /mnt/ssd-pool/frigate                ${cfg.allowedSubnet}(rw,sync,insecure,no_subtree_check)
        /mnt/ssd-pool/apps/paperless         ${cfg.allowedSubnet}(rw,sync,insecure,no_subtree_check)
        /mnt/ssd-pool/apps/paperless/consume ${cfg.allowedSubnet}(rw,sync,insecure,no_subtree_check)
        /mnt/ssd-pool/apps/syncthing         ${cfg.dockerIp}(rw,sync,insecure,no_subtree_check)
        /mnt/ssd-pool/photos                 ${cfg.allowedSubnet}(rw,sync,insecure,no_subtree_check)
      '';
    };

    # Ensure ZFS pools are mounted before exporting NFS or serving SMB shares on cold boot.
    systemd.services.nfs-server = {
      after = [ "zfs-mount.service" ];
      wants = [ "zfs-mount.service" ];
    };

    systemd.services.samba-smbd = {
      after = [ "zfs-mount.service" ];
      wants = [ "zfs-mount.service" ];
    };

    # Scope NFS to server + Proxmox management VLANs, and SMB to workstation + server VLANs.
    networking.firewall.extraInputRules =
      let
        smbCidrs = lib.concatStringsSep ", " cfg.allowedSmbSubnets;
        nfsCidrs = lib.concatStringsSep ", " [
          cfg.allowedSubnet
          cfg.proxmoxMgmtSubnet
        ];
      in
      ''
        ip saddr { ${nfsCidrs} } tcp dport { 111, 2049, 4000, 4001, 4002 } accept
        ip saddr { ${nfsCidrs} } udp dport { 111, 2049, 4000, 4001, 4002 } accept
        ip saddr { ${smbCidrs} } tcp dport { 139, 445, 5357 } accept
        ip saddr { ${smbCidrs} } udp dport { 137, 138, 3702, 5353 } accept
      '';

    # Expose smbclient, testparm, and smbpasswd in PATH for operations and verification.
    environment.systemPackages = [ pkgs.samba ];
  };
}
