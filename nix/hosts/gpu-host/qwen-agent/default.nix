# `claude-qwen`: Claude Code on the local model, in a sandbox with its own firewall rules.
# What it may do and why: docs/runbooks/local-llm-ops.md. T3 Code runs it as the "Qwen" provider.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.qwenAgent;
  python = "${pkgs.python3}/bin/python3";

  # Managed settings win over everything the model or a repository can write.
  managedSettings = {
    # QEngine speaks the Anthropic API itself: no cliproxy, no key, works when docker-01 is down.
    apiKeyHelper = "${pkgs.coreutils}/bin/echo local";
    env = {
      ANTHROPIC_BASE_URL = cfg.modelUrl;
      ANTHROPIC_MODEL = cfg.model;
      ANTHROPIC_DEFAULT_FABLE_MODEL = cfg.model;
      ANTHROPIC_DEFAULT_OPUS_MODEL = cfg.model;
      ANTHROPIC_DEFAULT_SONNET_MODEL = cfg.model;
      ANTHROPIC_DEFAULT_HAIKU_MODEL = cfg.model;
      CLAUDE_CODE_SUBAGENT_MODEL = cfg.model;
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
      DISABLE_AUTOUPDATER = "1";
    };
    # T3 Code offers every session its own tools and the MCP portal. Both can act
    # outside this sandbox: start a cloud model, merge, change Home Assistant.
    allowedMcpServers = [ ];
    allowManagedHooksOnly = true;
    attribution = {
      commit = "";
      pr = "";
    };
    permissions.deny = [
      "mcp__*"
      "Bash(git push*)"
      "Bash(gh pr merge*)"
      "Bash(sudo *)"
    ];
    hooks.PreToolUse = [
      {
        matcher = "Bash|Read|Grep|Glob|Write|Edit|MultiEdit|NotebookEdit|mcp__.*";
        hooks = [
          {
            type = "command";
            command = "${python} -I ${./guard.py}";
          }
        ];
      }
    ];
  };

  launcherConfig = {
    inherit (cfg) user group;
    home = config.users.users.${cfg.user}.home;
    repo = cfg.repository;
    sudo = "/run/wrappers/bin/sudo";
    bwrap = lib.getExe pkgs.bubblewrap;
    nft = lib.getExe pkgs.nftables;
    git = lib.getExe pkgs.git;
    claude = lib.getExe cfg.package;
    managed = "${pkgs.linkFarm "qwen-agent-managed" {
      "managed-settings.json" = pkgs.writeText "managed-settings.json" (builtins.toJSON managedSettings);
      "CLAUDE.md" = ./CLAUDE.md;
    }}";
    sshConfig = "${pkgs.writeText "ssh_config" "Host *\n  ForwardAgent no\n"}";
    emptySettings = "${pkgs.writeText "settings.json" "{}\n"}";
  };

  # -I: nothing from the environment or the current folder decides what this runs
  launcher = pkgs.writeTextFile {
    name = "claude-qwen";
    destination = "/bin/claude-qwen";
    executable = true;
    text = ''
      #!${python} -I
      CONFIG = __import__("json").loads(${builtins.toJSON (builtins.toJSON launcherConfig)})
      ${builtins.readFile ./claude-qwen.py}'';
  };
in
{
  options.homelab.qwenAgent = {
    enable = lib.mkEnableOption "`claude-qwen`, a sandboxed Claude Code on the local model";
    user = lib.mkOption {
      type = lib.types.str;
      description = "User who starts it. Needs sudo; the session itself can't use it.";
    };
    group = lib.mkOption {
      type = lib.types.str;
      default = "qwen-agent";
      description = "Group the session runs as, which is what the firewall looks at.";
    };
    gid = lib.mkOption {
      type = lib.types.int;
      default = 1090;
      description = "Its number. Fixed, because the firewall rules are checked at build time, without the group.";
    };
    repository = lib.mkOption {
      type = lib.types.str;
      description = "Repository whose worktrees the session may change.";
    };
    package = lib.mkPackageOption pkgs "claude-code" { };
    model = lib.mkOption {
      type = lib.types.str;
      default = "qwen4-35b-a3b";
    };
    modelUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:8090";
    };
    sshHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "Hosts that accept the read-only `homelab-ro` key.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.networking.nftables.enable;
        message = "homelab.qwenAgent needs networking.nftables: its network limits are an nftables table.";
      }
    ];

    users.groups.${cfg.group}.gid = cfg.gid;
    environment.systemPackages = [ launcher ];
    # The sandbox mounts its own settings here
    systemd.tmpfiles.rules = [ "d /etc/claude-code 0755 root root -" ];
    # Don't send the whole command line of every session to the system log
    security.sudo.extraConfig = "Defaults!${lib.getExe pkgs.bubblewrap} !syslog";

    # Before Docker's DNAT (-100), so the addresses are the ones the session asked for.
    networking.nftables.tables.qwen-agent = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority -150; policy accept;
          meta skgid != ${toString cfg.gid} accept
          ct state established,related accept

          # Tailscale first: Tailscale SSH needs no key, so hiding the keys is not enough
          ip daddr 100.64.0.0/10 counter reject
          ip6 daddr fc00::/7 counter reject

          # This machine: the model, its metrics, DNS, and ports its own tests open
          ip daddr 127.0.0.53 meta l4proto { tcp, udp } th dport 53 accept
          ip daddr 127.0.0.0/8 tcp dport { 8090, 9393, 32768-60999 } accept
          ip6 daddr ::1 tcp dport 32768-60999 accept
          oifname "lo" counter reject

          ip daddr { ${lib.concatStringsSep ", " cfg.sshHosts} } tcp dport 22 accept
          ip daddr { 0.0.0.0/8, 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } counter reject
          ip6 daddr { ::/127, fe80::/10, ff00::/8 } counter reject
          tcp dport { 80, 443 } accept
          counter reject
        }
      '';
    };
  };
}
