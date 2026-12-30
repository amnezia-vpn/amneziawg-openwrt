# AmneziaWG for OpenWrt

The package sources have moved to the repositories below.

- [`kmod-amneziawg`](https://github.com/amnezia-vpn/amnezia-openwrt-packages/tree/master/kernel/kmod-amneziawg)
- [`amneziawg-tools`](https://github.com/amnezia-vpn/amnezia-openwrt-packages/tree/master/net/amneziawg-tools)
- [`luci-proto-amneziawg`](https://github.com/amnezia-vpn/amnezia-openwrt-luci/tree/master/protocols/luci-proto-amneziawg)

## Build from source

To build the packages locally on a Linux x86_64 host, run `scripts/build-packages.sh --target TARGET/SUBTARGET` with your OpenWrt target and subtarget. Run `scripts/build-packages.sh --help` for all options.

Local builds use the official SDK archive by default and do not require Docker; CI uses official SDK containers.

The working directory is kept after the build.
