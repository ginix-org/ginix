# Compiles a set of units into an s6-rc database. The system, each user's tree and the initrd
# build theirs with it.
{
  pkgs,
  lib,
}:
let
  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};
  readinessOf = unit: lib.head (lib.attrNames (variantOf unit).readiness);
  commandOf = unit: (variantOf unit).command or null;

  s6rc = pkgs.s6-rc;

  # s6-rc dependencies bind lifetimes: stopping or restarting a unit restarts what depends on it.
  # A switch brings everything back up afterwards, so dependants restart rather than stay down.
  dependencies = unit: lib.concatMapStrings (dep: "${dep}\n") unit.requires;

  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };

  # null unless this unit is a service with a waitFor readiness
  waitScript =
    name: unit:
    if kindOf unit == "service" then readinessLib.scriptFor name (variantOf unit).readiness else null;

  # `logs`: unit name -> logger argv or null
  runScript =
    logs: name: unit:
    pkgs.writeShellScript "${name}-run" ''
      ${lib.optionalString (unit.path != [ ]) "export PATH=${lib.makeBinPath unit.path}:$PATH"}
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") unit.environment
      )}
      ${lib.optionalString ((logs.${name} or null) != null) ''
        # stdout and stderr to the unit's logger
        exec > >(exec ${lib.escapeShellArgs logs.${name}}) 2>&1
      ''}
      ${
        lib.optionalString (waitScript name unit != null) ''
          # waitFor: wait in the background, then notify s6 on fd 3
          (
            ${waitScript name unit}
            printf '\n' >&3
          ) &
          # the daemon must not inherit it: sysklogd reads an open fd 3 as a passed socket
          exec 3>&-
        ''
      }exec ${
        lib.optionalString (unit.user != null) "${lib.getExe' pkgs.s6 "s6-setuidgid"} ${unit.user} "
      }${commandOf unit}${
        # s6 readiness: append the daemon's flag with fd 3 (services only)
        lib.optionalString (
          kindOf unit == "service" && readinessOf unit == "s6" && (variantOf unit).readiness.s6.flag != null
        ) " ${(variantOf unit).readiness.s6.flag} 3"
      }
    '';

  # one directory per unit, in the source layout s6-rc-compile expects
  unitDir =
    logs: name: unit:
    let
      kind = kindOf unit;
    in
    ''
      mkdir -p $out/source/${name}
      printf '%s\n' ${if kind == "service" then "longrun" else "oneshot"} > $out/source/${name}/type
      printf '%s' ${lib.escapeShellArg (dependencies unit)} > $out/source/${name}/dependencies
    ''
    + (
      # `run` is an executable, so it is linked. `up` is an execline command line, so the
      # script's path is written into it.
      if kind == "service" then
        ''
          ln -s ${runScript logs name unit} $out/source/${name}/run
        ''
        # `s6` and `waitFor` both notify on fd 3; `fork` does not notify
        +
          lib.optionalString
            (lib.elem (readinessOf unit) [
              "s6"
              "waitFor"
            ])
            ''
              printf '3\n' > $out/source/${name}/notification-fd
            ''
      else
        ''
          printf '%s\n' ${runScript logs name unit} > $out/source/${name}/up
        ''
    )
    + lib.optionalString ((variantOf unit).startTimeout or null != null) ''
      printf '%d\n' ${toString ((variantOf unit).startTimeout * 1000)} > $out/source/${name}/timeout-up
    ''
    + lib.optionalString ((variantOf unit).stopTimeout or null != null) ''
      printf '%d\n' ${toString ((variantOf unit).stopTimeout * 1000)} > $out/source/${name}/timeout-down
    '';

  # Compiles a unit set into a database, so configuration errors fail the build.
  databaseFor =
    label: units: logs:
    pkgs.runCommand "s6-rc-database-${label}" { nativeBuildInputs = [ s6rc ]; } ''
      mkdir -p $out
      ${lib.concatStrings (lib.mapAttrsToList (unitDir logs) units)}

      mkdir -p $out/source/everything
      printf 'bundle\n' > $out/source/everything/type
      printf '%s' ${
        lib.escapeShellArg (lib.concatMapStrings (n: "${n}\n") (lib.attrNames units))
      } > $out/source/everything/contents

      s6-rc-compile $out/db $out/source
    '';
in
{
  inherit databaseFor;
}
