{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;

  # options about how a switch treats a unit, not what it runs
  lifecycle = [
    "terminal"
    "restartIfChanged"
    "reloadTriggers"
    "startTimeout"
    "stopTimeout"
    "timeoutKill"
  ];

  # A hash of the unit's contract definition. A switch restarts a unit when it changes. Backends
  # store it with the unit so `list` can report it back.
  #
  # Changing what goes into the hash changes every fingerprint, and the next switch then
  # restarts every unit.
  fingerprintOf =
    unit:
    let
      kind = lib.head (lib.attrNames unit.type);
      variant = unit.type.${kind};

      # null finish/down/timeoutKill are excluded, so adding those options did not
      # change every fingerprint - and restart the tree - on the upgrade that added them
      variantHash = lib.filterAttrs (
        k: v:
        !(lib.elem k [
          "finish"
          "down"
        ])
        || v != null
      ) (removeAttrs variant lifecycle);

      body = {
        # `type` carries the command and readiness of whichever kind this is, so it covers
        # on its own what three separate fields used to.
        #
        # Less the lifecycle options, which live on the kind too but are hashed below in
        # the shape they had when they were the unit's own - so that moving them changed no
        # fingerprint, and the first switch across that move restarted nothing. `terminal`
        # and `restartIfChanged` were never part of it, and are not now.
        type.${kind} = variantHash;

        inherit (unit)
          user
          group
          environment
          ;
        startTimeout = variant.startTimeout or null;
        stopTimeout = variant.stopTimeout or null;
        timeoutKill = variant.timeoutKill or null;
        path = map toString unit.path;

        # the files the unit reads and does not name. Everything else here is something
        # the unit says about itself; this is the one thing it cannot, since a daemon
        # reading /etc/foo.conf at a fixed path leaves no trace of that in its own
        # definition. See the option for why that matters.
        reloadTriggers = map toString (variant.reloadTriggers or [ ]);

        # what it waits for is part of what it is: the same command started after something
        # else is a different unit
        inherit (unit) requires;
      };
    in
    builtins.substring 0 16 (
      builtins.hashString "sha256" (
        builtins.toJSON (if body.timeoutKill == null then removeAttrs body [ "timeoutKill" ] else body)
      )
    );

  # Start order: a topological sort, each unit after everything it requires. Cycles are
  # refused by an assertion. Stopping needs no order.
  order =
    let
      visit =
        acc: name:
        if lib.elem name acc.seen then
          acc
        else
          let
            deps = lib.filter (d: enabled ? ${d}) (enabled.${name}.requires or [ ]);
            inner = lib.foldl visit (acc // { seen = acc.seen ++ [ name ]; }) deps;
          in
          inner // { out = inner.out ++ [ name ]; };
    in
    (lib.foldl visit {
      seen = [ ];
      out = [ ];
    } (lib.attrNames enabled)).out;

  # the new units, in the format `list` uses
  incoming = pkgs.writeText "services-incoming" (
    lib.concatMapStringsSep "\n" (name: "${name}\t${fingerprintOf enabled.${name}}") order
  );

  # shutdown units have no running process, so a switch ignores them
  enabled = (import ./shutdown.nix { inherit pkgs lib; }).bootSideOf cfg.units;

  # units with a `reload` command
  reloadable = lib.filterAttrs (_: u: (u.type.service.reload or null) != null) enabled;

  # units with `restartIfChanged = false`
  pinned = lib.filterAttrs (
    _: u: !(u.type.${lib.head (lib.attrNames u.type)}.restartIfChanged or true)
  ) enabled;

  pinnedNames = pkgs.writeText "services-pinned" (
    lib.concatMapStringsSep "\n" (n: n) (lib.sort (a: b: a < b) (lib.attrNames pinned)) + "\n"
  );

  reloadableNames = pkgs.writeText "services-reloadable" (
    lib.concatMapStringsSep "\n" (n: n) (lib.sort (a: b: a < b) (lib.attrNames reloadable)) + "\n"
  );

  reloadCommands = pkgs.runCommand "services-reload-commands" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (name: unit: ''
        printf '#!%s\nexec %s\n' \
          ${lib.escapeShellArg pkgs.runtimeShell} ${lib.escapeShellArg unit.type.service.reload} > $out/${name}
        chmod +x $out/${name}
      '') reloadable
    )
  );

  sw = cfg.switch;

  engine = pkgs.writeShellApplication {
    name = "providers-services-switch";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # Reconcile the running units with the new ones, using the backend's `list`, `activate`
      # and `deactivate`.

      incoming=${incoming}
      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT

      sort "$incoming" > "$work/incoming"
      ${sw.list} | sort > "$work/current"

      # a changed unit appears in both: old fingerprint in gone, new one in arrived
      comm -13 "$work/incoming" "$work/current" | cut -f1 | sort > "$work/gone"
      comm -23 "$work/incoming" "$work/current" | cut -f1 | sort > "$work/arrived"

      # changed units: in both. Inputs are pre-sorted files; `<(...)` is bash-only.
      comm -12 "$work/gone" "$work/arrived" > "$work/changed"

      # changed units with a reload command are reloaded, not restarted
      comm -12 "$work/changed" "${reloadableNames}" > "$work/reload"

      # Changed units with restartIfChanged = false are left running. Their change stays
      # pending until they restart.
      comm -12 "$work/changed" "${pinnedNames}" > "$work/pinned"

      # the rest are stopped or started; reloaded units are in neither list
      comm -23 "$work/gone" "$work/reload" | comm -23 - "$work/pinned" > "$work/stop"
      comm -23 "$work/arrived" "$work/reload" | comm -23 - "$work/pinned" > "$work/start-set"

      # Filter `incoming` to keep dependency order. Via a file: grep closing a pipe early
      # raises SIGPIPE under pipefail.
      cut -f1 "$incoming" > "$work/ordered"
      grep -xF -f "$work/start-set" "$work/ordered" > "$work/start" || true

      if [ -s "$work/stop" ]; then
        echo "stopping: $(tr '\n' ' ' < "$work/stop")"
        ${sw.deactivate} < "$work/stop" || echo "  deactivation reported a failure" >&2
      fi

      if [ -s "$work/start" ]; then
        echo "starting: $(tr '\n' ' ' < "$work/start")"
        ${sw.activate} < "$work/start" || echo "  activation reported a failure" >&2
      fi

      # reloads run the unit's own command, not through the backend
      if [ -s "$work/reload" ]; then
        echo "reloading: $(tr '\n' ' ' < "$work/reload")"
        while read -r unit; do
          if ! "${reloadCommands}/$unit"; then
            echo "  reload of $unit failed" >&2
          fi
        done < "$work/reload"
      fi
    '';
  };
