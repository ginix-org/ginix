# services.sessiond-hooks as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.sessiond-hooks;
  format = pkgs.formats.toml { };
in
{
  config = lib.mkIfKernel config "services.sessiond-hooks" [ "linux" ] {
    # one unit per hook, each its own sessiond-hooks process
    providers.services.units = lib.mapAttrs' (
      name: hook:
      lib.nameValuePair "sessiond-hooks-${name}" {
        inherit (hook) enable;
        description = "sessiond per-user hook: ${name}";

        # a sessiond client, over the bus
        requires = [ "sessiond" ];

        type.service.command = lib.escapeShellArgs [
          (lib.getExe cfg.package)
          "--log-target"
          "syslog"
          "--config"
          "${format.generate "sessiond-hooks-${name}.toml" hook.settings}"
        ];

        environment = {
          LOG_LEVEL = if cfg.debug then "debug" else lib.mkDefault "info";
        };
      }
    ) cfg.hooks;
  };
}
