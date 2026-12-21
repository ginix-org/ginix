{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;
  initCfg = config.providers.init;

  # `initPaths` as `{ path, kind, value }`, `kind` being the entry's tag
  requestedInitPaths = lib.mapAttrsToList (
    path: entry:
    let
      kind = lib.head (lib.attrNames entry);
    in
    {
      inherit path kind;
      value = entry.${kind};
    }
  ) (lib.filterAttrs (_: entry: entry != null) cfg.initPaths);

  # shallowest first, so a parent exists before its children
  byDepth =
    pathOf:
    let
      depth = p: lib.length (lib.splitString "/" p);
    in
    lib.sort (
      a: b:
      if depth (pathOf a) != depth (pathOf b) then
        depth (pathOf a) < depth (pathOf b)
      else
        pathOf a < pathOf b
    );

  # falls back to /home/<user> for users not declared in users.users
  homeOf = u: config.users.users.${u}.home or "/home/${u}";

  # the preamble the kernel runs before any backend: see pkgs/finix-init
  finixInit = pkgs.callPackage ../../../pkgs/finix-init { };

  # the same waiting a service's `waitFor` readiness does, handed to modules as commands
  readinessLib = import ./readiness.nix { inherit pkgs lib; };

  shutdownLib = import ./shutdown.nix { inherit pkgs lib; };

  # the unit's `type.service`, or `{ }` for other kinds
  serviceOf = unit: unit.type.service or { };

  pathOrStr = with lib.types; coercedTo path (x: "${x}") str;
  program =
    lib.types.coercedTo (
      lib.types.package
      // {
        # require mainProgram for this conversion
        check = v: v.type or null == "derivation" && v ? meta.mainProgram;
      }
    ) lib.getExe pathOrStr
    // {
      description = "main program, path or command";
      descriptionClass = "conjunction";
    };

  # exec shims, not symlinks: a command may carry arguments (runit's is `runit-init 0`)
  shutdownPackage = pkgs.runCommand "services-shutdown-commands" { } (
    ''
      mkdir -p $out/bin
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: command: ''
        printf '#!%s\nexec %s "$@"\n' \
          ${lib.escapeShellArg pkgs.runtimeShell} ${lib.escapeShellArg command} > $out/bin/${name}
        chmod +x $out/bin/${name}
      '') initCfg.shutdownCommands
    )
  );

  # the readiness tag as supportedFeatures.readiness names it; waitFor gets its sub-kind
  readinessKindName =
    variant:
    let
      kind = lib.head (lib.attrNames variant);
    in
    if kind == "waitFor" then "waitFor.${lib.head (lib.attrNames variant.waitFor)}" else kind;

  readinessNameOf = unit: readinessKindName unit.type.service.readiness;

  unsupportedReadiness =
    unit: unit.type ? service && !(lib.elem (readinessNameOf unit) cfg.supportedFeatures.readiness);

  # requires naming no unit: the unit would never start
  danglingEdges = lib.concatLists (
    lib.mapAttrsToList (
      name: unit: map (dep: "${name} -> ${dep}") (lib.filter (dep: !(cfg.units ? ${dep})) unit.requires)
    ) cfg.units
  );

  # cycle search. `path` is the current chain and catches back-edges. `visited` memoises
  # subtrees proven acyclic, so shared dependencies are walked once.
  detect =
    path: visited: name:
    if lib.elem name path then
      {
        cycle = path ++ [ name ];
        inherit visited;
      }
    else if visited ? ${name} then
      {
        cycle = null;
        inherit visited;
      }
    else
      let
        step = acc: dep: if acc.cycle != null then acc else detect (path ++ [ name ]) acc.visited dep;

        # skip dangling names; their own assertion reports them
        res = lib.foldl step {
          cycle = null;
          inherit visited;
        } (lib.filter (dep: cfg.units ? ${dep}) (cfg.units.${name}.requires or [ ]));
      in
      {
        inherit (res) cycle;
        # only once the whole subtree is clean
        visited = res.visited // {
          ${name} = true;
        };
      };

  # every unit is a potential root; `visited` carries over so the walk stays linear
  scan = lib.foldl (acc: name: if acc.cycle != null then acc else detect [ ] acc.visited name) {
    cycle = null;
    visited = { };
  } (lib.attrNames cfg.units);

  # The unit type. Readiness lists resolve to the first kind in `readinessKinds`, which the
  # implementation running these units supports.
  unitsTypeFor =
    readinessKinds:
    lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          # HOME, USER and LOGNAME for units run as a user. Most backends' privilege-dropping
          # tools (chpst, setuidgid, run-as) set none of them.
          config.environment = lib.mkIf (config.user != null) (
            lib.mapAttrs (_: lib.mkDefault) {
              HOME = homeOf config.user;
              USER = config.user;
              LOGNAME = config.user;
            }
          );
          options = {
            enable = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Whether this unit is part of the system.

                Units that require a disabled unit never start.
              '';
            };

            type = lib.mkOption {
              default = {
                service = { };
              };
              defaultText = lib.literalExpression "{ service = { }; }";
              example = lib.literalExpression ''{ service.readiness.pidfile.file = "/run/x.pid"; }'';
              description = ''
                The kind of unit, and its settings.

                - `service`: a long-running process.
                - `oneshot`: a command that is ready once it exits successfully.
                - `shutdown`: a command run once at shutdown, after everything else stopped.
              '';
              type =
                let
                  command = lib.mkOption {
                    type = program;
                    description = ''
                      The command this unit runs.
                    '';
                  };

                  # ---- lifecycle: options for the kinds that run a process ----

                  terminal = lib.mkOption {
                    type = lib.types.bool;
                    default = false;
                    description = ''
                      Whether this unit's command opens a terminal itself and makes it its
                      standard input, output and error - a getty, or a greeter run through one.
                      The implementation then does not capture its output.
                    '';
                  };

                  restartIfChanged = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                    description = ''
                      Whether a switch may stop and start this unit when its definition has
                      changed.

                      Set to `false` for units whose restart would end user sessions, such as a
                      display manager. The change then applies the next time the unit starts.
                      New units are still started and removed ones still stopped.
                    '';
                  };

                  reloadTriggers = lib.mkOption {
                    type = with lib.types; listOf (either path str);
                    default = [ ];
                    example = lib.literalExpression "[ config.services.foo.configFile ]";
                    description = ''
                      Files the unit reads but does not name in its command, such as a
                      configuration file at a fixed path. A change to one counts as a change to
                      the unit.

                      A changed unit is reloaded if it sets {option}`type.service.reload`, and
                      restarted otherwise.
                    '';
                  };

                  startTimeout = lib.mkOption {
                    type = with lib.types; nullOr ints.unsigned;
                    default = null;
                    description = ''
                      Seconds this unit may take to become ready before it is considered
                      failed. `null` means no limit, on every implementation.

                      For a service, subject to
                      {option}`providers.services.supportedFeatures.startTimeout`. A oneshot's
                      command is run under `timeout`, so it holds on every implementation.
                    '';
                  };

                  stopTimeout = lib.mkOption {
                    type = with lib.types; nullOr ints.unsigned;
                    default = null;
                    description = ''
                      Seconds this unit is given to exit after being asked to stop, before it
                      is killed. Subject to
                      {option}`providers.services.supportedFeatures.stopTimeout`.

                      Two clocks: this bounds the whole stop transition (`finish` included);
                      {option}`timeoutKill` bounds the kill. One clock: `timeoutKill` wins
                      where set, else this.

                      Implementation defaults are a few seconds. Set this for units that flush
                      state on exit, such as databases.
                    '';
                  };

                  timeoutKill = lib.mkOption {
                    type = with lib.types; nullOr (ints.between 1 86400);
                    default = null;
                    description = ''
                      How long, in seconds, this unit is given between being asked to stop
                      and being killed outright. Subject to
                      {option}`providers.services.supportedFeatures.timeoutKill`.

                      Distinct from {option}`stopTimeout` where an implementation has two
                      clocks: `stopTimeout` bounds the transition the supervisor reports (and
                      is given on top of this one, covering `finish`), this bounds the
                      signal-to-SIGKILL delay. Where an implementation has one clock it is
                      driven by this value where set, by `stopTimeout` otherwise, so a unit
                      which sets only `stopTimeout` still gets the kill its description has
                      always promised. `null` is no explicit bound: the implementation's
                      default applies.
                    '';
                  };

                  finish = lib.mkOption {
                    type = with lib.types; nullOr program;
                    default = null;
                    description = ''
                      A command run every time this unit's process exits - crash, kill or
                      stop - before any restart, as the unit's user and group and with its
                      environment and path. For cleaning up what the process left behind:
                      children in its process group, interfaces it created, locks it held.
                      Subject to {option}`providers.services.supportedFeatures.finish`.

                      The command receives four positional arguments, mirroring s6's
                      `./finish` convention: `$1` this process's exit code, or 256 if it was
                      killed by a signal; `$2` the signal number that killed it, or 0;
                      `$3` the unit's name; `$4` the dead process's process-group id. Only
                      the first three are available on every implementation that honours
                      this - `$4` is s6's alone, and runit's `finish` conventions differ
                      again, so do not build on `$4` portably. The same three facts are
                      exported as `SERVICE_EXIT_CODE`, `SERVICE_EXIT_SIGNAL` (`0` unless
                      signalled) and `SERVICE_NAME`, which is the form to prefer.

                      The command's exit status is inert: it never decides whether the unit
                      restarts, and supervisor conventions built on it (s6's exit 125, "do
                      not restart") are swallowed by the implementation rather than leaked
                      to the unit. A supervisor which cannot run this at all says so with a
                      warning rather than silently dropping the cleanup.
                    '';
                  };

                  down = lib.mkOption {
                    type = with lib.types; nullOr program;
                    default = null;
                    description = ''
                      A command run when this oneshot is stopped or restarted - the teardown
                      counterpart of its command: unassign the address, unmount what was
                      mounted. A restart is `down` followed by the command, in that order.
                      Subject to {option}`providers.services.supportedFeatures.oneshotDown`.

                      This is teardown of this unit alone. It adds no stop edges to the
                      graph: dependencies still govern starting only, and nothing that
                      required this oneshot is stopped or restarted when it comes down. A
                      nonzero exit is a failed stop transition; a switch reports it and
                      carries on with the rest of the change.
                    '';
                  };

                  # bounds a oneshot with `timeout`, which works on every implementation
                  oneshotCommand =
                    oneshot:
                    if oneshot.startTimeout == null then
                      oneshot.command
                    else
                      "${lib.getExe' pkgs.coreutils "timeout"} ${toString oneshot.startTimeout} ${oneshot.command}";

                  waitFor = lib.mkOption {
                    description = ''
                      Ready once something appears, for a daemon with no readiness protocol.
                      Implementations use a native mechanism where they have one and poll
                      otherwise.
                    '';

                    type = lib.types.attrTag {
                      socket = lib.mkOption {
                        description = ''
                          Ready once connecting to the socket succeeds, not merely once the
                          path exists.
                        '';
                        type = lib.types.submodule {
                          options.path = lib.mkOption {
                            type = lib.types.str;
                            example = "/run/dbus/system_bus_socket";
                            description = "The socket this unit binds.";
                          };
                        };
                      };

                      pidfile = lib.mkOption {
                        description = ''
                          Ready once the file exists and the process it names is alive.

                          Only for daemons that fork into the background. A program that
                          stays in the foreground and writes a pid file wants `path`.
                        '';
                        type = lib.types.submodule {
                          options.file = lib.mkOption {
                            type = lib.types.str;
                            example = "/run/nginx.pid";
                            description = "The file the daemon writes its process ID to.";
                          };
                        };
                      };

                      path = lib.mkOption {
                        description = ''
                          Ready once the path exists.
                        '';
                        type = lib.types.submodule {
                          options.path = lib.mkOption {
                            type = lib.types.str;
                            example = "/run/something.ready";
                            description = "The path to wait for.";
                          };
                        };
                      };

                      check = lib.mkOption {
                        description = ''
                          Ready once this command exits successfully. It runs once and does
                          its own waiting, e.g. until a database accepts queries.

                          A command that never returns blocks dependants until
                          {option}`startTimeout`, where supported.
                        '';
                        type = lib.types.submodule {
                          options.command = lib.mkOption {
                            type = program;
                            example = lib.literalExpression ''
                              pkgs.writeShellScript "pg-ready" '''
                                until pg_isready -q; do sleep 0.1; done
                              '''
                            '';
                            description = "The command whose successful exit means ready.";
                          };
                        };
                      };
                    };
                  };

                  reload = lib.mkOption {
                    type = with lib.types; nullOr program;
                    default = null;
                    example = lib.literalExpression ''"''${pkgs.keyd}/bin/keyd reload"'';
                    description = ''
                      Command that makes this daemon re-read its configuration. Run directly,
                      not through the supervisor.

                      When set, a switch reloads a changed unit instead of restarting it.
                      `null` means the unit is restarted.
                    '';
                  };

                  readiness = lib.mkOption {
                    default = [ { fork = { }; } ];
                    defaultText = lib.literalExpression ''[ "fork" ]'';

                    # picks the first kind the implementation supports
                    apply =
                      value:
                      let
                        list = if lib.isList value then value else [ value ];
                        supported = variant: lib.elem (readinessKindName variant) readinessKinds;
                      in
                      # no match: return the last, so the assertion can name it
                      if lib.any supported list then lib.findFirst supported null list else lib.last list;
                    description = ''
                      How this unit signals it is ready. A list is tried in order, and the
                      first kind the implementation supports is used. End it with `fork` to
                      always resolve.

                      - `notify`, `s6`: the daemon reports readiness itself.
                      - `waitFor`: the supervisor waits for a socket, pid file, path or check.
                      - `fork`: ready as soon as the process starts.
                    '';
                    type =
                      let
                        kind = lib.types.coercedTo lib.types.str (k: { ${k} = { }; }) (
                          lib.types.attrTag {
                            fork = lib.mkOption {
                              type = lib.types.submodule { };
                              description = "Ready as soon as it has been forked.";
                            };
                            notify = lib.mkOption {
                              type = lib.types.submodule { };
                              description = "Ready on an sd_notify-style READY=1.";
                            };
                            s6 = lib.mkOption {
                              description = ''
                                Ready on an s6-style notification: a newline written to a
                                descriptor the supervisor provides.
                              '';
                              type = lib.types.submodule {
                                options.flag = lib.mkOption {
                                  type = with lib.types; nullOr str;
                                  default = null;
                                  example = "-D";
                                  description = ''
                                    The daemon's option for the notification descriptor. The
                                    implementation appends it with the descriptor it chose.

                                    `null` if the daemon takes the descriptor another way.
                                  '';
                                };
                              };
                            };

                            inherit waitFor;
                          }
                        );
                      in
                      # `either`, not coercedTo, which cannot take submodule types
                      lib.types.either kind (lib.types.listOf kind);
                  };
                in
                lib.types.coercedTo lib.types.str (kind: { ${kind} = { }; }) (
                  lib.types.attrTag {
                    service = lib.mkOption {
                      description = "A long-running process.";
                      type = lib.types.submodule {
                        options = {
                          inherit
                            command
                            readiness
                            reload
                            terminal
                            restartIfChanged
                            reloadTriggers
                            startTimeout
                            stopTimeout
                            timeoutKill
                            finish
                            ;
                        };
                      };
                    };

                    oneshot = lib.mkOption {
                      description = ''
                        A command that is ready once it exits successfully.

                        To wait for something to appear, use a command from
                        {option}`providers.services.lib.waitFor`.
                      '';
                      apply = oneshot: oneshot // { command = oneshotCommand oneshot; };
                      type = lib.types.submodule {
                        options = {
                          inherit
                            command
                            down
                            terminal
                            restartIfChanged
                            reloadTriggers
                            startTimeout
                            ;
                        };
                      };
                    };

                    shutdown = lib.mkOption {
                      description = ''
                        A command run once at shutdown, after every other unit has stopped.

                        Shutdown units run as one script, ordered by {option}`requires`, which
                        may name only other shutdown units.
                      '';
                      type = lib.types.submodule {
                        options = { inherit command; };
                      };
                    };
                  }
                );
            };

            description = lib.mkOption {
              type = lib.types.str;
              description = ''
                A short human-readable description of this unit.
              '';
            };

            log = lib.mkOption {
              type = lib.types.bool;
              default = !(config.type.service.terminal or false) && name != "syslogd";
              defaultText = lib.literalMD "`true`, except for terminal units and `syslogd`";
              description = ''
                Whether this unit's output goes to {option}`providers.services.log.command`.
                Otherwise it goes wherever the service manager sends it, usually the console.
              '';
            };

            requires = lib.mkOption {
              type = with lib.types; listOf str;
              default = [ ];
              description = ''
                Units that must be ready before this one starts. Nothing is implied.

                Common choices: `tmpfiles-setup` for state directories, `syslogd` for logging,
                {option}`providers.devices.lib` for devices. Wrap units only some machines have
                in {option}`providers.services.lib.present`.

                For a `shutdown` unit, only other shutdown units.
              '';
            };

            user = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = ''
                The user this unit runs as.
              '';
            };

            group = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = ''
                The group this unit runs as.
              '';
            };

            environment = lib.mkOption {
              type = with lib.types; attrsOf str;
              default = { };
              example = {
                TZ = "CET";
              };
              description = ''
                Environment variables passed to this unit's process.
              '';
            };

            path = lib.mkOption {
              type = with lib.types; listOf (either package str);
              default = [ ];
              description = ''
                Packages and directories placed on this unit's `PATH`. Units start with a bare
                environment.
              '';
            };
          };

          config = {
            description = lib.mkDefault name;
          };
        }
      )
    );
