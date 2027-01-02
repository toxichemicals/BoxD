# BoxD docs

## Building

Run `./scripts/setup.sh` from the BoxD checkout to choose a QEMU disk image or ISO. Run `./run.sh` to skip the prompt and build/launch QEMU. Setup downloads required archives when they are absent, fetches `BoxD-init` for the `boxd` and `box` sources, compiles BoxD and NetworkD, then fetches `tape-utils` and builds `tape` and `tapepack` from it. The external utility sources stay outside the BoxD checkout.

The build needs the project toolchain and image utilities, including Bash, Git, curl, Crystal, Shards, GCC, tar, zstd, parted, filesystem tools, GRUB, and QEMU/KVM for the QEMU path. Disk use can exceed 20 GB after assets and build output are present.

To select the tape-utils source, set these before running setup:

```sh
TAPE_UTILS_REF=main ./scripts/setup.sh
TAPE_UTILS_REPO=https://github.com/toxichemicals/tape-utils.git ./scripts/setup.sh
TAPE_UTILS_DIR=/path/to/tape-utils ./scripts/setup.sh
```

`TAPE_UTILS_DIR` uses an existing checkout and updates it to the requested ref. `TAPE_UTILS_REPO` changes the remote; `TAPE_UTILS_REF` selects its branch or tag.

To select the BoxD init and control utility source:

```sh
BOXD_INIT_REF=main ./scripts/setup.sh
BOXD_INIT_REPO=https://github.com/toxichemicals/BoxD-init.git ./scripts/setup.sh
BOXD_INIT_DIR=/path/to/BoxD-init ./scripts/setup.sh
```

`BOXD_INIT_DIR` uses an existing checkout and updates it to the requested ref. `BOXD_INIT_REPO` changes the remote; `BOXD_INIT_REF` selects its branch or tag. The defaults use the `main` branch of `https://github.com/toxichemicals/BoxD-init.git` in a temporary checkout.

## BoxD components

- `BoxD` is the init system.
- `NetworkD` manages networking; see `box net help`.
- `box` controls BoxD and NetworkD services.
- `tape` installs/removes packages and syncs the package index. Use `tape --help` for commands.
- `tapepack` builds BoxD `.tar.zst` packages from `build.me`; see the tape-utils README for its format and flags.

The generated root filesystem is staged under `slapinroot`; build artifacts and disk images are placed under `BoxedOS`.

## Shared libraries

`scripts/SharedLibs/sources.txt` inventories runtime library files and symlinks. Its source templates point at Arch packaging Git repositories and XLibre's Arch packaging repositories. The builder queries repository `.files` indexes to map paths to package recipes; `.db` indexes do not contain file ownership lists. Retired Arch entries for libFS and libdmx point directly to their X.Org source repositories.

The tapepack `build.me` runs `build-libraries.py`. For Arch and XLibre packages, the script clones each source recipe, runs `makepkg --syncdeps --noconfirm --cleanbuild --clean`, and stages the package's shared objects. The retired libFS and libdmx projects are cloned from X.Org and built directly. Source URLs and commits are recorded in the resulting package. Older library names are matched to current package outputs by library family. Paths with no current source are listed for removal, and `setup.sh` removes the old library inventory before installing the newly built outputs. It does not download old shared-library binaries for reuse. If a package has changed its SONAME, the old name is not relabeled; executables linked only to that old ABI need to be rebuilt.

This long build does not require an Arch host. `build-in-chroot.sh` downloads an official Arch bootstrap rootfs, configures it as a temporary chroot, and installs its build tools there. The host needs x86_64 Linux, sudo, curl, tar, zstd, and mount/chroot support. Run BoxD setup as an unprivileged user; sudo is used to prepare the chroot, while package recipes build as a normal user inside it. PKGBUILDs fetch and compile their upstream sources, and their declared build dependencies are installed inside the disposable build environment. Current shared-object outputs from source-built packages are copied into BoxD's library payload; the bootstrap's binary libraries are not copied into `slapinroot`. This should also run from BoxD once its mount/chroot and host-tool support is ready. The source inventory covers Arch core, extra, multilib, and XLibre stable package recipes; package versions follow each repository's current state.