in
{
  options.providers.services.switch = {
    list = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        A program printing each active unit as `name<TAB>fingerprint`, one per line. The
        fingerprint is the one from {option}`fingerprints` when the unit was written.

        Printing nothing makes every unit look new, so {option}`activate` gets the whole tree.
        Use this when the implementation reconciles from its own configuration.
      '';
    };

    activate = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        A program that reads unit names on stdin, one per line, and starts them. Names arrive
        in dependency order. It may ignore them and reload its configuration instead.
      '';
    };

    deactivate = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        A program that reads unit names on stdin, one per line, and stops them, in any order.
      '';
    };

    fingerprints = lib.mkOption {
      type = with lib.types; attrsOf str;
      internal = true;
      readOnly = true;
      description = ''
        Each unit's fingerprint. The implementation stores it with the unit for {option}`list`.
      '';
    };

    supported = lib.mkOption {
      type = lib.types.bool;
      internal = true;
      readOnly = true;
      description = ''
        Whether the implementation supplies `list`, `activate` and `deactivate`.
      '';
    };
  };

  config = {
    providers.services.switch.fingerprints = lib.mapAttrs (_: fingerprintOf) enabled;

    providers.services.switch.supported =
      sw.list != null && sw.activate != null && sw.deactivate != null;

    # "" when unsupported, so switch-to-configuration can always substitute it
    system.build.servicesSwitch = if cfg.switch.supported then lib.getExe engine else "";

    warnings = lib.optional (cfg.units != { } && cfg.backend != "none" && !cfg.switch.supported) ''
      the ${cfg.backend} services provider does not supply list/activate/deactivate, so
      switching cannot reconcile units and will fall back to whatever that implementation
      does on its own.
    '';
  };
}
