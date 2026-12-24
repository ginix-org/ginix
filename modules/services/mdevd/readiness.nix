# mdevd's only readiness signal is s6's: a newline on the `-D` descriptor once it listens on
# the netlink. A backend without s6 readiness gets the newline caught in a file and a check that
# waits for it, then removes it so a restart cannot pass on an old one.
{ pkgs, lib }:
{
  # the backend's supportedFeatures.readiness
  supported,
  # where the newline lands; /run moves from the initrd to the system, so each needs its own
  file,
  command,
  # prefix for `rm` and a `sleep` that takes fractions: the system gives units no PATH
  bin,
}:
if lib.elem "s6" supported then
  {
    inherit command;
    readiness = {
      s6.flag = "-D";
    };
  }
else
  {
    command = toString (
      pkgs.writeScript "mdevd-ready-file" ''
        #!/bin/sh
        ${bin}rm -f ${file}
        exec ${command} -D 3 3>${file}
      ''
    );
    readiness.waitFor.check.command = toString (
      pkgs.writeScript "mdevd-ready" ''
        #!/bin/sh
        until [ -s ${file} ]; do ${bin}sleep 0.1; done
        ${bin}rm -f ${file}
      ''
    );
  }
