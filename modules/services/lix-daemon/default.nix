{
  modules,
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.lix-daemon;
in
{
  imports = [
    modules.nix-daemon
    (lib.mkAliasOptionModule [ "services" "lix-daemon" ] [ "services" "nix-daemon" ])
  ];

  config = lib.mkIfKernel config "services.lix-daemon" [ "linux" "freebsd" ] {
    services.nix-daemon.package = lib.mkDefault pkgs.lix;

    # Required for sandboxed builds with pasta to work
    boot.kernelModules = lib.mkIf pkgs.stdenv.hostPlatform.isLinux [ "tun" ];
    # a fallback: udev's default rules already cover it
    providers.devices.rules.nodes.tun = {
      match.kernel = "tun";
      mode = "0666";
      fallback = true;
    };
  };
}
