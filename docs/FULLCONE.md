# FullCone NAT and masquerade destination exclusions

## Scope

The firewall4 source used by this repository is pinned in
\`package/network/config/firewall4/Makefile\`. The patch
\`patches/950-fullcone-masq-dest.patch\` is written against that exact source
revision and adds per-zone IPv4/IPv6 FullCone integration.

The patch is deliberately limited to firewall4 user space. It uses the
existing \`kmod-nft-fullcone\` expression package; it does not replace or
modify the kernel module.

### Patch ordering: replacement, not stacking

The pinned ImmortalWrt 24.10.7 source also contains the generic upstream
patch `001-firewall4-add-support-for-fullcone-nat.patch`. This repository's
`950-fullcone-masq-dest.patch` is a **replacement** for that generic patch,
not a patch to apply after it. Both modify the same firewall4 files, so
applying both causes hunk failures in `root/etc/config/firewall` and
`root/usr/share/ucode/fw4.uc`.

`scripts/build-cr6609.sh` removes the upstream `001` patch from the isolated
build tree, installs `950`, and checks that `950` is the only FullCone patch
left in the package patch directory before the firewall4 prepare/compile
steps. Keep this replacement rule when building manually as well.

## What is fixed

Ordinary firewall4 masquerading builds rules from the zone's normalized
\`masq_src\` and \`masq_dest\` subnet groups. The groups contain positive
matches, \`!\` exclusions, and masked-address conditions.

FullCone SNAT now iterates the same IPv4/IPv6 source and destination groups
and uses a shared \`zone-masq-match.uc\` template also used by the ordinary
\`zone-masq.uc\` template. This keeps the two NAT actions aligned when
\`masq_dest\` contains exclusions or a mixture of positive and negative
entries. It also prevents the normal masquerade statement and FullCone
statement from being emitted together for the same address family.

The FullCone rule in the per-zone \`dstnat\` chain is the reverse-mapping
side of the conntrack mapping. It intentionally does **not** reuse the
outbound \`masq_src\`/\`masq_dest\` conditions: those conditions describe the
original outbound packet and should be applied to the FullCone SNAT decision,
not to the reply-direction lookup.

FullCone is guarded by the global \`defaults.fullcone\` option and an
\`nft -c\` capability probe. The per-zone options remain opt-in:
\`fullcone4\` and \`fullcone6\`.

## Example UCI configuration

Enable FullCone support globally, then enable it only on the desired zone.
The example excludes private IPv4 destinations from WAN FullCone masquerading:

\`\`\`uci
config defaults
        option fullcone '1'

config zone
        option name 'wan'
        list network 'wan'
        option masq '1'
        option fullcone4 '1'
        list masq_dest '!192.168.0.0/16'
\`\`\`

For a zone that should only FullCone-NAT selected destinations, use the
positive \`masq_dest\` entries and add \`!\` entries for exclusions. The same
source/destination restrictions are applied to FullCone SNAT and ordinary
masquerading.

After changing the configuration:

\`\`\`sh
uci commit firewall
/etc/init.d/firewall restart
fw4 print
\`\`\`

The generated FullCone SNAT rule should contain the expected \`ip daddr\`,
\`ip daddr !=\`, or \`ip daddr & mask\` terms corresponding to
\`masq_dest\`. IPv6 uses the analogous \`ip6 daddr\` expressions.

## Build and verification

The firewall4 package release is incremented to force a rebuild with the new
patch. The source revision itself remains unchanged.

On a matching ImmortalWrt build tree, check patch application and package
compilation with:

\`\`\`sh
make package/network/config/firewall4/prepare V=s
make package/network/config/firewall4/compile V=s
\`\`\`

Then inspect generated rules with a test configuration containing:
- a positive destination prefix;
- one or more \`!destination\` exclusions;
- a masked source or destination entry;
- IPv4 and IPv6 FullCone zones.

A full firmware compile and runtime nftables test are still required before
treating the patch as hardware-verified. The upstream nftables FullCone
module documentation describes FullCone mapping for UDP; other protocols
fall back to MASQUERADE behavior.
