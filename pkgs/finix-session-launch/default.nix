{
  lib,
  stdenv,
  rustPlatform,
  pkgsStatic,
}:
# Runs a login session; see src/main.rs. Static, like finix-init, so it needs no interpreter.
# Reads /etc/finix/session-launch, written by `providers.services.user.sessionLauncher`.
# Dynamic on FreeBSD, for which nixpkgs cannot build static.
(if stdenv.hostPlatform.isLinux then pkgsStatic.rustPlatform else rustPlatform).buildRustPackage {
  pname = "finix-session-launch";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  # no dependencies to resolve, so the lock has one entry and nothing to vendor.
  doCheck = false;

  stripAllList = [ "bin" ];

  meta = {
    description = "start a session's payload and the service tree beside it";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux ++ lib.platforms.freebsd;
    mainProgram = "finix-session-launch";
  };
}
