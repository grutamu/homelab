{
  config,
  lib,
  ...
}:
let
  cfg = config.homelab.storage.scrutiny;
in
{
  options.homelab.storage.scrutiny = {
    enable = lib.mkEnableOption "Scrutiny SMART collector sending disk telemetry to docker-01";

    apiEndpoint = lib.mkOption {
      type = lib.types.str;
      default = "http://192.168.99.41:8080";
      description = "Scrutiny web/API endpoint on docker-01 (update once scrutiny-web is deployed).";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "hourly";
      description = "systemd OnCalendar schedule for SMART collection.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.scrutiny.collector = {
      enable = true;
      schedule = cfg.schedule;
      settings = {
        api.endpoint = cfg.apiEndpoint;
      };
    };
  };
}
