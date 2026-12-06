# how services.forgejo-runner runs, as providers.services units
#
# Separated from the module's own options and configuration so that what this module asks of
# the service contract is in one place, the same way a module implementing a `providers.*`
# contract keeps its implementation in a file named for it.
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

      # `net/route/default` was a finit netlink condition, and `network-online` is the portable
      # unit which means the same. Docker when the runner drives it.
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present (
        [ "syslogd" ] ++ lib.optional (cfg.docker.enable or false) "docker"
      );

      path = cfg.extraPackages;

      type.service = {
        command = "${cfg.package}/bin/forgejo-runner daemon --config /etc/forgejo-runner/config.yml";

        # running jobs are given time to finish. finit's `restart-sec = 10` has no counterpart:
        # restart pacing is each implementation's own.
        stopTimeout = lib.mkDefault 300;

        reloadTriggers = [ config.environment.etc."forgejo-runner/config.yml".source ];
      };
    };

    # finit's `extra-groups`: the docker socket's group goes on the user, which is where every
    # implementation reads supplementary groups from. A user of your own has to be given it the
    # same way.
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
