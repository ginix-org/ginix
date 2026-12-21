# elogind as the `providers.resumeAndSuspend` implementation, via /etc/elogind/system-sleep.
#
# Hooks run as `pre <kind>` before sleep and `post <kind>` after. `suspend` and `hibernate` are
# both `pre`, with the kind in `$2`; `resume` is `post` for either.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.elogind;

  enabled = lib.filterAttrs (_: hook: hook.enable) config.providers.resumeAndSuspend.hooks;

  # sorted by priority, then name, into one script: elogind only orders by filename
  ordered = lib.sort (
    a: b: if a.priority != b.priority then a.priority < b.priority else a.name < b.name
  ) (lib.mapAttrsToList (name: hook: hook // { inherit name; }) enabled);

  section =
    event:
    lib.concatMapStrings (hook: ''

      # ${hook.name} (priority ${toString hook.priority})
      ${hook.action}
    '') (lib.filter (hook: hook.event == event) ordered);

  sleepHook = pkgs.writeShellScript "elogind-system-sleep" ''
    # no `set -e`: one hook failing should not skip the others
    set -u

    case "$1" in
      pre)
        case "$2" in
          hibernate|hybrid-sleep)
            ${section "hibernate"}
            ;;
        esac
        ${section "suspend"}
        ;;

      post)
        ${section "resume"}
        ;;
    esac

    exit 0
  '';
in
{
  options.providers.resumeAndSuspend = {
    backend = lib.mkOption {
      type = lib.types.enum [ "elogind" ];
    };
  };

  config = lib.mkMerge [
    (lib.mkIfKernel config "services.elogind" [ "linux" ] {
      providers.resumeAndSuspend.backend = lib.mkDefault "elogind";
    })

    (lib.mkIf (config.providers.resumeAndSuspend.backend == "elogind" && enabled != { }) {
      assertions = [
        {
          assertion = cfg.enable;
          message = ''
            providers.resumeAndSuspend.backend is "elogind", and elogind is not enabled - so
            nothing would run the ${toString (lib.length ordered)} hook(s) defined in
            providers.resumeAndSuspend.hooks.
          '';
        }
      ];

      environment.etc."elogind/system-sleep/hooks" = {
        source = sleepHook;
        mode = "0755";
      };
    })
  ];
}