in
{
  imports = [
    ./graph.nix
    ./mounts.nix
    ./ctl.nix
    ./switch.nix
    ./tmpfiles.nix
    ./users.nix
    (import ./initrd.nix { inherit unitsTypeFor; })
    ./initrd-finix-rc.nix
  ];

  options.providers.services = {
    supportedFeatures = {
      startTimeout = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can bound how long a
          unit may take to become ready before it is considered failed.

          When `false`, a unit which never becomes ready stalls every unit which requires it,
          directly or transitively, for the remainder of the boot.
        '';
      };

      stopTimeout = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can bound how long a
          unit may take to stop before it is killed outright.
        '';
      };

      timeoutKill = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can bound how long a
          unit is given between being asked to stop and being killed outright, as its own
          bound distinct from {option}`providers.services.supportedFeatures.stopTimeout` where
          the implementation distinguishes the two clocks (s6's `timeout-kill` against
          `timeout-down`).

          When `false`, a unit's {option}`providers.services.units.<name>.type.service.timeoutKill`
          is not honoured as a bound of its own: the implementation uses whatever single clock
          it has, driven by `timeoutKill` where it can be and `stopTimeout` otherwise, and says
          so with a warning.
        '';
      };

      finish = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can run a service
          unit's `finish` command on every exit of its process - crash, kill or stop - before
          any restart.

          When `false`, the command is not run and a warning says so.
        '';
      };

      oneshotDown = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can run a oneshot
          unit's `down` command when the oneshot is stopped or restarted, so a oneshot can
          undo what its command set up (an address assigned, a mount made) instead of only
          ever setting things up.

          When `false`, the command is not run and a warning says so.
        '';
      };


      readiness = lib.mkOption {
        type = lib.types.listOf (
          lib.types.enum [
            "fork"
            "notify"
            "s6"
            "waitFor.socket"
            "waitFor.pidfile"
            "waitFor.path"
            "waitFor.check"
          ]
        );
        description = ''
          Every readiness kind the selected {option}`providers.services` implementation can
          observe, named as it is tagged in {option}`providers.services.units.<name>.type`.

          A unit asking for a kind not in this list is refused at evaluation.
        '';
      };

      user = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can run a unit as a
          given user.
        '';
      };

      group = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can run a unit under
          a given group.
        '';
      };

      path = lib.mkOption {
        type = lib.types.bool;
        description = ''
          Whether the selected {option}`providers.services` implementation can give a unit its
          own `PATH`. Where it cannot, a unit's command must name everything it runs absolutely.
        '';
      };
    };

    backend = lib.mkOption {
      type = lib.types.enum [ "none" ];
      default = "none";
      description = ''
        The selected module which should implement functionality for the {option}`providers.services` contract.

        PID 1 is chosen separately, with {option}`providers.init.backend`.

        Each implementation sets this from its own `enable`, e.g. `dinit.enable = true`.
        Enabling two is a conflict.
      '';
    };
    initPaths =
      let
        mount = lib.types.submodule {
          options = {
            device = lib.mkOption {
              type = lib.types.str;
              description = "Mount source. Shown in `findmnt`; ignored by pseudo-filesystems.";
            };

            fsType = lib.mkOption {
              type = lib.types.str;
              description = "The filesystem type, as the kernel names it.";
            };

            options = lib.mkOption {
              type = with lib.types; listOf str;
              default = [ ];
              description = "Mount options.";
            };
          };
        };

        directory = lib.types.submodule { };

        symlink = lib.types.submodule {
          options.target = lib.mkOption {
            type = lib.types.str;
            description = "What the link points at. An existing link is replaced.";
          };
        };

        fifo = lib.types.submodule {
          options.mode = lib.mkOption {
            type = lib.types.int;
            description = "The pipe's permissions, as a number: `384` is 0600.";
          };
        };

        copy = lib.types.submodule {
          options = {
            from = lib.mkOption {
              type = lib.types.path;
              description = "Tree to copy. Symlinks are followed.";
            };

            writable = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Whether the copy is made writable by its owner.";
            };
          };
        };
      in
      lib.mkOption {
        internal = true;

        type = lib.types.attrsOf (
          lib.types.nullOr (
            lib.types.attrTag {
              mount = lib.mkOption {
                type = mount;
                description = "A filesystem, mounted before activation.";
              };
              directory = lib.mkOption {
                type = directory;
                description = "A directory, created after activation.";
              };
              symlink = lib.mkOption {
                type = symlink;
                description = "A symbolic link, made after activation.";
              };
              fifo = lib.mkOption {
                type = fifo;
                description = "A named pipe, made after activation.";
              };
              copy = lib.mkOption {
                type = copy;
                description = "A copy of a tree, replacing whatever is there, made after activation.";
              };
            }
          )
        );

        default = { };

        description = ''
          Paths `finix-init` puts in place before exec'ing the init, keyed by path. `mount`
          entries are made before activation, the rest after it. Each kind is ordered
          shallowest first.

          - an entry is a request: `initPaths."/dev/pts".mount = { ... };`
          - `null` claims the path for the init itself: `initPaths."/dev/pts" = null;`
          - every path in `baselineInitPaths` must be one or the other.

          `/proc` is mounted by `finix-init` itself and is not listed.
        '';
      };

    baselineInitPaths = lib.mkOption {
      type = with lib.types; listOf str;
      internal = true;
      readOnly = true;

      default = [
        "/sys"
        "/sys/fs/cgroup"
        "/dev"
        "/dev/pts"
        "/dev/shm"
        "/dev/mqueue"
        "/run"
      ];

      description = ''
        The filesystems a Linux userland expects before it starts. Each must be in
        {option}`providers.services.initPaths` - asked of `finix-init`, or claimed with `null`
        by an init that mounts it itself.
      '';
    };

    log = {
      command = lib.mkOption {
        type = with lib.types; nullOr (listOf str);
        default = null;
        example = [
          "s6-log"
          "T"
          "/var/log/%n"
        ];
        description = ''
          The program a unit's output is piped to, as an argv. `%n` is replaced with the unit's
          name. It reads stdout and stderr, merged, on its standard input.

          `null` leaves output where the service manager sends it, usually the console. A unit
          opts out with {option}`providers.services.units.<name>.log`.
        '';
      };

      commands = lib.mkOption {
        type = with lib.types; attrsOf (nullOr (listOf str));
        readOnly = true;
        internal = true;
        default = lib.mapAttrs (
          name: unit:
          if unit.log && cfg.log.command != null then
            map (lib.replaceStrings [ "%n" ] [ name ]) cfg.log.command
          else
            null
        ) cfg.units;
        description = "Each unit's logger argv, or null. For implementations.";
      };
    };

    # What the service manager offers PID 1. `providers.init` picks one.
    pid1 = {
      exec = lib.mkOption {
        type = with lib.types; nullOr (listOf str);
        default = null;
        internal = true;
        description = ''
          The argv to run the service manager as PID 1, or null if it cannot be PID 1. Used
          when {option}`providers.init.backend` is `self`.
        '';
      };

      shutdownCommands = lib.mkOption {
        type = lib.types.attrsOf program;
        default = { };
        internal = true;
        description = ''
          With {option}`providers.services.pid1.exec`: the commands that ask it to `poweroff`,
          `reboot` and `halt`.
        '';
      };

      hosted = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              child = lib.mkOption {
                type = lib.types.str;
                description = "The command PID 1 runs as its child. Must not exit.";
              };

              stop = lib.mkOption {
                type = lib.types.str;
                description = ''
                  The command PID 1 runs on the way down: it stops every unit, runs the shutdown
                  units, and returns. PID 1 then reboots or powers off.
                '';
              };
            };
          }
        );
        default = null;
        internal = true;
        description = ''
          How to run the service manager under another PID 1, or null if it cannot be.
        '';
      };
    };

    initConfig = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      internal = true;

      description = ''
        {option}`providers.init.exec` and the early filesystems, as `finix-init.json` in the
        toplevel.
      '';
    };

    lib = lib.mkOption {
      readOnly = true;
      type = lib.types.raw;
      default = {
        inherit (readinessLib) waitFor;

        # reads only which units exist, so it is safe to call from `requires`
        present = lib.filter (name: cfg.units ? ${name} && cfg.units.${name}.enable);
      };
      defaultText = lib.literalMD "functions; see the description";
      example = lib.literalExpression ''
        {
          # a daemon which keeps state, logs, and touches hardware
          providers.services.units.foo.requires = [
            "tmpfiles-setup"
          ]
          ++ config.providers.services.lib.present [ "syslogd" ]
          ++ config.providers.devices.lib.upTo "settled";

          # a gate: dependants of `dev-ttyUSB0` start once the device node is there
          providers.services.units.dev-ttyUSB0 = {
            type.oneshot = {
              command = config.providers.services.lib.waitFor.path "/dev/ttyUSB0";
              startTimeout = 60;
            };
          };
        }
      '';
      description = ''
        Functions for writing units.

        `present names`: the names in `names` that are enabled units on this machine. Use it
        for units only some machines have, such as `syslogd`.

        `waitFor.path`, `waitFor.socket`, `waitFor.pidfile`: take a path and return a command
        that blocks until it exists. `waitFor.bus` takes a D-Bus name and blocks until it has
        an owner on the system bus; use it as `readiness.waitFor.check.command` for a daemon
        reached over D-Bus. As a oneshot's command they make a gate other units can
        require. Bound the wait with the oneshot's `startTimeout`.
      '';
    };

    units = lib.mkOption {
      default = { };
      description = ''
        The system's service graph.

        A unit starts once every unit it requires is ready. A unit that requires nothing starts
        at boot.

        Dependencies govern starting. A running unit keeps running if a unit it requires stops
        or restarts, except on s6-rc, which restarts it too. Units are stopped only by shutdown or
        reconfiguration.
      '';
      type = unitsTypeFor cfg.supportedFeatures.readiness;
    };

  };

  config = {
    # with an argv, the kernel runs finix-init, which execs the backend
    boot.init =
      if initCfg.exec != null then
        lib.getExe finixInit
      else
        throw "providers.init.backend is `${initCfg.backend}`, which gives finix-init nothing to exec.";

    # what finix-init itself needs. mkDefault per entry, not the option default, so a backend
    # can override one entry without replacing the set.
    providers.services.initPaths = lib.mapAttrs (_: lib.mkDefault) (
      lib.getAttrs [ "/sys" "/dev" "/run" ] (import ./init-paths.nix { inherit config; })
    );

    # separate from boot.json, which is the bootspec's
    providers.services.initConfig = lib.mkIf (initCfg.exec != null) (
      pkgs.writeText "finix-init.json" (
        builtins.toJSON {
          version = 1;
          inherit (initCfg) exec;

          # non-mount initPaths, run after activation, shallowest first
          pre =
            let
              op =
                e:
                {
                  directory = {
                    op = "mkdir";
                    inherit (e) path;
                  };
                  symlink = {
                    op = "symlink";
                    from = e.value.target;
                    to = e.path;
                  };
                  fifo = {
                    op = "mkfifo";
                    inherit (e) path;
                    inherit (e.value) mode;
                  };
                  copy = {
                    op = "copyTree";
                    from = "${e.value.from}";
                    to = e.path;
                    inherit (e.value) writable;
                  };
                }
                .${e.kind};
            in
            map op (byDepth (e: e.path) (lib.filter (e: e.kind != "mount") requestedInitPaths));

          # a tmpfs root for finix-init to set up, or null (not `{ }`, which fails to parse)
          root =
            let
              r = config.fileSystems."/" or null;
            in
            if
              r != null
              && lib.elem r.fsType [
                "tmpfs"
                "ramfs"
              ]
            then
              { inherit (r) fsType options; }
            else
              null;

          # virtual filesystems, then neededForBoot ones (except `/`), each shallowest first
          mounts =
            let
              early = lib.filter (fs: fs.neededForBoot && fs.mountPoint != "/") (
                lib.attrValues config.fileSystems
              );

              virtual = map (e: e.value // { mountPoint = e.path; }) (
                lib.filter (e: e.kind == "mount") requestedInitPaths
              );

              shallowestFirst = byDepth (fs: fs.mountPoint);

              named = map (fs: {
                inherit (fs)
                  device
                  mountPoint
                  fsType
                  options
                  ;
              });
            in
            named (shallowestFirst virtual) ++ named (shallowestFirst early);
        }
      )
    );

    # A different init or service manager needs a reboot. Compare backend names: the executables
    # change on every rebuild.
    system.switch.inhibitors.init =
      if initCfg.backend == "self" then cfg.backend else "${initCfg.backend}/${cfg.backend}";

    # poweroff/reboot/halt for the selected backend. hiPrio wins over other inits' binaries
    # of the same name.
    environment.systemPackages = [ (lib.hiPrio shutdownPackage) ];

    warnings =
      lib.optionals (cfg.units != { } && cfg.backend == "none") [
        ''
          no services provider backend has been enabled, yet the following units are defined:
          ${lib.concatStringsSep ", " (lib.attrNames cfg.units)}
          select a backend implementation to use these units
        ''
      ]
      # unsupported capabilities warn: the unit still works, without the guarantee.
      # Unsupported readiness is refused instead, in the assertions.
      ++ lib.optionals (cfg.backend != "none" && !cfg.supportedFeatures.startTimeout) (
        lib.mapAttrsToList (
          name: _:
          "providers.services.units.${name} sets a startTimeout, which the ${cfg.backend} "
          + "implementation cannot bound - a unit which never becomes ready will stall "
          + "everything requiring it."
          # services only: oneshots are bounded by `timeout`
        ) (lib.filterAttrs (_: u: (serviceOf u).startTimeout or null != null) cfg.units)
      )
      ++ lib.optionals (cfg.backend != "none" && !cfg.supportedFeatures.stopTimeout) (
        lib.mapAttrsToList (
          name: _:
          "providers.services.units.${name} sets a stopTimeout, which the ${cfg.backend} "
          + "implementation cannot bound - it will be killed on whatever schedule that "
          + "implementation uses."
        ) (lib.filterAttrs (_: u: (serviceOf u).stopTimeout or null != null) cfg.units)
      )
      ++ lib.optionals (cfg.backend != "none" && !cfg.supportedFeatures.timeoutKill) (
        lib.mapAttrsToList (
          name: _:
          "providers.services.units.${name} sets a timeoutKill, which the ${cfg.backend} "
          + "implementation cannot bound as its own clock - the kill, if any, happens on "
          + "whatever single schedule that implementation uses."
        ) (lib.filterAttrs (_: u: (serviceOf u).timeoutKill or null != null) cfg.units)
      )
      ++ lib.optionals (cfg.backend != "none" && !cfg.supportedFeatures.finish) (
        lib.mapAttrsToList (
          name: _:
          "providers.services.units.${name} sets a finish command, which the ${cfg.backend} "
          + "implementation cannot run - whatever it was meant to clean up will be left."
        ) (lib.filterAttrs (_: u: (serviceOf u).finish or null != null) cfg.units)
      )
      ++ lib.optionals (cfg.backend != "none" && !cfg.supportedFeatures.oneshotDown) (
        lib.mapAttrsToList (
          name: _:
          "providers.services.units.${name} sets a down command, which the ${cfg.backend} "
          + "implementation cannot run - stopping or restarting this oneshot will not undo "
          + "what its command set up."
        ) (lib.filterAttrs (_: u: ((u.type.oneshot or { }).down or null) != null) cfg.units)
      )
      # an unsupported `user` means the unit runs as root
      ++ lib.optionals (cfg.backend != "none") (
        lib.optionals (!cfg.supportedFeatures.user) (
          lib.mapAttrsToList (
            name: unit:
            "providers.services.units.${name} is to run as ${unit.user}, which the ${cfg.backend} "
            + "implementation cannot arrange - it will run as root instead."
          ) (lib.filterAttrs (_: u: u.user != null) cfg.units)
        )
        ++ lib.optionals (!cfg.supportedFeatures.group) (
          lib.mapAttrsToList (
            name: unit:
            "providers.services.units.${name} is to run under the group ${unit.group}, which the "
            + "${cfg.backend} implementation cannot arrange."
          ) (lib.filterAttrs (_: u: u.group != null) cfg.units)
        )
        ++ lib.optionals (!cfg.supportedFeatures.path) (
          lib.mapAttrsToList (
            name: _:
            "providers.services.units.${name} sets a path, which the ${cfg.backend} "
            + "implementation cannot give it - its command must name what it runs absolutely."
          ) (lib.filterAttrs (_: u: u.path != [ ]) cfg.units)
        )
      );

    assertions = [
      {
        assertion = danglingEdges == [ ];
        message = ''
          providers.services units require units which are not defined:
          ${lib.concatStringsSep "\n" danglingEdges}
        '';
      }

      {
        assertion = scan.cycle == null;
        message = ''
          providers.services units form a dependency cycle, so none of them could ever start:
          ${lib.concatStringsSep " -> " (scan.cycle or [ ])}
        '';
      }

      # every baseline path must be requested or claimed
      (
        let
          unsaid = lib.filter (p: !(cfg.initPaths ? ${p})) cfg.baselineInitPaths;
        in
        {
          assertion = initCfg.exec == null || unsaid == [ ];
          message = ''
            providers.services backend `${cfg.backend}` with providers.init backend `${initCfg.backend}` says
            nothing about ${lib.concatStringsSep ", " unsaid}.

            Each of these is expected before userspace starts, so each has to be in
            `providers.services.initPaths`: asked of finix-init, from
            modules/providers/services/init-paths.nix, or set to `null` if the init mounts it
            itself.
          '';
        }
      )
    ]

    # no edges between shutdown units and the rest
    ++ lib.mapAttrsToList (
      name: unit:
      let
        mine = shutdownLib.isShutdown unit;
        crossing = lib.filter (
          dep: cfg.units ? ${dep} && shutdownLib.isShutdown cfg.units.${dep} != mine
        ) unit.requires;
      in
      {
        assertion = crossing == [ ];
        message =
          if mine then
            ''
              providers.services.units.${name} is a shutdown unit, and requires units which are
              not: ${lib.concatStringsSep ", " crossing}

              A shutdown unit runs after every other unit has stopped, so its `requires` order
              it among the other shutdown units and can name nothing else.
            ''
          else
            ''
              providers.services.units.${name} requires shutdown units, which only run on the
              way down: ${lib.concatStringsSep ", " crossing}
            '';
      }
    ) cfg.units

    # unsupported readiness is refused: dependants would start too early, or a forking daemon
    # would be restarted forever
    ++ lib.optionals (cfg.backend != "none") (
      lib.mapAttrsToList (name: unit: {
        assertion = false;
        message = ''
          providers.services.units.${name} reports readiness by ${readinessNameOf unit}, which
          the ${cfg.backend} implementation cannot observe.

          It observes: ${lib.concatStringsSep ", " cfg.supportedFeatures.readiness}
        '';
      }) (lib.filterAttrs (_: unsupportedReadiness) cfg.units)
    );
  };
}
