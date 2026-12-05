<div align="center">

# eudaimonia _(εὐδαιμονία)_
###### _noun_ · happiness; well-being.

![](https://raw.githubusercontent.com/akai-hana/assets/main/eudaimonia.png)

</div>

---

# About εὐδαιμονία
This repository contains my complete system-wide configuration. It spans through multiple repositories, including a general dotfiles repo as well as other repositories I've created to separate some components apart.

Some of the components on my system are distinct enough that I decided to dedicate them their own repository, instead of cramming them all under a single "dotfiles" repository. With this though, I lost the centralization benefit of a mono-repo.

To gain this back, I made this eudaimonia repo, which unifies all of the repositories into one meta-repository, bringing back this convenience while also keeping dedicated components separate.

In addition, I also provide some utilities to automate the configuration and syncing of all repositories inside, setting them as git modules. This way, these repositories are always automatically backed up, configured and up-to-date as my system's configuration changes through the time, with the help of a a simple cron job.

Not everything can live in a dotfiles repo, though. Files can be stowed, but packages, services, users, ZFS properties and the boot command line cannot. So the system layer lives directly in this repository, next to the submodules it ties together.

# Structure

```text
eudaimonia/
├── bootstrap.sh   # export / apply / doctor / boot / kernel
├── system/        # packages, services, users, ZFS, boot cmdline, identity
├── dotfiles/      # file content, applied with xstow
└── ...            # component submodules (hana, chrysanth, assets, ...)
```

The split is deliberate. `dotfiles/` owns file *content* and is applied with `xstow`; `system/` owns file-less *state* and is applied by `bootstrap.sh`. Neither duplicates the other, and `bootstrap.sh export` refreshes both from the running machine.

# Installation

On a new Chimera machine:

```sh
git clone --recurse-submodules git@github.com:akai-hana/eudaimonia.git
cd eudaimonia
sudo ./bootstrap.sh apply        # packages, users, stow, services, ZFS, initramfs
sudo ./bootstrap.sh apply --full # also build the kernel and set the boot cmdline
./bootstrap.sh doctor            # compare the live system with the repo
```

`bootstrap.sh export` captures the current machine back into the repo, and
`bootstrap.sh doctor` reports drift. See [`system/README.md`](system/README.md)
for what is and is not transferred.
