# Applies kernel variables, as a providers.services unit.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  # generated here, not read back from `environment.etc` (see below)
  sysctlConf = pkgs.writeText "60-finix.conf" (
    lib.concatStrings (
      lib.mapAttrsToList (
        n: v: lib.optionalString (v != null) "${n}=${if v == false then "0" else toString v}\n"
      ) config.boot.kernel.sysctl
    )
  );
in
{
  config = {
    # landed for sysctl --system, which reads /etc/sysctl.d by default; the
    # unit applies the same generated file directly
    environment.etc."sysctl.d/60-finix.conf".source = sysctlConf;

    providers.services.units.sysctl = {
      description = "apply kernel variables";

      # no requires; daemons that read a value it sets require this unit

      # The generated file, not `environment.etc`, where most backends put the unit itself
      # (infinite recursion). `-e` so a key the kernel lacks does not fail the unit.
      type.oneshot.command = "${pkgs.procps}/bin/sysctl -e -p ${sysctlConf}";
    };
  };
}
