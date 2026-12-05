# system/

This directory holds the parts of the machine that **stow cannot own**: state,
not file content.

The split is deliberate:

| Layer | Owns | Mechanism |
| --- | --- | --- |
| `dotfiles/` | file content (home, `/etc`, `/usr`, `/dev`) | `xstow` |
| `system/` | packages, services, users, ZFS, boot, machine identity | `bootstrap.sh` |
| `/var/backups/eudaimonia/` | files displaced during `apply` | timestamped backup |

## Commands

```sh
# on the old machine: refresh the repo from the running system
./bootstrap.sh export

# on the new machine: install everything portable
./bootstrap.sh apply

# also build the kernel and write the ZFSBootMenu command line
./bootstrap.sh apply --full

# compare the live system with the repo
./bootstrap.sh doctor
```

`apply` is idempotent. It backs up conflicting target files instead of
overwriting them silently, then stows the repo over the top.

## What is captured

- `/etc/apk/world`, `/etc/apk/repositories`, and the local signing keys.
- The full `dotfiles/chimera` tree, including the files that were previously
  outside stow: `rc.local`, `security/limits*`, `udev/rules.d`, `modules-load.d`,
  `initramfs-tools`, Legion fan presets, `monthly-maintenance`, UPower battery
  policy, and the user dinit services.
- dinit enablement (`/etc/dinit.d/boot.d`) with conditions:
  `always`, `legion`, `zfs`, `nix`, `amd`.
- ZFS dataset and pool properties, excluding read-only creation-time values.
- The ZFSBootMenu command line, with machine-specific values substituted at
  apply time.
- Rootless container ID ranges (`/etc/subuid`, `/etc/subgid`).
- The target user, groups, hostname, and timezone in `manifest.conf`.

## What is deliberately not captured

- **Secrets**: SSH/GPG keys, browser profiles, tokens, `/etc/shadow`, Wi-Fi
  passwords, and the ZFS host ID. `doctor` scans for obvious private keys.
- **ZFS pool/dataset creation**: `apply` assumes a bootable Chimera install on
  an existing ZFS root. It does not partition, create pools, or install
  ZFSBootMenu.
- **Custom binaries** built outside `apk`: `hana` and `chrysanth` (source
  checked out as submodules and built in place), plus `Xorg`, `scrot`,
  `glslViewer`, `vim`, `ollama`, etc. The built artifacts themselves are not
  captured; rebuild them from source.
- **The Nix store** and language toolchains (`~/.cargo`, `~/.bun`, `~/.pyenv`,
  `~/.zvm`). Reinstall those with their own tools.
- **Machine-specific config**: `/etc/fstab` is preserved from the target;
  `/etc/X11/xorg.conf.d/10-monitor.conf` and `gamemode.ini` (`pin_cores`) are
  hardware-specific and should be reviewed after a cross-model apply.

## Kernel

The kernel is not copied as a binary. `./bootstrap.sh kernel` clones
`akai-linux-kernel` and runs its reproducible build. The newest profile is
AMD-only and tuned for the Legion 7 16ARHA7, so the script refuses to build on
different hardware or on Intel unless `--force` is given.

The boot command line is rendered from `state/boot-cmdline`. It substitutes:

- `root=zfs:` from `ZFS_DATASET`
- `nohz_full` / `rcu_nocbs` / `isolcpus` / `irqaffinity` from the detected CPU
  count (or the overrides in `manifest.conf`)
- AMD-only arguments are dropped on non-AMD CPUs
- `nvme_core.*` is dropped when there is no NVMe
- `spl.spl_hostid` is never copied

`mitigations=off` is controlled by `ENABLE_MITIGATIONS_OFF` in the manifest.

## First run on a new machine

1. Install Chimera Linux on the target (ZFS root + ZFSBootMenu if you want the
   same boot flow).
2. Clone this meta-repo with submodules.
3. `sudo ./bootstrap.sh apply --full`
4. `./bootstrap.sh doctor`
5. Reboot and pick the new kernel in ZFSBootMenu.

If the target is not the same laptop model, use `./bootstrap.sh apply` first
(no `--full`) and review the hardware-specific files before building a kernel.
