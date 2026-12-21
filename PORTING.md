# Porting off Linux

Linux-specific code to change before harmonix runs on another kernel, FreeBSD first.

A minimal FreeBSD system (runit, with `boot.kernel`, `boot.initrd` and `boot.bootspec` disabled)
stops evaluating at the setuid wrappers (F4). It does not build either: its
default packages and units are Linux only.

## A. Decide first

- [ ] **A1** Commands that differ between kernels: `system.commands`, in a PR of its own. The
      module that owns a job lists the command for each kernel.
- [x] **A2** `lib.mkIfKernel` names the kernels each service, program and backend supports.
      Enabling one on another kernel is an error. Add `"freebsd"` once
      a module evaluates there and has no Linux-only part.
- [ ] **A3** A test that boots a FreeBSD system. `tests/modules/freebsd.nix` evaluates every module
      that lists freebsd.

## B. On every system by default

- [ ] **B1** `environment/path/default.nix`: `acl`, `attr`, `libcap`, `procps`, `util-linux`, and
      `su` from shadow. Left out where nixpkgs lacks them; nothing replaces them on FreeBSD yet.
- [ ] **B2** `hardware/console*.nix`: `kbd`, busybox `loadkmap`, `setvesablank`. FreeBSD:
      `kbdcontrol`, `vidcontrol`.
- [ ] **B3** `programs/modprobe`: `kmod`, its blacklists, the `modprobe` unit, and a write to
      `/proc/sys/kernel/modprobe` in activation. FreeBSD: `kldload`.
- [ ] **B4** `programs/shadow`: the package, `login.defs`, and wrappers for `newuidmap`,
      `newgidmap`, `newgrp` and `sg`.
- [x] **B5** `users/options.nix:159`: `pkgs.shadow` as the default shell package.
- [ ] **B6** `system/activation/default.nix`: `shadow`, `nettools` and `util-linux` on the
      activation `PATH`; `ln -sfn /run /var/run`, which is a real directory on FreeBSD.
- [ ] **B7** `environment/etc/default.nix`: `/etc/mtab` links to `/proc/mounts`.
- [ ] **B8** Linux sysctls set unconditionally: `boot/sysctl.nix` (`kernel.kptr_restrict`,
      `vm.max_map_count`) and `networking/default.nix` (`net.core.*`, `net.ipv4.*`,
      `net.ipv6.conf.*`).
- [ ] **B9** `security/wrappers/default.nix`: `mount` and `umount` from util-linux;
      `fusermount3`.
- [x] **B10** `services/dbus/default.nix:33`: dbus is built with systemd support.

## C. Units every system runs

- [ ] **C1** `providers/services/mounts.nix`: util-linux `mount -a -o X-mount.mkdir`.
- [ ] **C2** `boot/providers.services.nix`: the store remount uses `findmnt` and bind mounts.
      FreeBSD: nullfs.
- [ ] **C3** `boot/sysctl.providers.services.nix`: procps `sysctl -e -p`. FreeBSD: `sysctl -f`.
- [ ] **C4** `networking/providers.services.nix`: nettools `hostname -F`; `network-online` reads
      `/proc/net/route`.
- [ ] **C5** `security/wrappers/providers.services.nix`: `setcap`.
- [ ] **C6** `filesystems/providers.services.nix`: `mkswap`, `swapon`, cryptsetup.
- [ ] **C7** `providers/services/shutdown.nix`: `setpriv`; writes to `/dev/kmsg`.
- [ ] **C8** `init/finit/switch-to-configuration.sh`, used by every backend: util-linux `logger`.

## D. Boot

- [ ] **D1** `boot/kernel.nix`: `linuxPackages`, and Linux kernel config and module options.
- [ ] **D2** `boot/initrd*.nix`: on by default. FreeBSD has no initrd.
- [ ] **D3** `boot/bootspec.nix`: on by default, and reads the kernel package even when
      `boot.kernel` is off.
- [ ] **D4** `boot/root.nix`: `root=`, `rootflags=`, `PARTUUID=` and a tmpfs root, which needs
      `pivot_root`. FreeBSD: `vfs.root.mountfrom` in `loader.conf`.
- [ ] **D5** `boot/root.nix:296`: `mountpoint` in activation.
- [ ] **D6** `boot/efi.nix`: efivars in sysfs.
- [ ] **D7** `programs/limine` is the only bootloader, and writes Linux entries. FreeBSD needs its
      own `providers.bootloader` backend.
- [ ] **D8** `providers/services/default.nix:735` and `init-paths.nix`: every backend must provide
      `/sys`, `/sys/fs/cgroup`, `/dev`, `/dev/pts`, `/dev/shm` and `/dev/mqueue`. Make the list per
      kernel.
- [ ] **D9** The same paths, named in each backend: dinit, finit, nxinit, openrc, runit, s6-rc,
      sinit and systemd.

## E. Filesystems

