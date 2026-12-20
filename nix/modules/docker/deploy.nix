{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.docker.deploy;

  # GitHub's published SSH host keys (`gh api meta --jq '.ssh_keys[]'`),
  # pinned so neither deploy.sh nor the runner container trusts on first use.
  githubHostKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
    "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg="
    "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk="
  ];

  # The repo's origin is git@github.com:grutamu/homelab-docker.git over port
  # 443 (same as Ubuntu docker01's /root/.ssh/config).
  sshConfig = pkgs.writeText "root-ssh-config" ''
    Host github.com
      HostName ssh.github.com
      Port 443
      User git
      IdentityFile ~/.ssh/id_ed25519_homelab_docker
      IdentitiesOnly yes
      UserKnownHostsFile ~/.ssh/known_hosts_github
      StrictHostKeyChecking yes
  '';

  githubKnownHosts = pkgs.writeText "known_hosts_github" (
    lib.concatMapStrings (key: "github.com ${key}\n[ssh.github.com]:443 ${key}\n") githubHostKeys
  );
in
{
  options.homelab.docker.deploy = {
    enable = lib.mkEnableOption "host plumbing for docker/deploy.sh and CI runner (1Password CLI + Connect env, optional GitHub deploy key)";

    repoDir = lib.mkOption {
      type = lib.types.str;
      default = "/root/homelab";
      description = "Checkout of github.com/grutamu/homelab used by docker/deploy.sh and bind-mounted into the github-runner container.";
    };

    opConnectEnvFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        File with OP_CONNECT_HOST and OP_CONNECT_TOKEN assignments, exported
        into root login shells (replaces Ubuntu's /etc/profile.d/1password.sh).
      '';
    };

    githubDeployKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Optional private SSH key for private repo pulls (unset when pulling public github.com/grutamu/homelab over HTTPS).";
    };
  };

  config = lib.mkIf cfg.enable {
    nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "1password-cli" ];

    environment.systemPackages = [ pkgs._1password-cli ];

    # `ssh root@docker-01 'bash -l -c "…/deploy.sh"'` and starting the
    # github-runner (whose compose file passes OP_CONNECT_* through from the
    # calling shell) both rely on a root login shell carrying Connect's
    # credentials. The file is root-only, so other users silently skip it.
    environment.loginShellInit = ''
      if [ -r ${cfg.opConnectEnvFile} ]; then
        set -a
        . ${cfg.opConnectEnvFile}
        set +a
      fi
    '';

    # Optional SSH deploy key plumbing (only activated when githubDeployKeyFile is set;
    # public github.com/grutamu/homelab pulls over anonymous HTTPS without SSH keys).
    system.activationScripts.homelabDockerGitSsh = lib.mkIf (cfg.githubDeployKeyFile != null) {
      deps = [ "setupSecrets" ];
      text = ''
        if [ -r ${cfg.githubDeployKeyFile} ]; then
          install -d -m 0700 -o root -g root /root/.ssh
          install -m 0600 -o root -g root ${cfg.githubDeployKeyFile} /root/.ssh/id_ed25519_homelab_docker
          install -m 0644 -o root -g root ${sshConfig} /root/.ssh/config
          install -m 0644 -o root -g root ${githubKnownHosts} /root/.ssh/known_hosts_github
        fi
      '';
    };
  };
}
