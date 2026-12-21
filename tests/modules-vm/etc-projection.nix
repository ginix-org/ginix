# converted services run - from a store-path flag or a projected /etc.
# Their configuration is not landed in the global /etc, except the files
# PID 1 and CLI tools read by fixed path (fstab, tlp.conf, network/*,
# resolvconf.conf, vnstat.conf, keyd/*.conf), which are symlinks to the
# same generated files the units use.
#
# Flag-based daemons (bluetooth, dnsmasq, vnstat) read by store path;
# fixed-path daemons (avahi, udisks2, upower, elogind, sshguard, acpid,
# syslogd, keyd, system76-scheduler) from a projection; oneshot/shutdown units (mount from the
# generated fstab, resolvconf, ifupdown-ng, tlp) from store paths or
# projections. The booted gate requires every oneshot to succeed;
# shutdown units run at machine.shutdown() without assertions, and this
# harness has no swap device (swapon/fstrim have no runtime coverage here).
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  coreLib = import ../providers/core/lib.nix { inherit pkgs lib; };
in
{
  name = "modules.etc-projection-${backend}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ./base.nix { inherit backend; }) ];

      time.timeZone = "UTC";

      services = {
        dbus.enable = true;
        avahi.enable = true;
        udisks2.enable = true;
        upower.enable = true;
        elogind.enable = true;
        bluetooth.enable = true;
        dnsmasq.enable = true;
        vnstat = {
          enable = true;
          settings.Interface = "lo";
        };
        sshguard = {
          enable = true;
          settings.FILES = [ "/var/log/auth.log" ];
        };
        acpid = {
          enable = true;
          handlers.power = {
            event = "button/power.*";
            action = "true";
          };
        };
        keyd = {
          enable = true;
          keyboards.default = {
            ids = [ "*" ];
            settings.main.capslock = "overload(control, esc)";
          };
        };
        system76-scheduler = {
          enable = true;
          configFile = "${pkgs.system76-scheduler}/data/config.kdl";
        };
      };

      programs.resolvconf.enable = true;
      services.tlp.enable = true;

      providers.services.units.booted = coreLib.bootedUnit config.providers.services.units;

      # a compound command under a projection: booted requires it, so it
      # only passes if the shell wrap runs the whole command projected
      providers.services.units.etc-compound-probe = {
        description = "compound command under a projection";
        requires = config.providers.services.lib.present [ "syslogd" ];
        type.oneshot = {
          command = "test -f /etc/probe.conf && : > /run/etc-compound-ok";
          etc = config.system.build.etcProjection {
            links."probe.conf" = pkgs.writeText "etc-probe.conf" "projected\n";
          };
        };
      };

      # sshguard tails this file; nothing writes it in a test machine
      providers.services.tmpfiles.rules = [
        {
          path = "/var/log/auth.log";
          type.file = { };
        }
      ];
    };

  testScript = ''
    machine.start()
    machine.wait_until_succeeds("test -e ${coreLib.bootedMarker}", timeout=120)

    with subtest("the global /etc has none of the converted entries"):
        for path in [
            "avahi/avahi-daemon.conf",
            "udisks2/udisks2.conf",
            "UPower/UPower.conf",
            "elogind/logind.conf.d/00-nixos.conf",
            "elogind/sleep.conf.d/00-nixos.conf",
            "sshguard.conf",
            "acpi/events/power",
            "syslog.conf",
            "syslog.d/nixos.conf",
            "bluetooth/main.conf",
            "dnsmasq.conf",
            "system76-scheduler/config.kdl",
            "zoneinfo",
        ]:
            machine.fail(f"test -e /etc/{path} || test -L /etc/{path}")

        # the timezone still lands, as a direct symlink into the tzdata store
        machine.succeed("readlink /etc/localtime | grep -q zoneinfo")

        # fstab, tlp.conf, network/*, resolvconf.conf, vnstat.conf and
        # keyd/*.conf are linked in for the readers that cannot name a
        # store path (finit as PID 1, interactive mount/swapon, tlp-stat,
        # ifquery/ifup, the resolvconf callers by name, the vnstat client,
        # `keyd check` with no files); they are symlinks to the same
        # generated files the units use, and the tools work
        for path in ["fstab", "tlp.conf", "network/interfaces", "network/ifupdown-ng.conf", "resolvconf.conf", "vnstat.conf", "keyd/default.conf"]:
            machine.succeed(f"test -L /etc/{path} && test -e /etc/{path}")
        # no farm /etc/mtab (finit recreates its own): readers use
        # /proc/self/mounts, as on the s6-rc row where it stays absent
        # /etc/locale.conf is systemd-only; logins get the locale from pam_env
        machine.fail("test -e /etc/locale.conf")
        machine.succeed("grep -q '^LANG OVERRIDE=en_US.UTF-8' /etc/security/pam_env.conf")
        machine.succeed("mount -a")
        machine.succeed("df / >/dev/null")
        machine.succeed("findmnt / >/dev/null")
        machine.succeed("tlp-stat >/dev/null")
        machine.succeed("ifquery eth0 >/dev/null")
        machine.succeed("${lib.getExe pkgs.keyd} check")

    with subtest("projected daemons run in their own mount namespace, config in place"):
        for name, path in [
            ("avahi-daemon", "avahi/avahi-daemon.conf"),
            ("udisksd", "udisks2/udisks2.conf"),
            ("upowerd", "UPower/UPower.conf"),
            ("elogind", "elogind/logind.conf.d/00-nixos.conf"),
            ("sshguard", "sshguard.conf"),
            ("acpid", "acpi/events/power"),
            ("syslogd", "syslog.conf"),
            ("keyd", "keyd/default.conf"),
            # comm is truncated to 15 chars
            ("system76-schedu", "system76-scheduler/config.kdl"),
        ]:
            machine.wait_until_succeeds(f"pgrep -x {name}", timeout=60)
            # any instance: dbus activation may start an unprojected duplicate
            machine.succeed(
                f"for pid in $(pgrep -x {name}); do"
                f" test -e /proc/$pid/root/etc/{path}"
                " && test $(readlink /proc/$pid/ns/mnt) != $(readlink /proc/1/ns/mnt) && exit 0;"
                " done; exit 1"
            )

    with subtest("a compound command runs projected"):
        machine.succeed("test -e /run/etc-compound-ok")

    with subtest("tlp's suspend/resume hooks carry their projection"):
        # hooks are inlined shell lines in elogind's system-sleep script, which
        # elogind's projection copies in; the actions name etc-exec and the tlp
        # projection explicitly rather than reading a global tlp.conf
        machine.succeed(
            "pid=$(pgrep -x elogind | head -n 1); test -n $pid"
            " && grep -q 'etc-exec' /proc/$pid/root/etc/elogind/system-sleep/hooks"
            " && grep -q 'etc-projection' /proc/$pid/root/etc/elogind/system-sleep/hooks"
            " && grep -q '/tlp suspend' /proc/$pid/root/etc/elogind/system-sleep/hooks"
            " && grep -q '/tlp resume' /proc/$pid/root/etc/elogind/system-sleep/hooks"
        )

    with subtest("flag-based daemons run on their store-path configs"):
        for name in ["bluetoothd", "dnsmasq", "vnstatd"]:
            machine.wait_until_succeeds(f"pgrep -x {name}", timeout=60)

    machine.shutdown()
  '';
}
