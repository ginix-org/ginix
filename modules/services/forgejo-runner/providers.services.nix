# how services.forgejo-runner runs, as providers.services units
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.forgejo-runner;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.forgejo-runner = {
      inherit (cfg) user group;

      description = "forgejo runner";

      # and docker, when the runner uses it
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present (
        [ "syslogd" ] ++ lib.optional (cfg.docker.enable or false) "docker"
      );

      path = cfg.extraPackages;

      type.service = {
        command = "${cfg.package}/bin/forgejo-runner daemon --config ${cfg.configFile}";

        # time for running jobs to finish
        stopTimeout = lib.mkDefault 300;
      };
    };

    # the docker socket's group, for the default user
    users.users = lib.mkIf (cfg.user == "forgejo-runner" && cfg.docker.enable or false) {
      forgejo-runner.extraGroups = [ config.services.docker.group ];
    };

    providers.services.tmpfiles.rules = lib.optional (cfg.dataDir == "/var/lib/forgejo-runner") {
      path = cfg.dataDir;
      type.directory = {
        mode = "0750";
        inherit (cfg) user group;
      };
    };
  };
}
