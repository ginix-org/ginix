# How programs.regreet runs, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.regreet;
in
{
  config = lib.mkIfKernel config "programs.regreet" [ "linux" ] {
    # regreet reads the user list from accounts-daemon over the bus
    providers.services.units.greetd.requires = [ "accounts-daemon" ];

    providers.services.tmpfiles.rules =
      map
        (path: {
          inherit path;
          type.directory = {
            mode = "0755";
            user = "greeter";
            group = "greeter";
          };
        })
        [
          "/var/log/regreet"
          "/var/lib/regreet"
        ];
  };
}
