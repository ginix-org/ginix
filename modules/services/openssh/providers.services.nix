# services.openssh as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.openssh;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.ssh-keygen = {
      description = "generate ssh host keys";

      # before anything can serve with them, and after the filesystem they are kept on
      requires = [ "tmpfiles-setup" ];

      # Generated in a temporary directory and written through the path. ssh-keygen prompts if the
      # path exists even when empty, and the path may be a bind mount (persisted keys) that cannot
      # be removed.
      type.oneshot.command = pkgs.writeShellScript "ssh-keygen.sh" ''
        set -eu

        if [ -s "${cfg.hostKeyPath}" ]; then
          exit 0
        fi

        # before writing, so the private key is never readable by others
        umask 0077

        tmp="$(${lib.getExe' pkgs.coreutils "mktemp"} -d)"
        trap '${lib.getExe' pkgs.coreutils "rm"} -rf "$tmp"' EXIT

        ${cfg.package}/bin/ssh-keygen -q -t ed25519 -f "$tmp/key" -N ""

        # set each mode explicitly: an existing path, such as a bind mount, keeps its old mode
        ${lib.getExe' pkgs.coreutils "cat"} "$tmp/key" > "${cfg.hostKeyPath}"
        ${lib.getExe' pkgs.coreutils "chmod"} 0600 "${cfg.hostKeyPath}"

        ${lib.getExe' pkgs.coreutils "cat"} "$tmp/key.pub" > "${cfg.hostKeyPath}.pub"
        ${lib.getExe' pkgs.coreutils "chmod"} 0644 "${cfg.hostKeyPath}.pub"

        # a power loss before the keys reach disk leaves them empty
        ${lib.getExe' pkgs.coreutils "sync"} "${cfg.hostKeyPath}" "${cfg.hostKeyPath}.pub"
      '';
    };

    providers.services.units.sshd = {
      description = "openssh daemon";

      # the keys, so the daemon never serves a temporary identity; the logger; the firewall, if any
      requires = [
        "tmpfiles-setup"
        "ssh-keygen"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service = {
        command = "${cfg.package}/bin/sshd -D -f ${cfg.configFile}";

        # `waitFor.path`, not `waitFor.pidfile`: with `-D` sshd writes the pid file without forking
        readiness.waitFor.path.path = "/run/sshd.pid";

        # no reload: sshd re-execs on SIGHUP with its startup argv, i.e. the
        # old -f store path; a restart drops the listener, not live sessions
      };
    };

    providers.services.tmpfiles.rules = [
      {
        path = builtins.dirOf cfg.hostKeyPath;
        type.directory.mode = "0755";
      }
    ];
  };
}
