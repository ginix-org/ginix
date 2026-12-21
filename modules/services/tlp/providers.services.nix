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
  config = lib.mkIf cfg.enable {
    providers.services.units.tlp-start = {
      description = "tlp system startup";

      # early, so the power policy is in place before much runs
      requires = [ "tmpfiles-setup" ];

      # the projection path is in the applied command, so a changed
      # tlp.conf re-runs it on switch
      type.oneshot = {
        command = pkgs.writeShellScript "tlp-start" ''
          exec ${tlpExe} init start
        '';
        etc = cfg.etcProjection;
      };
    };

    # requires dbus: it takes a name on the system bus
    providers.services.units.tlp-pd = lib.mkIf cfg.pd.enable {
      description = "tlp power profiles daemon";

      requires = [ "dbus" ];

      type.service.command = lib.getExe cfg.pd.package;
    };

    providers.services.units.tlp-stop = {
      description = "tlp system shutdown";

      type.shutdown = {
        command = "${tlpExe} init stop";
        etc = cfg.etcProjection;
      };
    };

    providers.services.tmpfiles.rules = [
      {
        type = "directory";
        path = "/var/lib/tlp";
      }
    ];
  };
}
