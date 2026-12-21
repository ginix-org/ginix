{
  lib,
  pkgsStatic,
}:
# PID 1 on every boot path: finix-initrd in the initrd (src/bin/finix-initrd.rs), finix-init
# after it or without one (src/main.rs).
#
# Static: without an initrd it runs before anything is set up, and it needs no closure. musl,
# since nixpkgs has no static glibc.
pkgsStatic.rustPlatform.buildRustPackage {
  pname = "finix-init";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  # the unit tests are pure parsing; the PID 1 behaviour itself is the VM tests' business
  doCheck = true;

  # `--strip-all`: 634k to 463k. Nothing reads the symbols, since panics abort.
  stripAllList = [ "bin" ];

  meta = {
    description = "finix PID 1 preamble: prepare /, activate the configuration, exec the service manager";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "finix-init";
  };
}
