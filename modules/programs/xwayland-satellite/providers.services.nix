# What xwayland-satellite puts in place, as providers.services rules and units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.xwayland-satellite;
in
{
  config = lib.mkIfKernel config "programs.xwayland-satellite" [ "linux" ] {
    providers.services.tmpfiles.rules =
      lib.concatMap
        (path: [
          {
            inherit path;
            type.remove.recursive = true;
          }
          {
            inherit path;
            type.directory.mode = "1777";
          }
        ])
        [
          "/tmp/.X11-unix"
          "/tmp/.ICE-unix"
          "/tmp/.XIM-unix"
          "/tmp/.font-unix"
        ]
      ++ [
        # a lock naming a server which is no longer running
        {
          type = "remove";
          path = "/tmp/.X[0-9]*-lock";
        }
      ];
  };
}
