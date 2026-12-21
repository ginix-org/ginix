{
  lib,
  stdenv,
  rustPlatform,
  pkgsStatic,
}:
# The `waitFor` readiness kinds, as one binary; see src/main.rs. Static, like finix-init: it
# runs in early units.
# Dynamic on FreeBSD, for which nixpkgs cannot build static.
(if stdenv.hostPlatform.isLinux then pkgsStatic.rustPlatform else rustPlatform).buildRustPackage {
  pname = "finix-wait";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  # no dependencies to resolve, so the lock has one entry and nothing to vendor.
  doCheck = false;

  stripAllList = [ "bin" ];

  meta = {
    description = "block until a path, socket or pidfile says its unit is live";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux ++ lib.platforms.freebsd;
    mainProgram = "finix-wait";
  };
}
