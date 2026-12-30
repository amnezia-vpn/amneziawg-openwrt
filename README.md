# AmneziaWG for OpenWrt

The package sources have moved to the repositories below.

- [`kmod-amneziawg`](https://github.com/amnezia-vpn/amnezia-openwrt-packages/tree/master/kernel/kmod-amneziawg)
- [`amneziawg-tools`](https://github.com/amnezia-vpn/amnezia-openwrt-packages/tree/master/net/amneziawg-tools)
- [`luci-proto-amneziawg`](https://github.com/amnezia-vpn/amnezia-openwrt-luci/tree/master/protocols/luci-proto-amneziawg)

## Build from source

To build the packages locally on a Linux x86_64 host, run `scripts/build-packages.sh --target TARGET/SUBTARGET` with your OpenWrt target and subtarget. Run `scripts/build-packages.sh --help` for all options.

Local builds use the official SDK archive by default and do not require Docker; CI uses official SDK containers.

The working directory is kept after the build.

## Build release artifacts

In GitHub Actions, run **Build OpenWrt release artifacts** and enter a stable OpenWrt release (`25.12.0` or later, for example `25.12.6`). Leave **target** blank to build every official target for that release, or enter one or more exact `TARGET/SUBTARGET` values separated by commas (for example `x86/64, malta/be64`) to build only those targets. The manual workflow becomes available once its file is on the default branch.

Each successful job uploads four APKs and a manifest. The manifest records the official SDK image digest, fork commits, package versions, the kernel ABI checked against the official package index, and APK checksums. A run with failed jobs is incomplete, even if other jobs uploaded artifacts. The workflow does not sign or publish packages.
