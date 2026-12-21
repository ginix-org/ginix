# How programs.dma runs, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.dma;
in
{
  config = lib.mkIfKernel config "programs.dma" [ "linux" ] {
    providers.scheduler.tasks.dma = {
      interval = "hourly";
      command = "${config.security.wrapperDir}/dma -q";
    };

    providers.services.tmpfiles.rules =
      map
        (path: {
          inherit path;

          # setgid mail, so a message dropped in one is group-owned by mail whoever wrote it
          type.directory = {
            mode = "2775";
            user = "root";
            group = "mail";
          };
        })
        [
          "/var/mail"
          "/var/spool/dma"
        ];
  };
}
