# What pmount puts in place, as providers.services rules and units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.pmount;
in
{
  config = lib.mkIfKernel config "programs.pmount" [ "linux" ] {
    providers.services.tmpfiles.rules = [
      {
        type = "directory";
        path = "/media";
      }
    ];
  };
}
