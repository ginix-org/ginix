# How programs.cosmic-greeter runs, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.cosmic-greeter;
in
{
  config = lib.mkIfKernel config "programs.cosmic-greeter" [ "linux" ] {
    providers.services.units.cosmic-greeter-daemon = {
      description = "COSMIC greeter D-Bus daemon";

      # the bus: the daemon is a client of it
      requires = [ "dbus" ];

      type.service = {
        command = lib.getExe' cfg.package "cosmic-greeter-daemon";

        # `fork`: the daemon does not report readiness
        readiness = [ "fork" ];
      };
    };

    # greetd waits for the greeter's daemon (greetd's own unit names the seat and session
    # managers)
    providers.services.units.greetd.requires = [
      "accounts-daemon"
      "cosmic-greeter-daemon"
    ];

    providers.services.tmpfiles.rules = [
      {
        path = "/run/cosmic-greeter";
        type.directory = {
          mode = "0755";
          user = "cosmic-greeter";
          group = "cosmic-greeter";
        };
      }
      {
        path = "/var/lib/cosmic-greeter";
        type.directory = {
          mode = "0750";
          user = "cosmic-greeter";
          group = "cosmic-greeter";
        };
      }
    ];
  };
}
