# A set of units as dinit services: each unit, its logger (`<name>-log`) and its readiness
# companion (`<name>-ready`). The system, each user's tree and the initrd build theirs with it.
{
  pkgs,
  lib,
}:
let
  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };

  # env-file format: unquoted `NAME=value` lines
  envFormat = pkgs.formats.keyValue {
    mkKeyValue = k: v: "${k}=${toString v}";
  };
in
rec {
  settingsFormat = import ./format.nix { inherit pkgs lib; };

  # Edges are `depends-ms`: the dependency must start once, and may stop later without
  # affecting this unit. This matches the contract.

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};
  readinessOf = unit: lib.head (lib.attrNames (variantOf unit).readiness);

  waitKindOf =
    unit:
    if kindOf unit == "service" && readinessOf unit == "waitFor" then
      lib.head (lib.attrNames (variantOf unit).readiness.waitFor)
    else
      null;

  # dinit handles pidfile readiness itself (bgprocess). Other waitFor kinds get a companion
  # `<name>-ready` unit that waits, and dependants' edges point at it.
  needsWaitUnit = unit: waitKindOf unit != null && waitKindOf unit != "pidfile";
  waitNameOf = name: "${name}-ready";

  # An edge to a unit with a companion points at the companion. Looked up in the unit's own set,
  # or edges would skip the wait.
  edgeIn = units: dep: if (units ? ${dep}) && needsWaitUnit units.${dep} then waitNameOf dep else dep;

  # 0 (unlimited) when unset; dinit's own default is 60 seconds
  startTimeoutOf =
    unit:
    let
      t = (variantOf unit).startTimeout or null;
    in
    if t == null then 0 else t;

  typeOf =
    unit:
    if kindOf unit == "oneshot" then
      "scripted"
    else if waitKindOf unit == "pidfile" then
      "bgprocess"
    else
      "process";

  # dinit has no per-service PATH, so a wrapper sets it. `"$@"` passes on appended arguments,
  # such as a readiness descriptor.
  withPath =
    name: unit: command:
    if unit.path == [ ] then
      command
    else
      "${pkgs.writeShellScript "${name}-with-path" ''
        export PATH=${lib.makeBinPath unit.path}:$PATH
        exec ${command} "$@"
      ''}";

  # a unit's command on the booted system
  pathCommandOf =
    name: unit:
    if (variantOf unit) ? command then withPath name unit (variantOf unit).command else null;

  # `units` as services, by name.
  #
  #   logCommands     each unit's logger argv, or null
  #   unlogged        settings for a unit without a logger
  #   extra name u    more settings for a unit
  #   commandOf       a unit's command, or null
  servicesFor =
    {
      units,
      logCommands,
      unlogged ? { },
      extra ? _: _: { },
      commandOf ? pathCommandOf,
    }:
    let
      edgeTo = edgeIn units;
      logged = lib.filterAttrs (name: argv: argv != null && units ? ${name}) logCommands;
    in
    lib.mapAttrs (
      name: unit:
      {
        type = typeOf unit;
        depends-ms = map edgeTo unit.requires;

        # started through `default` (waits-for), so one failing unit does not fail the boot
        default = true;

        # always set; see startTimeoutOf
        start-timeout = startTimeoutOf unit;
      }
      // lib.optionalAttrs (commandOf name unit != null) { command = commandOf name unit; }
      // lib.optionalAttrs (unit.user != null) { run-as = unit.user; }
      // lib.optionalAttrs (unit.environment != { }) { inherit (unit) environment; }
      // lib.optionalAttrs (waitKindOf unit == "pidfile") {
        pid-file = (variantOf unit).readiness.waitFor.pidfile.file;
      }
      // lib.optionalAttrs ((variantOf unit).stopTimeout or null != null) {
        stop-timeout = (variantOf unit).stopTimeout;
      }
      # output through dinit's pipe to `<name>-log`, started first so nothing is lost
      // (
        if logged ? ${name} then
          {
            log-type = "pipe";
            waits-for = [ "${name}-log" ];
          }
        else
          unlogged
      )
      // extra name unit
    ) units

    # each logged unit's logger, fed its output through dinit's pipe
    // lib.mapAttrs' (
      name: argv:
      lib.nameValuePair "${name}-log" {
        type = "process";
        command = lib.escapeShellArgs argv;
        consumer-of = name;
        default = true;

        # after the unit's requires, as the unit waits: one of them may mount where the logger
        # writes
        depends-ms = map edgeTo units.${name}.requires;
      }
    ) logged

    # readiness companions; see needsWaitUnit
    // lib.mapAttrs' (
      name: unit:
      lib.nameValuePair (waitNameOf name) {
        type = "scripted";
        command = "${readinessLib.scriptFor name (variantOf unit).readiness}";
        start-timeout = startTimeoutOf unit;
        depends-ms = [ name ];
        default = true;
      }
    ) (lib.filterAttrs (_: needsWaitUnit) units);

  # A `boot` root that only waits-for every service of `units`, so one failing unit does not
  # fail the rest.
  bootFor =
    units:
    settingsFormat.generate "boot" {
      type = "internal";
      waits-for =
        lib.attrNames units ++ map waitNameOf (lib.attrNames (lib.filterAttrs (_: needsWaitUnit) units));
    };

  # A service's file. `environment` becomes an env-file named `envName`, and `default` is a link
  # in default.d, not a key: dinit exits on keys it does not know.
  unitFile =
    envName: name: service:
    settingsFormat.generate name (
      builtins.removeAttrs service [
        "environment"
        "default"
      ]
      // lib.optionalAttrs ((service.environment or { }) != { }) {
        env-file = envFormat.generate envName service.environment;
      }
    );
}
