{
  lib,
  rustPlatform,
}:
# The `initctl` front-end; see src/main.rs. Dynamically linked, unlike the other finix
# binaries: it runs on a booted machine, and `getpwuid` must use NSS.
rustPlatform.buildRustPackage {
  pname = "finix-ctl";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  # unit tests for `resolve`; the VM tests in tests/providers cover the rest
  doCheck = true;

  meta = {
    description = "inspect and control units across the system and user trees";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux ++ lib.platforms.freebsd;
    mainProgram = "initctl";
  };
}
