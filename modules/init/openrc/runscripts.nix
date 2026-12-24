# OpenRC runscripts from units. The system, each user's tree and the initrd build theirs with
# it.
{
  pkgs,
  lib,
  openrc,
}:
let
  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};

  readinessLib = import ../../providers/services/readiness.nix {
    inherit pkgs lib;
  };

  # `need`, not `after`, so a failed dependency blocks the start. Edges to units this backend
  # does not emit are dropped, or openrc would refuse the service.
  dependsOf =
    units: unit:
    let
      real = lib.filter (dep: units ? ${dep}) unit.requires;
    in
    if real == [ ] then
      # `:` because an empty shell function is a syntax error
      ":"
    else
      "need ${lib.concatStringsSep " " real}";

  # openrc has no per-service PATH, so the script sets it
  environmentOf =
    unit:
    lib.optionalString (unit.path != [ ]) ''
      export PATH=${lib.makeBinPath unit.path}''${PATH:+:$PATH}
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}\n") unit.environment
    );

  # waitFor readiness is polled in start_post (services only)
  waitForBlock =
    name: unit:
    let
      v = variantOf unit;
    in
    lib.optionalString (lib.head (lib.attrNames v.readiness) == "waitFor") ''
      start_post() {
        ${readinessLib.scriptFor name v.readiness}
      }
    '';

  # `scope`: the units edges may point at, and their log commands
  runscriptFor =
    scope: name: unit:
    let
      kind = kindOf unit;
      v = variantOf unit;
      # supervise-daemon takes the program and arguments separately. The command is split on
      # spaces; arguments containing spaces need a script.
      words = lib.splitString " " v.command or "";
    in
    pkgs.writeScript "openrc-${name}" (
      ''
        #!${openrc}/bin/openrc-run

        description=${lib.escapeShellArg (if unit.description == null then name else unit.description)}

        depend() {
          ${dependsOf scope.units unit}
        }

        ${environmentOf unit}
      ''
      + (
        if kind == "oneshot" then
          ''
            # started once the command returns
            start() {
              ${
                if (scope.logCommands.${name} or null) == null then
                  v.command
                else
                  ''
                    # through the logger; the exit status comes back on fd 3 (sh has no pipefail)
                    rc=$( { { ${v.command}; echo $? >&3; } 2>&1 | ${
                      lib.escapeShellArgs scope.logCommands.${name}
                    } >/dev/null; } 3>&1 )
                    return "$rc"
                  ''
              }
            }

            stop() {
              return 0
            }
          ''
        else
          ''
            supervisor=supervise-daemon
            command=${lib.escapeShellArg (lib.head words)}
            command_args=${lib.escapeShellArg (lib.concatStringsSep " " (lib.tail words))}
            ${lib.optionalString (unit.user != null) ''
              command_user=${
                lib.escapeShellArg (unit.user + lib.optionalString (unit.group != null) ":${unit.group}")
              }
            ''}
            ${lib.optionalString ((scope.logCommands.${name} or null) != null) ''
              output_logger=${lib.escapeShellArg (lib.escapeShellArgs scope.logCommands.${name})}
              error_logger=${lib.escapeShellArg (lib.escapeShellArgs scope.logCommands.${name})}
            ''}
            ${waitForBlock name unit}
          ''
      )
    );
in
{
  inherit kindOf runscriptFor;
}
