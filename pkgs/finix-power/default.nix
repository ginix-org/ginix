{
  lib,
  stdenv,
  rustPlatform,
  pkgsStatic,
}:
# The last step of a minimal PID 1's shutdown; see src/main.rs. Static, like finix-init: it runs
# after the service manager has stopped.
# Dynamic on FreeBSD, for which nixpkgs cannot build static.
(if stdenv.hostPlatform.isLinux then pkgsStatic.rustPlatform else rustPlatform).buildRustPackage {
  pname = "finix-power";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  # tested in VMs (tests/providers)
  doCheck = false;

  stripAllList = [ "bin" ];

  meta = {
    description = "sync, then reboot, power off or halt";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux ++ lib.platforms.freebsd;
    mainProgram = "finix-power";
  };
}
