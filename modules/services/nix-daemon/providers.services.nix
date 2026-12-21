# services.nix-daemon as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.nix-daemon;
in
{
  config = lib.mkIfKernel config "services.nix-daemon" [ "linux" "freebsd" ] {
    providers.services.units.nix-daemon = {
      description = "nix daemon";

      # nix.conf's source, so a change restarts the daemon
      type.service.reloadTriggers = [ cfg.configFile ];

      type.service = {
        command = "${cfg.package}/bin/nix-daemon --daemon";

        # Ready when it accepts connections. The socket exists from bind(), before listen(), so
        # `waitFor.socket` connects rather than checking the path.
        readiness = [ { waitFor.socket.path = "/nix/var/nix/daemon-socket/socket"; } ];
      };

      environment.CURL_CA_BUNDLE = config.security.pki.caBundle;

      # nothing early builds; whatever does requires this unit
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];
    };

    # a name to require; the same gate as `nix-daemon`'s readiness
    providers.services.units.nix-daemon-socket = {
      description = "the nix daemon is accepting connections";
      requires = [ "nix-daemon" ];

      type.oneshot.command = lib.getExe' pkgs.coreutils "true";
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/nix/var";
        type.directory.mode = "0755";
      }
      {
        path = "/nix/var/nix/daemon-socket";
        type.directory.mode = "0755";
      }
      {
        type = "directory";
        path = "/nix/var/nix/gcroots";
      }
      {
        path = "/nix/var/nix/gcroots/tmp";
        type.remove.recursive = true;
      }
      {
        path = "/nix/var/nix/temproots";
        type.remove.recursive = true;
      }

      # so the running and booted systems are not garbage-collected out from under the machine
      {
        path = "/nix/var/nix/gcroots/booted-system";
        type.symlink.argument = "/run/booted-system";
      }
      {
        path = "/nix/var/nix/gcroots/current-system";
        type.symlink.argument = "/run/current-system";
      }
    ];
  };
}
