# services.ytdl-sub as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.ytdl-sub;
in
{
  config = lib.mkIfKernel config "services.ytdl-sub" [ "linux" "freebsd" ] {

    providers.scheduler.tasks = {
      ytdl-sub = {
        inherit (cfg) interval user;
        persistent = true;
        randomDelay = true;

        command = "${lib.getExe cfg.package} ${lib.escapeShellArgs cfg.extraArgs} sub ${cfg.format.generate "subscriptions.yaml" cfg.subscriptions}";
      };
    };

    providers.services.tmpfiles.rules =
      let
        owned = path: {
          inherit path;
          type.directory = {
            mode = "0750";
            inherit (cfg) user group;
          };
        };
      in
      lib.optional (cfg.settings.configuration.persist_logs.logs_directory == "/var/log/ytdl-sub") (
        owned "/var/log/ytdl-sub"
      )
      ++ lib.optional (cfg.settings.configuration.working_directory == "/run/ytdl-sub") (
        owned "/run/ytdl-sub"
      )
      ++ lib.optional (cfg.settings.configuration.lock_directory == "/run/lock/ytdl-sub") (
        owned "/run/lock/ytdl-sub"
      );
  };
}
