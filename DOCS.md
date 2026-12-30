# BoxD docs

## Building

Run `./setup.sh` from the BoxD checkout. The script asks whether to build the QEMU disk image or ISO, downloads required archives when they are absent, compiles BoxD and NetworkD, then fetches `tape-utils` and builds `tape` and `tapepack` from it. This keeps their source out of the BoxD checkout.

The build needs the project toolchain and image utilities, including Bash, Git, curl, Crystal, Shards, GCC, tar, zstd, parted, filesystem tools, GRUB, and QEMU/KVM for the QEMU path. Disk use can exceed 20 GB after assets and build output are present.

To select the tape-utils source, set these before running setup:

```sh
TAPE_UTILS_REF=main ./setup.sh
TAPE_UTILS_REPO=https://github.com/toxichemicals/tape-utils.git ./setup.sh
TAPE_UTILS_DIR=/path/to/tape-utils ./setup.sh
```

`TAPE_UTILS_DIR` uses an existing checkout and updates it to the requested ref. `TAPE_UTILS_REPO` changes the remote; `TAPE_UTILS_REF` selects its branch or tag.

## BoxD components

- `BoxD` is the init system.
- `NetworkD` manages networking; see `box net help`.
- `box` controls BoxD and NetworkD services.
- `tape` installs/removes packages and syncs the package index. Use `tape --help` for commands.
- `tapepack` builds BoxD `.tar.zst` packages from `build.me`; see the tape-utils README for its format and flags.

The generated root filesystem is staged under `slapinroot`; build artifacts and disk images are placed under `BoxedOS`.
