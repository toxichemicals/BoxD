# BoxD Linux
You have stumbled upon BoxD Linux!

# What is it?
BoxD Linux is a new Linux distro featuring a base chain of it's own tools.

# Stuffs

1. BoxD -- A custom init system that is BLAZING fast (In its current state) (I swear it boots in like half a sec --cyberstar) 
2. NetworkD -- A simple made from scratch network manager that can be tweaked and edited with using "box net help".
3. Box -- A tool that has the usability of systemctl and speed and simpliticy of runit the for the user to control BoxD & NetworkD with.
4. tape -- the package manager for installing, removing, and syncing BoxD packages.
5. tapepack -- builds BoxD packages from a `build.me` file.

# What it's got
* Linux 7.3-rc5 -- with a bunch of stuffs
* Neovim
* Nano
* Curl
* Fastfetch
* Busybox
* tape and tapepack (package manager and package builder)
* Doas -- a drop-in-replacement for sudo. You can still use the sudo command, but it may look different.
* Xfce4

# Why should you, the user, choose this distro?
You shouldn't. Goofy-goober.

# Build
* `./run.sh` launches the full build in QEMU; use `./scripts/setup.sh` to choose QEMU or ISO. The setup script fetches BoxD-init's default branch for `boxd` and `box`, and tape-utils for tape and tapepack. Set `TAPE_UTILS_REF` to select a tape-utils branch or tag. Shared libraries are compiled from package sources inside a temporary bootstrap chroot, so the host does not need to be Arch.
* Runtime libraries are inventoried in `scripts/SharedLibs/sources.txt` and built from their Arch/XLibre package recipes or direct upstream source repositories during setup.
# Storage Warning
I recommend you have a very fast SSD and a boatload of storage, because this project after everything is compiled and stuffed together, is really large because of redundancies that I have to fix in the future. Folder size can get to 20gb+ --t0x1ch3m1cals
# TO-DO: Dependencies
* crystal compiler
* glibc/gcc
* qemu/kvm
* bash
* coreutils
* util-linux
* parted
* dosfstools
* e2fsprogs
* grub
* curl
* tar
* zstd
* rsync
* openssh
* file
* ^-- This is probably REALLY inaccurate, I forgot entirely about this, and I have no clue what I have added, removed, etc.. --t0x1ch3m1cals


# Contributors
* t0x1ch3m1cals (Lead-Dev)
* cyberstar (Co-Dev)

