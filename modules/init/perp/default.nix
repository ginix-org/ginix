# A providers.services implementation backed by perp (pkgs/perp). It is not PID 1: it runs under
# a minimal init chosen with providers.init.backend, such as sinit or nxinit.
#
# Each unit is a perp service directory under /run/perp, copied there from the store at boot
# because perp marks a service active with the directory's sticky bit. Its rc.main waits for the
# units it requires, runs the command, and writes a latch in /run/perp-latch once ready.
# Oneshots use perp's flag.once. Output goes to the unit's logger through rc.log.
#
# A user's tree is the same, under /run/user-services/<user>, with perpd started by the session.
#
# No notify/s6 or pidfile readiness, no start/stop timeouts.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;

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

  # ---- the system tree ----

  base = "/run/perp";
  control = "/run/perp-control";
  latchDir = "/run/perp-latch";

  system = treeFor {
    label = "services";
    inherit base control latchDir;
    inherit (cfg) units;
    logCommands = cfg.log.commands;
    fingerprintOf = name: cfg.switch.fingerprints.${name};
  };

  inherit (system) tree;

  child = pkgs.writeShellScript "perp-child" ("${coreutilsPath}\n" + system.startPerpd);

  shutdownScript = shutdownLib.scriptFor cfg;

  stop = pkgs.writeShellScript "perp-stop" ''
    ${coreutilsPath}
    pid=$(tr -cd '0-9' < ${control}/perpd.pid 2>/dev/null)
    if [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null; then
      # perpd stops every service, then exits. Give up after 10s; the reboot follows anyway.
      for _ in $(seq 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    fi
    ${lib.optionalString (shutdownScript != null) shutdownScript}
  '';

  # ---- a user's tree ----

  userRoot = user: "/run/user-services/${user}";

  userTree =
    user:
    let
      u = cfg.users.${user};
    in
    treeFor {
      label = "user-${user}";
      base = "${userRoot user}/perp";
      control = "${userRoot user}/perp-control";
      latchDir = "${userRoot user}/latch";
      inherit (u) units;
      logCommands = u.log.commands;
      # users' units are not switched
      fingerprintOf = name: name;
    };

  # What a session runs. A lock, so a second session for the user starts nothing; then a fresh
  # copy of the tree and no latches from the last session. perpd stops every service on TERM.
  userSupervisor =
    user:
    let
      t = userTree user;
      root = userRoot user;
    in
    toString (
      pkgs.writeShellScript "perp-user-${user}" ''
        set -e
        ${coreutilsPath}
        mkdir -p ${root}
        exec 9>${root}/lock
        if ! ${lib.getExe' pkgs.util-linux "flock"} -n 9; then
          echo "perp: a tree for ${user} is already running" >&2
          exit 1
        fi
        chmod -R u+w ${root}/perp 2>/dev/null || :
        rm -rf ${root}/perp ${root}/latch
        cp -rL ${t.tree} ${root}/perp
        chmod -R u+w ${root}/perp
        ${t.startPerpd}
      ''
    );

  # `<verb> <unit>`, translated to perpctl's up and down
  userCtl =
    user:
    toString (
      pkgs.writeShellScript "perp-user-ctl-${user}" ''
        verb="$1"
        shift
        ctl() { ${bin "perpctl"} -b ${userRoot user}/perp "$@" > /dev/null; }
        case "$verb" in
          start) ctl u "$@" ;;
          stop) ctl d "$@" ;;
          restart)
            ctl d "$@"
            ctl u "$@"
            ;;
          status) exec ${(userTree user).status} ;;
          *)
            echo "perp: unknown verb $verb" >&2
            exit 2
            ;;
        esac
      ''
    );
