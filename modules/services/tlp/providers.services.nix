# services.tlp as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.tlp;
  tlpExe = lib.getExe cfg.package;

in
{
  config = lib.mkIfKernel config "services.tlp" [ "linux" ] {
    providers.services.units.tlp-start = {
      description = "tlp system startup";

      # early, so the power policy is in place before much runs
      requires = [ "tmpfiles-setup" ];

      # The config path is in the script, so a changed tlp.conf changes the unit and a switch
      # re-runs it.
      type.oneshot.command = pkgs.writeShellScript "tlp-start" ''
        # applied again whenever this changes: ${cfg.configFile}
        exec ${tlpExe} init start
      '';
    };

    # requires dbus: it takes a name on the system bus
    providers.services.units.tlp-pd = lib.mkIf cfg.pd.enable {
      description = "tlp power profiles daemon";

      requires = [ "dbus" ];

      type.service.command = lib.getExe cfg.pd.package;
    };

    providers.services.units.tlp-stop = {
      description = "tlp system shutdown";

      type.shutdown.command = "${tlpExe} init stop";
    };

    providers.services.tmpfiles.rules = [
      {
        type = "directory";
        path = "/var/lib/tlp";
      }
    ];
  };
}
