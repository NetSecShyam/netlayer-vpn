# legacy-fixes/ — historical patches

These scripts were one-off fixes applied during the pilot. Their changes
are already baked into the current `server/` and `client/` scripts.
They're kept here for reference (and in case you ever upgrade an old
deployment that's missing one of them).

**You should not need to run any of these for a fresh install.**

| Script | What it fixed |
|---|---|
| `client-config-fix.sh` | Removed conflicting `ping` + `keepalive` directives that prevented the Linux OpenVPN client unit from starting |
| `fix-windows-idle-and-auth.sh` | Set `reneg-sec 0`, `keepalive 10 86400`, `tls-timeout 30`, `explicit-exit-notify 3` to stop Windows clients dropping every 10–15 min when idle. Also added Nginx Basic Auth |
| `vpn-fix.sh` | Removed `compress lz4-v2` which was capping throughput at ~20 Mbps on fast connections (CPU bound on compression) |
| `vpn-static-fix.sh` | Fixed the `ifconfig-push` format in CCD files and added `topology subnet` so static-IP clients could reach each other |
| `windows-disconnect-fix.sh` | Earlier attempt at the Windows idle-disconnect problem; superseded by `fix-windows-idle-and-auth.sh` |

If you're maintaining an older deployment and want to bring it up to
current behaviour without a full reinstall, run these in the order
listed.
