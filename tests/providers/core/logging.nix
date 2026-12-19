# A unit's stdout and stderr reach syslog through providers.services.log, tagged with its name.
{
  pkgs,
  lib,
  backend,
  ...
}:
let
  coreLib = import ./lib.nix { inherit pkgs lib; };

  talker =
    tag:
    pkgs.writeShellScript "talker-${tag}" ''
      echo "${tag}-to-stdout"
      echo "${tag}-to-stderr" >&2
    '';
in
{
  name = "providers.logging-${backend}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ./base.nix { inherit backend coreLib; }) ];

      # the test harness sends syslog only to the console; this adds a file to read
      services.sysklogd.enable = true;
      services.sysklogd.extraConfig = "*.* /var/log/test.log";

      # each unit's output to syslog, tagged with the unit's name
      services.sissylog.enable = true;

      providers.services.units = {
        # talks once it starts, then stays up
        chatty-service = {
          type.service.command = pkgs.writeShellScript "chatty-service" ''
            ${talker "service"}
            exec ${pkgs.coreutils}/bin/sleep infinity
          '';
          requires = [ "syslogd" ];
        };

        chatty-oneshot = {
          type.oneshot.command = talker "oneshot";
          requires = [ "syslogd" ];
        };
      };
    };

  testScript = ''
    ${coreLib.prelude}

    machine.start()
    wait_booted()

    for line in ["service-to-stdout", "service-to-stderr", "oneshot-to-stdout", "oneshot-to-stderr"]:
        with subtest(f"{line} is in syslog"):
            machine.wait_until_succeeds(f"grep -h -- '{line}' /var/log/test.log", timeout=60)

    with subtest("lines are tagged with the unit's name"):
        machine.succeed("grep -h 'chatty-service.*service-to-stdout' /var/log/test.log")
        machine.succeed("grep -h 'chatty-oneshot.*oneshot-to-stderr' /var/log/test.log")

    machine.shutdown()
  '';
}
