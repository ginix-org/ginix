# Shutdown units, as one script run in dependency order.
#
# No init reliably orders shutdown steps, so each backend runs this script from the one hook it
# reaches on the way down: HOOK_SHUTDOWN on finit, a latch's stop-command on dinit, stage 3 on
# runit, rc.shutdown on s6. Shutdown units are never emitted as supervised processes.
{ pkgs, lib }:
rec {
  isShutdown = unit: unit.type ? shutdown;

  # enabled units other than shutdown units
  bootSideOf = units: lib.filterAttrs (_: u: u.enable && !(isShutdown u)) units;

  # Shutdown units in run order. Ties sort by name, so the script is stable.
  orderedFor =
    cfg:
    let
      steps = lib.filterAttrs (_: u: u.enable && isShutdown u) cfg.units;
      named = lib.mapAttrsToList (name: unit: unit // { inherit name; }) steps;
      sorted = lib.toposort (a: b: lib.elem a.name b.requires) named;
    in
    sorted.result or (throw "providers.services: the shutdown units form a cycle");

  # Runs a step as its unit's user. `setpriv`, not `su`: no PAM, which may already be stopped.
  asUser =
    unit:
    if unit.user == null && unit.group == null then
      ""
    else if unit.user == null then
      # group only: primary group set, supplementary groups left alone - there is no
      # account whose group set this could be, and shutdown is no place to invent one
      "${lib.getExe' pkgs.util-linux "setpriv"} --regid ${unit.group} -- "
    else
      "${lib.getExe' pkgs.util-linux "setpriv"} --reuid ${unit.user}"
      + lib.optionalString (unit.group != null) " --regid ${unit.group}"
      + " --init-groups -- ";

  stepEnvironment =
    unit:
    lib.optionalString (unit.path != [ ]) "PATH=${lib.makeBinPath unit.path}:$PATH "
    + lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${lib.escapeShellArg v} ") unit.environment);

  # null when a configuration has no shutdown units
  scriptFor =
    cfg:
    let
      steps = orderedFor cfg;
    in
    if steps == [ ] then
      null
    else
      pkgs.writeShellScript "providers-services-shutdown" (
        lib.concatMapStringsSep "\n" (unit: ''
          echo "shutdown: ${unit.name}" > /dev/kmsg 2>/dev/null || true
          ${stepEnvironment unit}${asUser unit}${unit.type.shutdown.command}
        '') steps
      );
}
