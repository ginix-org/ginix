# perp service trees from a set of units. The system, each user's tree and the initrd build
# theirs with it.
{
  pkgs,
  lib,
}:
let
  perp = pkgs.callPackage ../../../pkgs/perp { };
  bin = name: "${perp}/bin/${name}";

  readinessLib = import ../../providers/services/readiness.nix { inherit pkgs lib; };
  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};

  # the inherited PATH is not guaranteed
  coreutilsPath = "export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:\${PATH:-}";

  # runs the command as the unit's user and group, through a shell: commands are command lines
  runAs =
    unit:
    lib.optionalString (unit.user != null || unit.group != null) (
      "${bin "runuid"} -s"
      + lib.optionalString (unit.group != null) " -g ${lib.escapeShellArg unit.group}"
      + " ${lib.escapeShellArg (if unit.user != null then unit.user else "root")} "
    );

  commandOf =
    unit: "${runAs unit}${lib.getExe pkgs.bash} -c ${lib.escapeShellArg (variantOf unit).command}";

  # One tree: its service directories, how perpd runs over them, and its unit states.
  # `base`: where the service directories are, `control`: perpd's control directory, `latchDir`:
  # readiness latches. `label` names the derivations.
  treeFor =
    {
      label,
      base,
      control,
      latchDir,
      units,
      logCommands,
      fingerprintOf,
    }:
    let
      bootSide = shutdownLib.bootSideOf units;

      rcMain =
        name: unit:
        let
          kind = kindOf unit;
          latch = "${latchDir}/${name}.ready";
          readiness =
            if kind == "service" then
              let
                s = readinessLib.scriptFor name (variantOf unit).readiness;
              in
              if s == null then null else lib.removeSuffix "\n" (toString s)
            else
              null;
        in
        pkgs.writeShellScript "perp-${name}-rc.main" ''
          ${coreutilsPath}
          case "$1" in
          start)
            ${lib.optionalString (logCommands.${name} != null) "exec 2>&1"}
            rm -f ${latch}
            ${lib.concatMapStrings (dep: readinessLib.waitForPath "${latchDir}/${dep}.ready") unit.requires}
            ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:$PATH"}
            ${lib.concatStrings (
              lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg (toString v)}\n") unit.environment
            )}
            ${
              if kind == "oneshot" then
                ''
                  # latched on success only, so a failed oneshot holds its dependents
                  ${commandOf unit} && touch ${latch}
                ''
              else if readiness == null then
                ''
                  # fork readiness: up once started
                  touch ${latch}
                  exec ${commandOf unit}
                ''
              else
                ''
                  # waitFor readiness: wait beside the service, latch on success
                  ( ${readiness} && touch ${latch} ) &
                  exec ${commandOf unit}
                ''
            }
            ;;
          reset)
            ${lib.optionalString (kind == "service") "rm -f ${latch}"}
            ;;
          esac
        '';

      # rc.log pipes rc.main's stdout into the unit's logger, if it has one. It waits for the
      # unit's requires first, as rc.main does: one of them may mount where the logger writes.
      rcLog =
        name: unit: argv:
        pkgs.writeShellScript "perp-${name}-rc.log" ''
          ${lib.concatMapStrings (dep: readinessLib.waitForPath "${latchDir}/${dep}.ready") unit.requires}
          exec ${lib.escapeShellArgs argv}
        '';
    in
    rec {
      inherit bootSide;

      # every unit's service directory, copied to `base` before perpd starts
      tree = pkgs.runCommand "perp-${label}" { } (
        ''
          mkdir $out
        ''
        + lib.concatStrings (
          lib.mapAttrsToList (name: unit: ''
            mkdir $out/${name}
            ln -s ${rcMain name unit} $out/${name}/rc.main
            ${lib.optionalString (logCommands.${name} != null)
              "ln -s ${rcLog name unit logCommands.${name}} $out/${name}/rc.log"
            }
            echo ${fingerprintOf name} > $out/${name}/fingerprint
            ${lib.optionalString (kindOf unit == "oneshot") "touch $out/${name}/flag.once"}
          '') bootSide
        )
      );

      # marks every service active, then runs perpd
      startPerpd = ''
        mkdir -p ${latchDir}
        ln -sfn ${control} ${base}/.control
        for d in ${base}/*/; do chmod +t "$d"; done
        exec ${bin "perpd"} ${base}
      '';

      status = toString (
        pkgs.writeShellScript "perp-status" (
          lib.concatStrings (
            lib.mapAttrsToList (name: _: ''
              if ${bin "perpok"} -b ${base} -u 0 ${name} 2>/dev/null; then
                printf '%s\trunning\n' ${name}
              elif [ -e ${latchDir}/${name}.ready ]; then
                printf '%s\tdone\n' ${name}
              else
                printf '%s\tstopped\n' ${name}
              fi
            '') bootSide
          )
        )
      );
    };
in
{
  inherit
    perp
    bin
    coreutilsPath
    treeFor
    ;
}
