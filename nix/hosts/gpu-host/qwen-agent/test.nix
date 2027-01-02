# VM test of the Qwen sandbox (nix/hosts/gpu-host/qwen-agent): `nix build .#checks.x86_64-linux.qwen-agent -L`
# Needs /dev/kvm, so CI doesn't run it. `claude` is a stand-in that runs its arguments.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "qwen-agent";

  nodes.gpu =
    { pkgs, ... }:
    {
      imports = [ ./. ];
      networking.nftables.enable = true;
      documentation.doc.enable = false; # see ../default.nix
      security.sudo.wheelNeedsPassword = false;
      users.users.zbardwell = {
        isNormalUser = true;
        uid = 1000;
        extraGroups = [ "wheel" ];
      };
      environment.systemPackages = [
        pkgs.git
        pkgs.netcat
        pkgs.python3
      ];
      homelab.qwenAgent = {
        enable = true;
        user = "zbardwell";
        repository = "/home/zbardwell/homelab";
        sshHosts = [ "192.168.99.41" ];
        package = pkgs.writeShellApplication {
          name = "claude";
          text = ''exec "$@"'';
        };
      };
      networking.interfaces.eth1.ipv4.routes =
        map
          (address: {
            inherit address;
            prefixLength = 32;
            via = "192.168.1.2";
          })
          [
            "192.168.99.41"
            "192.168.10.10"
            "100.64.7.7"
            "203.0.113.5"
          ];
      # The model, T3 Code, and something on another local port
      systemd.services = builtins.listToAttrs (
        map
          (port: {
            name = "listen-${toString port}";
            value = {
              wantedBy = [ "multi-user.target" ];
              script = "${pkgs.socat}/bin/socat TCP-LISTEN:${toString port},bind=127.0.0.1,reuseaddr,fork SYSTEM:'echo open'";
            };
          })
          [
            8090
            3773
            5432
          ]
      );
    };

  # One machine that plays every other host
  nodes.lab =
    { pkgs, lib, ... }:
    {
      networking.firewall.enable = false;
      networking.interfaces.eth1.ipv4.addresses = lib.mkAfter (
        map
          (address: {
            inherit address;
            prefixLength = 32;
          })
          [
            "192.168.99.41"
            "192.168.10.10"
            "100.64.7.7"
            "203.0.113.5"
          ]
      );
      systemd.services = builtins.listToAttrs (
        map
          (port: {
            name = "listen-${toString port}";
            value = {
              wantedBy = [ "multi-user.target" ];
              script = "${pkgs.socat}/bin/socat TCP-LISTEN:${toString port},reuseaddr,fork SYSTEM:'echo open'";
            };
          })
          [
            22
            443
            8123
          ]
      );
    };

  testScript = ''
    import shlex

    start_all()
    gpu.wait_for_unit("multi-user.target")
    lab.wait_for_unit("multi-user.target")
    gpu.succeed("nft list table inet qwen-agent")

    def user(cmd, cwd="/home/zbardwell"):
        return f"su - zbardwell -c {shlex.quote(f'cd {cwd} && {cmd}')}"

    gpu.succeed(user("git init -qb main homelab && cd homelab && git config user.name u && git config user.email u@example.org "
                     "&& mkdir -p .claude/skills && touch .claude/skills/old && echo '{}' > .claude/settings.json && git add . && git commit -qm init && git worktree add -q ../wt -b feat"))
    gpu.succeed(user("git config --global user.name Somebody && git config --global user.email somebody@example.org && mkdir -p .ssh && echo admin > .ssh/truenas && echo ro > .ssh/homelab-ro"))

    def qwen(cmd, cwd="/home/zbardwell/wt"):
        return user(f"claude-qwen bash -c {shlex.quote(cmd)}", cwd)

    def reach(host, port):
        return f"timeout 5 nc -w 3 {host} {port} < /dev/null | grep -q open"

    with subtest("the user itself reaches every address, so a refusal below is the firewall"):
        for host, port in (("192.168.99.41", 22), ("192.168.99.41", 443), ("192.168.10.10", 22), ("100.64.7.7", 22), ("203.0.113.5", 443), ("203.0.113.5", 8123), ("127.0.0.1", 3773)):
            gpu.wait_until_succeeds(user(reach(host, port)), timeout=30)

    with subtest("the session reaches what it needs"):
        for host, port in (("127.0.0.1", 8090), ("192.168.99.41", 22), ("203.0.113.5", 443)):
            gpu.succeed(qwen(reach(host, port)))

    with subtest("and nothing else"):
        for host, port in (("100.64.7.7", 22), ("100.64.7.7", 443), ("192.168.10.10", 22), ("192.168.99.41", 443), ("203.0.113.5", 22),
                           ("203.0.113.5", 8123), ("127.0.0.1", 3773), ("127.0.0.1", 5432), ("127.0.0.1", 22)):
            gpu.fail(qwen(reach(host, port)))

    with subtest("it can't leave its group or become root"):
        assert gpu.succeed(qwen("id -u; id -g")).split() == ["1000", "1090"]
        # the user's other groups (wheel, docker) have no meaning in here: they show as 65534
        assert set(gpu.succeed(qwen("id -G")).split()) <= {"1090", "65534"}
        gpu.succeed(qwen("python3 -c 'import os; os.setresgid(1090, 1090, 1090)'"))
        gpu.fail(qwen("python3 -c 'import os; os.setresgid(1000, 1000, 1000)'"))
        gpu.fail(qwen("sudo -n true"))
        gpu.fail(qwen("newgrp users < /dev/null && test $(id -g) != 1090"))
        # a nested namespace changes the number it sees, not the one the firewall sees
        gpu.fail(qwen(f"unshare -Ur bash -c {shlex.quote(reach('100.64.7.7', 22))}"))

    with subtest("files"):
        gpu.succeed(qwen("echo x > a && git add a && git commit -qm a"))
        assert "Somebody" in gpu.succeed(user("git log -1 --format=%an feat", "/home/zbardwell/homelab"))
        gpu.succeed(qwen("cat ~/.ssh/homelab-ro"))
        gpu.fail(qwen("cat ~/.ssh/truenas"))
        gpu.fail(qwen("ls /home/zbardwell/homelab/.claude"))
        for path in ("/home/zbardwell/homelab/.git/config", "/home/zbardwell/homelab/.git/hooks/post-checkout", ".git", ".claude/settings.json",
                     ".claude/settings.local.json", "/etc/claude-code/managed-settings.json", "$CLAUDE_CONFIG_DIR/settings.json"):
            gpu.fail(qwen(f"echo x >> {path}"))
        gpu.succeed(qwen("echo x > .claude/skills/new"))

    with subtest("other folders"):
        gpu.fail(qwen("touch x", "/home/zbardwell/homelab"))
        gpu.succeed(qwen("test -e .claude/settings.json", "/home/zbardwell/homelab"))
        gpu.succeed(user("git init -q other"))
        assert "Qwen only works there" in gpu.fail(qwen("true", "/home/zbardwell/other") + " 2>&1")
        gpu.succeed(qwen("test -z \"$(ls -A)\"", "/home/zbardwell"))
        # a folder that only claims to be a worktree
        gpu.succeed(user("mkdir fake && cp wt/.git fake/.git"))
        assert "Qwen only works there" in gpu.fail(qwen("true", "/home/zbardwell/fake") + " 2>&1")

    with subtest("the environment is not passed on"):
        gpu.succeed(user("SECRET_TOKEN=x ANTHROPIC_API_KEY=x CLAUDE_CODE_OAUTH_TOKEN=x CLAUDE_CODE_ENTRYPOINT=t3 claude-qwen bash -c "
                         + shlex.quote("! env | grep -E 'TOKEN|API_KEY' && test $CLAUDE_CODE_ENTRYPOINT = t3"), "/home/zbardwell/wt"))

    with subtest("nothing is left running when the starter is killed"):
        gpu.execute(user("(claude-qwen sleep 4242 & echo $! > /tmp/pid) > /dev/null 2>&1", "/home/zbardwell/wt"))
        gpu.wait_until_succeeds("pgrep -f '^sleep 4242'", timeout=20)
        gpu.succeed("kill -9 $(cat /tmp/pid)")
        gpu.wait_until_fails("pgrep -f '^sleep 4242'", timeout=20)

    with subtest("no firewall, no session"):
        gpu.succeed("nft delete table inet qwen-agent")
        assert "not loaded" in gpu.fail(qwen("true") + " 2>&1")
  '';
}
