# what anacron puts in place, as providers.services rules and units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.anacron;
in
{
  config = lib.mkIfKernel config "services.anacron" [ "linux" ] {
    providers.services.tmpfiles.rules = [
      {
        path = "/var/spool/anacron";
        type.directory.mode = "0755";
      }
    ];
  };
}
