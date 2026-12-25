# finit stanzas for a scope's units: the system's (./providers.services.nix) and the initrd's
# (./initrd.nix).
{
  pkgs,
  lib,
  # a store path to `true`
  true',
}:
{
  units,
  # a unit's fingerprint, written into its stanza so a change restarts it; null for none
  fingerprintOf ? null,
  logCommands,
  # what finit runs for a unit, given its name, kind and command
  commandOf ?
    _: _: command:
    command,
}:
let
  # Every runlevel except 0, 6 and S. finit waits for all tasks in S before entering the
  # runlevel, which would add a barrier the graph did not ask for.
  bootRunlevels = "12345789";

  # finit conditions are live: when one drops, finit stops what depends on it. The contract's
  # edges only gate starting. So every unit gets a companion task that latches its readiness
  # once, and dependants condition on the companion. A companion's success does not drop when
  # its trigger does (tests/providers/services.nix checks this).
  companionOf = name: "${name}-started";

  conditionOf = name: "task/${companionOf name}/success";

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};

  # the condition a companion waits for
  readyConditionOf =
    name: if kindOf units.${name} == "service" then "service/${name}/ready" else "task/${name}/success";

  # finit drops a condition list of 192 bytes or more (MAX_COND_LEN, with its terminator), and
  # the unit then starts immediately. Longer lists become a chain of `true` tasks, each waiting
  # for some conditions and the previous link; the unit waits for the last link.
  condLimit = 191;

  taskCondition = name: "task/${name}/success";

  fitsCondition = conds: lib.stringLength (lib.concatStringsSep "," conds) <= condLimit;

  linkName = name: i: "${name}-wait${toString i}";

  # greedy: fill a link until the next condition would not fit, then start another
  chunkConditions =
    budget: conds:
    lib.foldl (
      acc: cond:
      let
        candidate = (if acc == [ ] then [ ] else lib.last acc) ++ [ cond ];
      in
      if acc != [ ] && lib.stringLength (lib.concatStringsSep "," candidate) <= budget then
        lib.init acc ++ [ candidate ]
      else
        acc ++ [ [ cond ] ]
    ) [ ] conds;

  chainFor =
    name: unit:
    let
      conds = map conditionOf unit.requires;

      # leave room for the previous link's condition
      budget = condLimit - (lib.stringLength (taskCondition (linkName name 99)) + 1);
      chunks = chunkConditions budget conds;
      last = lib.length chunks - 1;
    in
    if fitsCondition conds then
      {
        conditions = conds;
        links = { };
      }
    else
      {
        conditions = [ (taskCondition (linkName name last)) ];

        links = lib.listToAttrs (
          lib.imap0 (
            i: chunk:
            lib.nameValuePair (linkName name i) {
              description = "${name} prerequisites, part ${toString (i + 1)} of ${toString (last + 1)}";
              runlevel = bootRunlevels;
              command = true';
              remain-after-exit = true;
              conditions = chunk ++ lib.optional (i > 0) (taskCondition (linkName name (i - 1)));
            }
          ) chunks
        );
      };

  common =
    name: unit:
    {
      inherit (unit) description;

      runlevel = bootRunlevels;
      inherit (chainFor name unit) conditions;
      inherit (unit) environment;
    }
    # The fingerprint, written into the stanza file as a comment, so the file changes whenever
    # the unit does. finit restarts units whose file changed.
    // lib.optionalAttrs (fingerprintOf != null) {
      reload-triggers = [ "fingerprint: ${fingerprintOf name}" ];
    }
    // lib.optionalAttrs (unit.path != [ ]) { inherit (unit) path; }
    // lib.optionalAttrs (unit.user != null) { inherit (unit) user; }
    // lib.optionalAttrs (unit.group != null) { inherit (unit) group; };

  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };
  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  readinessOf = unit: lib.head (lib.attrNames (variantOf unit).readiness);
  waitKindOf = unit: lib.head (lib.attrNames (variantOf unit).readiness.waitFor);

  # null unless readiness is waitFor
  waitKindOf' =
    unit: if kindOf unit == "service" && readinessOf unit == "waitFor" then waitKindOf unit else null;

  notify = {
    fork = "none";
    notify = "systemd";
    s6 = "s6";

    # the companion does the waiting (finit handles pidfile itself)
    waitFor = "none";
  };

  # The command, or a wrapper that pipes stdout and stderr to the unit's logger, then execs it
  # with any extra arguments, so the command stays the main process.
  logged =
    name: command:
    let
      argv = logCommands.${name};
    in
    if argv == null then
      command
    else
      toString (
        pkgs.writeShellScript "${name}-logged" ''
          exec > >(exec ${lib.escapeShellArgs argv}) 2>&1
          exec ${command} "$@"
        ''
      );

  mkService =
    name: unit:
    let
      svc = variantOf unit;
      ready = lib.head (lib.attrNames svc.readiness);
    in
    common name unit
    // {
      # s6 readiness: finit substitutes `%n` with the descriptor
      command =
        logged name (commandOf name "service" svc.command)
        + lib.optionalString (
          ready == "s6" && svc.readiness.s6.flag != null
        ) " ${svc.readiness.s6.flag} %n";

      notify = notify.${ready};
    }
    # A forking daemon. `pidfile`, not `pidfile-create`, which would have finit create the file
    # itself and report ready at once.
    // lib.optionalAttrs (ready == "waitFor" && waitKindOf unit == "pidfile") {
      type = "forking";
      pidfile = svc.readiness.waitFor.pidfile.file;
    }
    # one clock: stop-timeout is the SIGTERM-to-SIGKILL delay, driven by timeoutKill
    # where set and by stopTimeout otherwise
    //
      lib.optionalAttrs ((if svc.timeoutKill != null then svc.timeoutKill else svc.stopTimeout) != null)
        {
          stop-timeout = if svc.timeoutKill != null then svc.timeoutKill else svc.stopTimeout;
        };

  mkTask =
    name: unit:
    common name unit
    // {
      command = logged name (commandOf name "oneshot" (variantOf unit).command);
      remain-after-exit = true;
    };

  # A unit's companion (see companionOf). It also runs the wait for waitFor kinds finit cannot
  # observe; otherwise its command is `true`.
  mkCompanion =
    name: unit:
    let
      wait =
        if kindOf unit == "service" then readinessLib.scriptFor name (variantOf unit).readiness else null;
    in
    {
      description = "${name} has started";

      runlevel = bootRunlevels;
      conditions = [ (readyConditionOf name) ];
      command = if wait == null || waitKindOf' unit == "pidfile" then true' else wait;
      remain-after-exit = true;
    };

  isService = _: unit: kindOf unit == "service";

  bootSide = shutdownLib.bootSideOf units;

  services = lib.filterAttrs isService bootSide;
in
{
  inherit
    bootSide
    companionOf
    conditionOf
    kindOf
    ;

  services = lib.mapAttrs mkService services;

  tasks =
    lib.mapAttrs mkTask (lib.filterAttrs (n: u: !(isService n u)) bootSide)
    // lib.mapAttrs' (name: unit: lib.nameValuePair (companionOf name) (mkCompanion name unit)) bootSide

    # chain links; see condLimit
    // lib.foldl (acc: name: acc // (chainFor name bootSide.${name}).links) { } (
      lib.attrNames bootSide
    );
}
