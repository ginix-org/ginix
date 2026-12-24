# Applies kernel variables, as a providers.services unit.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  # generated here, not read back from `environment.etc` (see below)
  sysctlConf = pkgs.writeText "60-harmonix.conf" (
    lib.concatStrings (
      lib.mapAttrsToList (
        n: v: lib.optionalString (v != null) "${n}=${if v == false then "0" else toString v}\n"
      ) config.boot.kernel.sysctl
    )
  );
in
{
  config = {
    environment.etc."sysctl.d/60-harmonix.conf".source = sysctlConf;

    # both skip keys the kernel lacks, so one does not fail the unit
    system.commands.applySysctl = {
      linux = "${pkgs.procps}/bin/sysctl -e -p ${sysctlConf}";
      freebsd = "${pkgs.freebsd.sysctl}/bin/sysctl -i -f ${sysctlConf}";
    };

    providers.services.units.sysctl = {
      description = "apply kernel variables";

      # no requires; daemons that read a value it sets require this unit

      # The generated file, not `environment.etc`, where most backends put the unit itself
      # (infinite recursion).
      type.oneshot.command = config.system.run.applySysctl;
    };
  };
}
