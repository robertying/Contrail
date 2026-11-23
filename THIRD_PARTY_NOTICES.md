# Third-party notices

Contrail's own code is under the [MIT License](LICENSE). Release builds also include the programs and data below, unmodified, each under its own license. The versions are the ones pinned in [`deps/fetch.sh`](deps/fetch.sh).

## Programs

| Component | License | Source |
|---|---|---|
| shadowsocks-rust (`sslocal`) | MIT | <https://github.com/shadowsocks/shadowsocks-rust> |
| v2ray-plugin | MIT | <https://github.com/shadowsocks/v2ray-plugin> |
| Xray | Mozilla Public License 2.0 | <https://github.com/XTLS/Xray-core> |

Xray's source code, including that of the bundled version, is available from its repository under the MPL 2.0.

## Data

| Data | License | Source |
|---|---|---|
| `geoip.dat`, `geosite.dat` | GPL-3.0 | <https://github.com/Loyalsoldier/v2ray-rules-dat> |
| sslocal rule lists (`.acl`) | MIT | <https://github.com/robertying/shadowsocks-acl> |

The rule lists are built from these sources, under their own terms:

- [china_ip_list](https://github.com/17mon/china_ip_list)
- [china-operator-ip](https://github.com/gaoyifan/china-operator-ip) (MIT)
- [dnsmasq-china-list](https://github.com/felixonmars/dnsmasq-china-list)
- [GFW List](https://github.com/gfwlist/gfwlist) (LGPL-2.1)
