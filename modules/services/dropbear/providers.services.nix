# how services.dropbear runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.dropbear;
  stateDir = "/var/lib/dropbear";

in
{
  config = lib.mkIfKernel config "services.dropbear" [ "linux" ] {
    providers.services.units.dropbear-keygen = {
      description = "generate ssh host keys";

      # after the filesystem the keys are kept on
      requires = [ "tmpfiles-setup" ];

      type.oneshot.command =
        let
          script = lib.concatMapStringsSep "\n" (key: ''
            if ! [ -s "${key.path}" ]; then
              ${cfg.package}/bin/dropbearkey -t ${key.type} -f "${key.path}" ${
                lib.optionalString (key.bits != null) "-s ${toString key.bits}"
              } ${lib.optionalString (key.comment != null) "-C \"${key.comment}\""}
            fi
          '') config.services.dropbear.hostKeys;
        in
        pkgs.writeShellScript "ssh-keygen.sh" script;
    };

    providers.services.units.dropbear = {
      description = "dropbear ssh daemon";

      # the host keys, the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
        "dropbear-keygen"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service.command = "${cfg.package}/bin/dropbear -F " + lib.escapeShellArgs cfg.extraArgs;

      # TODO: dropbear doesn't use PAM so we need to keep these variables in sync with security.pam.environment!
      # NOTE: dropbear will only respect PATH and LD_LIBRARY_PATH
      path = [
        (dirOf config.security.wrapperDir)
        "/run/current-system/sw"
      ];
    };

    providers.services.tmpfiles.rules = [
      {
        path = stateDir;
        type.directory.mode = "0755";
      }
    ];
  };
}
