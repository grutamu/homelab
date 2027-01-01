# `op` with read/write access to the `docker` vault, and nothing else in 1Password.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  tokenFile = config.sops.secrets.op_service_account_token.path;

  # Reads the token per call instead of exporting it from a login shell: T3 Code's
  # user unit never sees one, and this keeps the token out of every other process.
  # An OP_SERVICE_ACCOUNT_TOKEN that is already set wins.
  op = pkgs.writeShellApplication {
    name = "op";
    text = ''
      if [[ -z "''${OP_SERVICE_ACCOUNT_TOKEN:-}" && -r ${tokenFile} ]]; then
        OP_SERVICE_ACCOUNT_TOKEN=$(<${tokenFile})
        export OP_SERVICE_ACCOUNT_TOKEN
      fi
      exec ${lib.getExe pkgs._1password-cli} "$@"
    '';
  };
in
{
  environment.systemPackages = [ op ];

  # A service account rather than docker-01's Connect server, because `op` can't
  # edit items through Connect. In its own file so the token can be replaced
  # with only the public keys in .sops.yaml (docs/runbooks/gpu-host-1password.md).
  sops.secrets.op_service_account_token = {
    sopsFile = ../../../secrets/gpu-host-1password.yaml;
    owner = "zbardwell";
    mode = "0400";
  };
}