- [ ] **E1** No modules for `ufs`, `nullfs`, `fdescfs` or `devfs`.
- [ ] **E2** `filesystems/default.nix`: labels become `/dev/disk/by-label`. FreeBSD: `/dev/gpt`,
      `/dev/ufs`.
- [ ] **E3** `filesystems/fuse.nix`: `fusermount3`. FreeBSD: `mount_fusefs`.

## F. Accounts, login and privileges

- [ ] **F1** `users/default.nix`: userborn writes `passwd` and `shadow`. FreeBSD: `master.passwd`
      and `pwd_mkdb`.
- [ ] **F2** `security/pam`: Linux-PAM modules (`pam_limits`, `pam_loginuid`, `pam_env`) and the
      `unix_chkpwd` wrapper. FreeBSD: OpenPAM.
- [ ] **F3** PAM stacks written out by hand in `programs/{doas,shadow,sudo}`, `init/openrc` and
      `services/{atd,autologin,fcron,greetd,lemurs,ly,openssh,polkit,sddm}`. One shared
      definition per kernel would replace them.
- [ ] **F4** `security/wrappers/wrapper.c`: capabilities, `prctl` and `/proc`, in every setuid
      wrapper. It stops the bare FreeBSD system from evaluating, and dbus and avahi with it.
- [ ] **F5** `security.wrappers.*.capabilities`, used by gamemode, gnome-keyring, wireshark and
      shadow. FreeBSD has none.
- [ ] **F6** Files and wrappers with group `root`. FreeBSD's gid 0 is `wheel`: dma, doas, fcron,
      fuse, gamemode, gnome-keyring, pam, pmount, sudo and mdevd.
- [ ] **F7** `services/getty`, `ly`, `lemurs`, `autologin`: `agetty` and `/dev/tty1`. FreeBSD:
      `getty` and `/dev/ttyv0`.

## G. Our own programs

- [x] **G1** finix-init: `src/sys/` holds one module per kernel. Type-checked for FreeBSD, never
      run there.
- [ ] **G2** finix-rc does not compile: `RB_AUTOBOOT` and `RB_POWER_OFF`.
- [ ] **G3** finix-rc `latch.rs:51`: `/proc/uptime`. Use a monotonic clock.
- [ ] **G4** finix-rc `switch.rs:132`: the boot environment from `/proc/1/environ`.
- [ ] **G5** finix-rc and runit run units as a user with runit's `chpst`. Dropping privileges in
      finix-rc itself would remove the dependency.
- [x] **G6** finix-wait `main.rs:53`: `/proc/<pid>`. Use `kill(pid, 0)`.
- [x] **G7** finix-session-launch `main.rs:166`: `/proc/self/status`. Use `getuid`.
- [ ] **G8** `providers/init/hosted.nix:42`: loops over `/proc/[0-9]*`.
- [ ] **G9** `init/runit/default.nix:37`: util-linux `setsid`.
- [ ] **G10** Each package but finix-init is static through `pkgsStatic` and lists
      `platforms.linux`. Copy `pkgs/finix-init/default.nix`.
- [ ] **G11** `pkgs/openrc`: needs `libcap`.

G3 compiles on FreeBSD but fails when run.

## H. Services with a Linux part

- [ ] **H1** procps `pkill` to reload: dnsmasq, docker, networkmanager, php-fpm, vnstat and
      wpa_supplicant. Signalling the supervised process would work everywhere.
- [ ] **H2** Network interfaces read from `/sys/class/net`: dnsmasq and ifupdown-ng.
- [ ] **H3** `services/blocky`: `setpriv --ambient-caps` to bind port 53.
- [ ] **H4** `services/ntpdate`: busybox `ntpd` and `hwclock`.
- [ ] **H5** `services/mariadb`: nettools.
- [ ] **H6** `services/sshguard`: always imports nftables. Needs a pf or ipfw backend.
- [ ] **H7** `services/gvfs`: always enables udisks2.
- [ ] **H8** `services/{rsyslog,sysklogd,s6-socklog}` and `providers/logging`: `/dev/log`.
      FreeBSD: `/var/run/log`.
- [ ] **H9** `providers/firewall`: nftables is the only backend.
- [ ] **H10** `virtualisation/`, `image/`: qemu runs, disk images and VM variants assume a Linux
      guest.

## Linux only, not to port

Their `mkIfKernel` list stays `[ "linux" ]`.

- Backends: finit, nxinit, systemd.
- Devices and seats: udev, mdevd, keventd, gardendevd, elogind, sessiond, udisks2.
- Hardware and power: brightnessctl, fwupd, system76-scheduler, thermald, tlp, tiny-dfr,
  power-profiles-daemon, powertop, upower, nvidia, `system/power-management.nix`.
- Networking: iwd, networkmanager, nftables.
- Other: binfmt, docker, incus, fstrim, zram-swap, plymouth, limine's Linux entries, and the
  btrfs, ext4, f2fs, luks, lvm, overlay, squashfs and xfs modules.