in
{
  imports = [
    ../harmonix-rc/initrd.nix
    (lib.mkRenamedOptionModule [ "perp" ] [ "init" "perp" ])
  ];

  options.init.perp.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to supervise services with perp. Sets {option}`providers.services.backend` to
      `perp` by default. It needs a PID 1 to run under; see {option}`providers.init.backend`.
    '';
  };

  options.init.perp.userSupervisor.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether a `perpd` started by each user's session supervises that user's units. Sets
      {option}`providers.services.user.backend` to `perp` by default.

      Works with any PID 1, independent of {option}`init.perp.enable`.
    '';
  };

  options.init.perp.userSupervisor.users = lib.mkOption {
    type = with lib.types; listOf str;
    default = [ ];
    example = [ "alice" ];
    description = ''
      Users whose units a `perpd` started by their session supervises, whatever
      {option}`providers.services.user.backend` is. Sets their
      {option}`providers.services.users.<name>.backend`, which gives each a tree.
    '';
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "perp" ];
    };

    # it has a per-user mode: `user.implementations.perp` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "perp" ]);
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.init.perp.enable {
      providers.services.backend = lib.mkDefault "perp";
    })

    (lib.mkIf config.init.perp.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "perp";
    })

    {
      providers.services.user.implementations.perp = {
        supervisor.command = user: [ (userSupervisor user) ];
        ctl = userCtl;
        status = user: (userTree user).status;
      };

      providers.services.users = lib.genAttrs config.init.perp.userSupervisor.users (_: {
        backend = lib.mkDefault "perp";
      });

      # The user's directory, created as root at boot. The other backends define the same unit
      # for their users.
      providers.services.units = lib.mapAttrs' (
        user: _:
        lib.nameValuePair "user-services-dir--${user}" {
          description = "service directory for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-services-dir-${user}" ''
            ${lib.getExe' pkgs.coreutils "mkdir"} -p ${userRoot user}
            ${lib.getExe' pkgs.coreutils "chown"} ${user} ${userRoot user}
          '';
        }
      ) (cfg.user.usersOf "perp");
    }

    (lib.mkIf (cfg.backend == "perp") {
      # no initrd mode of its own yet
      providers.services.initrd.backend = lib.mkDefault "harmonix-rc";

      providers.services.supportedFeatures = {
        startTimeout = false;
        stopTimeout = false;
        timeoutKill = false;
        finish = false;
        oneshotDown = false;

        # no pidfile: perp would restart a forking daemon forever
        readiness = [
          "fork"
          "waitFor.socket"
          "waitFor.path"
          "waitFor.check"
        ];

        user = true;
        group = true;
        path = true;
      };

      providers.services.pid1.hosted = {
        child = toString child;
        stop = toString stop;
      };

      providers.services.initPaths.${base}.copy = {
        from = tree;
        writable = true;
      };

      environment.systemPackages = [ perp ];

      providers.services.switch = {
        list = pkgs.writeShellScript "perp-list" ''
          ${coreutilsPath}
          for d in ${base}/*/; do
            [ -k "$d" ] || continue
            name=$(basename "$d")
            printf '%s\t%s\n' "$name" "$(cat "$d/fingerprint" 2>/dev/null || echo unknown)"
          done
        '';

        activate = pkgs.writeShellScript "perp-activate" ''
          ${coreutilsPath}
          while read -r name; do
            [ -d ${tree}/"$name" ] || continue
            rm -rf ${base}/"$name"
            cp -rL ${tree}/"$name" ${base}/"$name"
            chmod -R u+w ${base}/"$name"
            ${bin "perpctl"} -b ${base} A "$name" > /dev/null || echo "  start $name failed" >&2
          done
        '';

        deactivate = pkgs.writeShellScript "perp-deactivate" ''
          ${coreutilsPath}
          while read -r name; do
            ${bin "perpctl"} -b ${base} X "$name" > /dev/null || echo "  stop $name failed" >&2
            for _ in $(seq 100); do ${bin "perpok"} -b ${base} "$name" 2>/dev/null || break; sleep 0.1; done
            rm -rf ${base}/"$name"
            rm -f ${latchDir}/"$name".ready
          done
        '';
      };

      # unit states for initctl
      providers.services.ctl.status = system.status;
    })
  ];
}
