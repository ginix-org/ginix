# how services.dbus runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.dbus;
in
{
  config = lib.mkIfKernel config "services.dbus" [ "linux" ] {
    # users.groups.messagebus.gid = config.ids.gids.messagebus;
    users.groups = {
      messagebus = { };
    };

    providers.services.units.dbus = {
      description = "d-bus message bus daemon";

      # generates the machine-id before starting
      type.service = {
        command = pkgs.writeShellScript "dbus-daemon" ''
          ${cfg.package}/bin/dbus-uuidgen --ensure
          exec ${cfg.package}/bin/dbus-daemon --nofork --system --syslog-only
        '';

        # ready once listening, not once running: sd_notify where the backend observes it,
        # otherwise the socket
        readiness = [
          "notify"
          { waitFor.socket.path = "/run/dbus/system_bus_socket"; }
        ];

        # A restart drops every client's connection, so a change reloads the configuration. A
        # new dbus-daemon binary waits for the next boot.
        reload = "${cfg.package}/bin/dbus-send --system --type=method_call --dest=org.freedesktop.DBus / org.freedesktop.DBus.ReloadConfig";
      };

      environment = lib.optionalAttrs cfg.debug { DBUS_VERBOSE = "1"; };

      # /run/dbus comes from `tmpfiles-setup`
      requires = [ "tmpfiles-setup" ];
    };

    providers.services.tmpfiles.rules =
      map
        (path: {
          inherit path;
          type.directory = {
            mode = "0755";
            user = "messagebus";
            group = "messagebus";
          };
        })
        [
          "/run/dbus"
          "/run/lock/subsys"
          "/var/lib/dbus"
          "/tmp/dbus"
        ]
      ++ [
        {
          path = "/etc/machine-id";
          type.symlink.argument = "/var/lib/dbus/machine-id";
        }
      ];
  };
}
