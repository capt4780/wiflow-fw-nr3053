#!/bin/sh
# Test helper (3.6): the old portal-client calls on the new stateless model. There is no session any more:
# a guest is the pair (address, hardware address) and the token of the page is made from the hardware address.
. /usr/lib/wiflow/common.sh
pairs(){ /usr/sbin/nft list set $CAPTIVE_TABLE authed 2>/dev/null | grep -oEi '10\.10\.10\.[0-9]+ \. ([0-9a-f]{2}:){5}[0-9a-f]{2}' | sed 's/ \. / /'; }
case "${1:-}" in
 ensure) guest_identity "$2";;
 is-authorized) pairs | while read -r ip mac; do [ "$(guest_sid_for_mac "$(printf '%s' "$mac" | tr a-f A-F)")" = "$2" ] && echo y; done | grep -q y;;
 revoke-session) pairs | while read -r ip mac; do [ "$(guest_sid_for_mac "$(printf '%s' "$mac" | tr a-f A-F)")" = "$2" ] && portal_nft_del "$ip" "$mac"; done; exit 0;;
 *) exit 2;;
esac
