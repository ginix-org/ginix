# What tuigreet puts in place, as providers.services rules and units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.tuigreet;
in
{
  config = lib.mkIfKernel config "programs.tuigreet" [ "linux" ] {
    providers.services.tmpfiles.rules = [
      {
        path = "/var/cache/tuigreet";
        type.directory = {
          user = "greeter";
          group = "greeter";
        };
      }
    ];
  };
}
