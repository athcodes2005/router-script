# Policy-routing rules and mark bits

IPv4 policy routing is shared with GL.iNet's firmware. Our four rules run
after GL.iNet's rule 1 and before its rule 1099 (or 800 on older firmware),
and our marks use bits 16–21. Check both tables before adding a rule or a mark.

## Rule order

The lowest priority number is evaluated first.

| Priority | Owner | Rule | Purpose |
|---|---|---|---|
| 0 | kernel | `lookup local` | Local addresses |
| 1 | GL.iNet | `iif lo lookup 16800` | Router-originated traffic (table 16800 is empty/absent on 4.11.0) |
| 690 | ours | `oif tun0 lookup main` | Opt-in (`GOOGLE_WAN_POLICY=1`): sockets bound to `tun0` keep testing WARP |
| 700 | ours | `fwmark 0x40000/0xf0000 lookup 101` | Game sessions (port 9339) use the WAN |
| 710 | ours | `fwmark 0x100000/0x100000 lookup 102` | Opt-in (`GOOGLE_WAN_POLICY=1`): Google IPv4 uses the WAN |
| 720 | ours | `fwmark 0x200000/0x200000 lookup 103` | Direct-apps policy (`DIRECT_APPS_WAN_POLICY=1`): VPN-sensitive apps (e.g. Zepto) use the WAN |
| 800 | GL.iNet | `lookup 9910 suppress_prefixlength 0` | Pre-4.11.0 only (gone on 4.11.0) |
| 1099 | GL.iNet | `fwmark 0x80000/0xc0000 lookup main` | Active on 4.11.0 |
| 1101 | GL.iNet | `not fwmark 0x8000/0xc000 lookup 8000` | Active on 4.11.0 |
| 6000, 9000, 9910, 9920 | GL.iNet | `fwmark 0x8000/0xf000` / `br-lan` rules | Pre-4.11.0 only (gone on 4.11.0) |
| 32766, 32767 | kernel | `lookup main`, `lookup default` | Defaults |

Rule 690 and 710 come from `google_wan_policy.sh`; rule 700 from `tunnel.sh` and
`ensure_network.sh`; rule 720 from `direct_apps_policy.sh`. GL.iNet's rules were checked in the 2026-08-01 snapshot and
again on firmware 4.11.0 on 2026-10-25 (rules 800 and 6000–9920 were removed by
4.11.0, and table 16800 is empty). Firmware updates or GL.iNet's VPN-policy
settings may change them. IPv6 is not covered (our game, Google, and direct-app
policy routes are IPv4 only; LAN IPv6 to matched direct-app/Google sets is
rejected on `FORWARD` so clients fall back to IPv4).

## Mark bits

| Bits | Mask | Owner | Use |
|---|---|---|---|
| 12–15 | `0xf000`, `0xc000` | GL.iNet | Rules 1101, 6000, 9000, 9910 |
| 16–19 | `0xf0000` | ours | Game mark `0x40000` (bit 18), saved to and restored from the connmark with the same mask |
| 18–19 | `0xc0000` | GL.iNet | Rule 1099 matches `0x80000` (bit 19) |
| 20 | `0x100000` | ours | Google mark |
| 21 | `0x200000` | ours | Direct-apps mark (`direct_apps_policy.sh`, LAN `PREROUTING` only) |

**Overlap (audit F24).** The game mask covers GL.iNet's rule-1099 bits:
`--set-xmark 0x40000/0xf0000` clears bit 19, and a later GL.iNet rule setting
`0x80000/0xc0000` would clear bit 18, so rule 700 would miss and the session
would use WARP. No breakage is known, and whether GL.iNet ever sets bit 19 on
LAN traffic is unknown. Leave the mask unchanged without evidence.

## Adding a rule or a mark

- Use a bit that no table above uses (22 or higher), with a single-bit mask.
- Keep new priorities in 690–799, after GL.iNet's rule 1 and before 800.
- Add a rule only when `ip rule show` lacks it; never delete and re-add one
  every tick (audit F08).

Read-only checks: `ip rule show` and `iptables -t mangle -S | grep -i mark`.

## Sources

- `../../../google_wan_policy.sh`, `../../../direct_apps_policy.sh`, `../../../tunnel.sh`, `../../../ensure_network.sh`
- router diagnostic 2026-08-01 19:31 (policy-rule section; local-only, not in the repo, contains sensitive data)
- `../../raw/sources/audit/2026-10-20-full-review/REPORT.md` (F08, F24)
- [[google-wan]], [[../flows/traffic-routing]]
