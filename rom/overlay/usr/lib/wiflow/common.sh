#!/bin/sh
ROOT=/etc/wiflow
# v3.6: one small file per key (written whole, then renamed): no lock, no waiting, readers never see a half file.
STATE_DIR=/tmp/wiflow-state.d
EVENT_QUEUE=/tmp/wiflow-events.queue
HEARTBEAT_KICK=/tmp/wiflow-heartbeat-kick
PORTAL_RUNTIME=/www-wiflow-portal/runtime
PORTAL_REVISIONS=$PORTAL_RUNTIME/revisions
PORTAL_ACTIVE=$PORTAL_RUNTIME/active
# Production WordPress device API is package-owned, not user-configurable.
WIFLOW_REST_ROOT="${WIFLOW_REST:-https://wiflow.projifylab.com/wp-json}"
WIFLOW_PORTAL_API="$WIFLOW_REST_ROOT/portal"
WIFLOW_AGENT_VERSION="$( { tr -d ' \r\n' < /etc/wiflow_release; } 2>/dev/null)"; WIFLOW_AGENT_VERSION="${WIFLOW_AGENT_VERSION:-1.1.0}"
WIFLOW_MODEL_CODE='NR3053'; WIFLOW_MODEL_NAME='Wiflow Router'
WIFLOW_DATA_GENERATION='4'
[ -d "$ROOT" ] && [ -d "$PORTAL_REVISIONS" ] || {
    mkdir -p "$ROOT" "$PORTAL_REVISIONS" 2>/dev/null || true
    chmod 700 "$ROOT" 2>/dev/null || true
}
mkdir -p "$STATE_DIR" 2>/dev/null || true
redirect(){ printf 'Status: 302 Found\r\nLocation: %s\r\nCache-Control: no-store\r\n\r\n' "$1"; exit 0; }
read_body(){ n="${CONTENT_LENGTH:-0}"; case "$n" in ''|*[!0-9]*) n=0;; esac; [ "$n" -le 16384 ] || n=16384; BODY="$(dd bs=1 count="$n" 2>/dev/null)"; }
urldecode(){ /usr/sbin/uhttpd -d "$(printf '%s' "$1" | tr '+' ' ')" 2>/dev/null; }
param(){ key="$1"; data="${BODY:-${QUERY_STRING:-}}"; old="$IFS"; IFS='&'; for kv in $data; do k="${kv%%=*}"; v="${kv#*=}"; if [ "$k" = "$key" ]; then IFS="$old"; urldecode "$v"; return 0; fi; done; IFS="$old"; return 1; }
new_token(){ (dd if=/dev/urandom bs=32 count=1 2>/dev/null; date +%s; echo $$) | sha256sum | awk '{print $1}'; }
# v1.0.26: char by char (BusyBox awk and gawk treat backslashes in gsub
# replacements differently; the old gsub version left quotes unescaped on the router).
JSON_ESC_AWK='function esc(s,  o,i,c){o="";for(i=1;i<=length(s);i++){c=substr(s,i,1);if(c=="\\")o=o "\\\\";else if(c=="\"")o=o "\\\"";else if(c=="\r")o=o "\\r";else if(c=="\n")o=o "\\n";else if(c=="\t")o=o "\\t";else o=o c}return o}'
json_escape(){ printf '%s' "$1" | awk "$JSON_ESC_AWK"' BEGIN{ORS="";n=0} {if(n++)printf "\\n";printf "%s",esc($0)}'; }


state_set(){ _sk="$(printf '%s' "$1" | tr -cd 'A-Za-z0-9_.-')"; [ -n "$_sk" ] || return 1; _st="$STATE_DIR/.$_sk.$$"; printf '%s' "$2" > "$_st" 2>/dev/null && mv -f "$_st" "$STATE_DIR/$_sk" 2>/dev/null; }
state_get(){ _sk="$(printf '%s' "$1" | tr -cd 'A-Za-z0-9_.-')"; [ -n "$_sk" ] && [ -f "$STATE_DIR/$_sk" ] && cat "$STATE_DIR/$_sk" 2>/dev/null; return 0; }

device_id(){ cat /etc/wiflow/device-id 2>/dev/null | tr -d "\r\n"; }
device_token(){ uci -q get wiflow.core.device_token 2>/dev/null || true; }
wiflow_get(){
 out="$1"; url="$2"; did="$(device_id)"; tok="$(device_token)"; [ -n "$did" ] && [ -n "$tok" ] || return 2
 err="${out}.fetch-error"; rm -f "$err"; uclient-fetch -T 15 --header="X-Wiflow-Device-ID: $did" --header="X-Wiflow-Device-Token: $tok" -O "$out" "$url" 2>"$err"; rc=$?
 [ "$rc" -eq 0 ] && rm -f "$err"; return "$rc"
}
wiflow_post(){
 out="$1"; url="$2"; body="$3"; did="$(device_id)"; tok="$(device_token)"; [ -n "$did" ] && [ -n "$tok" ] || return 2
 err="${out}.fetch-error"; rm -f "$err"; uclient-fetch -T 15 --post-data="$body" --header='Content-Type: application/json' --header="X-Wiflow-Device-ID: $did" --header="X-Wiflow-Device-Token: $tok" -O "$out" "$url" 2>"$err"; rc=$?
 [ "$rc" -eq 0 ] && rm -f "$err"; return "$rc"
}

portal_storage_reset(){
    rm -rf "$PORTAL_REVISIONS" "$PORTAL_ACTIVE" "$PORTAL_RUNTIME"/.staging-* "$PORTAL_RUNTIME"/.active-* "$PORTAL_RUNTIME"/pending-* "$PORTAL_RUNTIME"/partial 2>/dev/null || true
    mkdir -p "$PORTAL_REVISIONS" 2>/dev/null || true
    uci set wiflow.core.portal_revision='0'
    uci set wiflow.core.portal_sync_status='idle'
    uci set wiflow.core.portal_sync_error=''
}

client_id_for_mac(){
    mac="$1"; salt="$(uci -q get wiflow.core.client_hash_salt 2>/dev/null || true)"
    [ -n "$salt" ] || salt="$(cat /etc/wiflow/device-id 2>/dev/null | tr -d '\r\n')"
    printf '%s|%s' "$salt" "$mac" | sha256sum | awk '{print substr($1,1,32)}'
}
valid_guest_ip(){ case "${1:-}" in 10.10.10.*) last="${1##*.}";; *) return 1;; esac; case "$last" in ''|*[!0-9]*) return 1;; esac; [ "$last" -ge 2 ] 2>/dev/null && [ "$last" -le 254 ] 2>/dev/null; }
guest_mac_for_ip(){
    ipx="$1"; valid_guest_ip "$ipx" || return 1
    mac="$(awk -v ip="$ipx" '$3==ip{print toupper($2);exit}' /tmp/dhcp.leases 2>/dev/null || true)"
    [ -n "$mac" ] || mac="$(ip neigh show "$ipx" dev br-wiflow 2>/dev/null | awk '/lladdr/{print toupper($5);exit}')"
    printf '%s' "$mac" | grep -Eq '^([0-9A-F]{2}:){5}[0-9A-F]{2}$' || return 1
    printf '%s' "$mac"
}
# v1.0.12: own table, untouched by fw4 reloads (see portal-firewall).
CAPTIVE_TABLE='inet wiflow_captive'
portal_nft_ready(){ /usr/sbin/nft list set $CAPTIVE_TABLE authed >/dev/null 2>&1; }
portal_nft_del(){ ipx="$1"; mac="$2"; printf 'delete element %s authed { %s . %s }\n' "$CAPTIVE_TABLE" "$ipx" "$mac" | /usr/sbin/nft -f - >/dev/null 2>&1 || true; }
# v3.6: the guest's access time is the DHCP lease: 30 minutes, renewed by every packet the guest sends (the "update"
# rule in portal-firewall) and ended by the firewall itself when the guest has been silent for that long.
GUEST_LEASE_SECS=1800
guest_idle_secs(){ printf '%s' "$GUEST_LEASE_SECS"; }
portal_nft_pair_authorized(){ ipx="$1"; mac="$2"; /usr/sbin/nft list set $CAPTIVE_TABLE authed 2>/dev/null | grep -Fiq "$ipx . $mac"; }
# Idempotent: an element that is already present is left untouched.
portal_nft_add(){
    ipx="$1"; mac="$2"; valid_guest_ip "$ipx" || return 1; portal_nft_ready || return 1
    portal_nft_pair_authorized "$ipx" "$mac" && return 0
    printf 'add element %s authed { %s . %s timeout %ss }\n' "$CAPTIVE_TABLE" "$ipx" "$mac" "$GUEST_LEASE_SECS" | /usr/sbin/nft -f - >/dev/null 2>&1 || return 1
    portal_nft_pair_authorized "$ipx" "$mac"
}
# Guests who are online now (entries in the firewall set): the only source of the online number.
guest_online_count(){ /usr/sbin/nft list set $CAPTIVE_TABLE authed 2>/dev/null | grep -oEi '10\.10\.10\.[0-9]+ \. ([0-9a-f]{2}:){5}[0-9a-f]{2}' | wc -l | tr -d ' '; }

# ---------------------------------------------------------------------------
# v3.6: no session files. A guest is identified by the phone address and its hardware address; the portal page carries a
# token made from the hardware address and a secret that lives until the router restarts, so nothing is stored per guest.
# ---------------------------------------------------------------------------
GUEST_SECRET=/tmp/wiflow-secret
guest_secret(){
    [ -s "$GUEST_SECRET" ] || { _gs="$GUEST_SECRET.$$"; new_token > "$_gs" 2>/dev/null && mv -n "$_gs" "$GUEST_SECRET" 2>/dev/null; rm -f "$_gs"; chmod 600 "$GUEST_SECRET" 2>/dev/null || true; }
    cat "$GUEST_SECRET" 2>/dev/null
}
guest_sid_for_mac(){ printf '%s|%s' "$(guest_secret)" "$1" | sha256sum | awk '{print substr($1,1,24)}'; }
# Prints "cid|sid" for the guest at $1 (address); fails when the address has no known hardware address.
guest_identity(){
    _gm="$(guest_mac_for_ip "$1" 2>/dev/null)" || return 1
    printf '%s|%s' "$(client_id_for_mac "$_gm")" "$(guest_sid_for_mac "$_gm")"
}
# Events (v3.6: one kind, "authorized") and guest forms are lines appended to a file in one write; the agent takes the
# whole file by renaming it, so writers and the reader never need a lock. At most one consumer reads the taken file.
_q_enqueue(){ printf '%s\n' "$2" >> "$1" 2>/dev/null; chmod 600 "$1" 2>/dev/null || true; }
_q_prepare(){ # queue out limit -> number of lines
    _qf="$1"; _qs="$1.sending"
    [ -s "$_qs" ] || { [ -s "$_qf" ] && mv -f "$_qf" "$_qs" 2>/dev/null; }
    _qn="$(wc -l < "$_qs" 2>/dev/null | tr -d ' ')"; case "$_qn" in ''|*[!0-9]*) _qn=0;; esac
    if [ "$_qn" -gt 5000 ]; then tail -n 4000 "$_qs" > "$_qs.t" 2>/dev/null && mv -f "$_qs.t" "$_qs"; fi
    : > "$2"; [ -s "$_qs" ] && head -n "$3" "$_qs" > "$2" 2>/dev/null
    wc -l < "$2" | tr -d ' '
}
_q_ack(){ # queue count
    case "$2" in ''|*[!0-9]*) return 1;; esac; [ "$2" -gt 0 ] || return 0
    _qs="$1.sending"; [ -f "$_qs" ] || return 0
    tail -n +"$(( $2 + 1 ))" "$_qs" > "$_qs.t" 2>/dev/null && mv -f "$_qs.t" "$_qs"; [ -s "$_qs" ] || rm -f "$_qs"
}
event_enqueue(){ eid="$(new_token | cut -c1-24)"; _q_enqueue "$EVENT_QUEUE" "$eid|$2|$3|$1|${4:-$(date +%s)}"; }
event_prepare_batch(){ _q_prepare "$EVENT_QUEUE" "$1" "${2:-20}"; }
event_ack_batch(){ _q_ack "$EVENT_QUEUE" "$1"; }
# Information a guest typed to receive the extra offer: one JSON object per line, in RAM until WordPress has taken it.
GUEST_QUEUE=/tmp/wiflow-guests.queue
guest_enqueue(){ _q_enqueue "$GUEST_QUEUE" "$1"; }
guest_prepare_batch(){ _q_prepare "$GUEST_QUEUE" "$1" "${2:-20}"; }
guest_ack_batch(){ _q_ack "$GUEST_QUEUE" "$1"; }

website_url_valid(){ case "$1" in http://*|https://*) return 0;; *) return 1;; esac; }
website_host_from_url(){ printf '%s' "$1" | sed -n 's#^https\{0,1\}://\([^/:?]*\).*#\1#p'; }
portal_active_config(){ [ -f "$PORTAL_ACTIVE/portal.json" ] && printf '%s' "$PORTAL_ACTIVE/portal.json"; }

uptime_s(){ u="$(cut -d. -f1 /proc/uptime 2>/dev/null)"; case "$u" in ''|*[!0-9]*) u=0;; esac; printf '%s' "$u"; }

# Guests that are online while the captive rules come back (plan ended, content arrived): they keep the Internet and
# nothing is recorded for them. After a restart of the router the lease file is empty, so everybody starts from the portal.
guest_carry_over(){
    [ -s /tmp/dhcp.leases ] || return 0
    _co_now="$(date +%s)"; _co_n=0; _co_s="/tmp/wiflow-carry.$$"; : > "$_co_s"
    while read -r _ex _mac _ip _rest; do
        valid_guest_ip "$_ip" || continue
        case "$_ex" in ''|*[!0-9]*) continue;; esac
        [ "$_ex" = 0 ] || [ "$_ex" -gt "$_co_now" ] || continue
        _mac="$(printf '%s' "$_mac" | tr 'a-f' 'A-F')"
        printf 'add element %s authed { %s . %s timeout %ss }\n' "$CAPTIVE_TABLE" "$_ip" "$_mac" "$GUEST_LEASE_SECS" >> "$_co_s"
        _co_n=$((_co_n+1))
    done < /tmp/dhcp.leases
    [ -s "$_co_s" ] && /usr/sbin/nft -f "$_co_s" >/dev/null 2>&1
    rm -f "$_co_s"
    [ "$_co_n" = 0 ] || wlog portal "Cổng chào bật lại: giữ mạng cho $_co_n khách đang dùng"
    return 0
}

# Keep only the revision the active link points to, plus nothing half-written.
# Covers a power cut between the active-link swap and the old-revision cleanup.
portal_storage_gc(){
    rm -rf "$PORTAL_RUNTIME"/.staging-* "$PORTAL_RUNTIME"/.active-* 2>/dev/null || true
    target="$(readlink "$PORTAL_ACTIVE" 2>/dev/null || true)"
    case "$target" in revisions/rev-[0-9]*) :;; *) return 0;; esac
    [ -f "$PORTAL_RUNTIME/$target/portal.json" ] || return 0
    for d in "$PORTAL_REVISIONS"/rev-*; do
        [ -e "$d" ] || continue
        [ "$d" = "$PORTAL_RUNTIME/$target" ] || rm -rf "$d"
    done
}
# v1.0.7: one media set may use MEDIA_CEILING_PCT of the real usable space:
# free space plus the media Wiflow already holds (active + pending). When an
# update does not fit next to the old set, portal-sync frees the old files
# first (see portal-sync). The budget is reported to WordPress, which enforces
# it at upload time; portal-sync enforces it again before downloading.
MEDIA_CEILING_PCT=80
storage_total_bytes(){ kb="$(df -k "$PORTAL_RUNTIME" 2>/dev/null | awk 'END{print $(NF-4)}')"; case "$kb" in ''|*[!0-9]*) kb=0;; esac; printf '%s' $((kb * 1024)); }
storage_free_bytes(){ kb="$(df -k "$PORTAL_RUNTIME" 2>/dev/null | awk 'END{print $(NF-2)}')"; case "$kb" in ''|*[!0-9]*) kb=0;; esac; printf '%s' $((kb * 1024)); }
media_held_bytes(){ kb="$( { du -sk "$PORTAL_ACTIVE/media/" "$PORTAL_RUNTIME"/pending-*/media 2>/dev/null || true; } | awk '{s+=$1} END{print s+0}')"; case "$kb" in ''|*[!0-9]*) kb=0;; esac; printf '%s' $((kb * 1024)); }
storage_usable_bytes(){ printf '%s' $(( $(storage_free_bytes) + $(media_held_bytes) )); }
media_budget_bytes(){ u="$(storage_usable_bytes)"; printf '%s' $((u / 100 * MEDIA_CEILING_PCT)); }
# ---------------------------------------------------------------------------
# Router Internet status: ONE checker (net_check_now, run by portal-session-loop) writes it, everybody else reads it
# (portal pages, guest sign-in, the agent that reports to WordPress and runs the recovery). One small file replaced
# in one step (write tmp + rename): readers never see a partial file and writers never wait for a lock.
# Format: "<1|0> <uptime seconds> <latency ms>" (latency 0 when unknown, -1 when offline). The time is the router's
# uptime, so a clock change (the time is set from WordPress after a start) never makes the status look old or new.
# ---------------------------------------------------------------------------
NET_STATUS=/tmp/wiflow-net-status
net_status_write(){ read -r _un _ < /proc/uptime 2>/dev/null || _un=0; _nt="$NET_STATUS.$$"; printf '%s %s %s\n' "$1" "${_un%%.*}" "${2:--1}" > "$_nt" 2>/dev/null && mv -f "$_nt" "$NET_STATUS" 2>/dev/null; }
# Sets NS_V (1, 0 or ?), NS_AGE (seconds since the check) and NS_MS (latency); starts no program.
net_status_load(){
    NS_V=''; NS_T=0; NS_MS=-1; read -r NS_V NS_T NS_MS 2>/dev/null < "$NET_STATUS" || true
    case "$NS_V" in 0|1) :;; *) NS_V='?';; esac; case "$NS_T" in ''|*[!0-9]*) NS_T=0;; esac; case "$NS_MS" in ''|*[!0-9]*) NS_MS=-1;; esac
    read -r _un _ < /proc/uptime 2>/dev/null || _un=0; NS_AGE=$(( ${_un%%.*} - NS_T ))
    [ "$NS_T" -gt 0 ] && [ "$NS_AGE" -ge 0 ] || NS_AGE=999999
}
# Prints "<value> <age_seconds> <latency_ms>"; value is "?" when unknown.
net_status_read(){ net_status_load; printf '%s %s %s' "$NS_V" "$NS_AGE" "$NS_MS"; }
# One real Internet check, about 3 s at most. Three independent tests run side by side and any one answering means
# "online": HTTPS to the connectivity-check server (also the latency), a TCP connect to 1.1.1.1:443 (needs no valid
# clock) and a plain HTTP request (needs no TLS). A weak source WiFi loses a check now and then, so the first failed
# round does not flip the status to offline; the second one in a row does. A lost default route is offline at once.
NET_FAILS=/tmp/wiflow-net-fails
net_check_now(){
    _nd="/tmp/wiflow-netchk.$$"; rm -rf "$_nd"; mkdir -p "$_nd" 2>/dev/null || return 1
    if net_link_up; then
        ( _o="$(curl -s -o /dev/null -m 3 --connect-timeout 3 -w '%{http_code} %{time_total}' 'https://connectivitycheck.gstatic.com/generate_204' 2>/dev/null)"; [ "${_o%% *}" = 204 ] && printf '%s\n' "$_o" > "$_nd/a" ) &
        ( _tc="$(curl -sk -m 3 --connect-timeout 3 -o /dev/null -w '%{time_connect}' 'https://1.1.1.1/' 2>/dev/null)"; awk -v t="${_tc:-0}" 'BEGIN{exit !(t+0>0)}' && printf '%s\n' "$_tc" > "$_nd/b" ) &
        ( [ "$(curl -s -m 3 --connect-timeout 3 'http://detectportal.firefox.com/success.txt' 2>/dev/null | tr -d '\r\n')" = success ] && : > "$_nd/c" ) &
        wait
    fi
    if [ -e "$_nd/a" ] || [ -e "$_nd/b" ] || [ -e "$_nd/c" ]; then
        _ms="$( { awk 'NF>=2{print $2}' "$_nd/a" 2>/dev/null; cat "$_nd/b" 2>/dev/null; } | awk '$1+0>0{printf "%d", $1*1000+0.5; exit}')"
        rm -rf "$_nd"; rm -f "$NET_FAILS"; net_status_write 1 "${_ms:-0}"; return 0
    fi
    rm -rf "$_nd"
    _nf="$(cat "$NET_FAILS" 2>/dev/null)"; case "$_nf" in ''|*[!0-9]*) _nf=0;; esac; _nf=$((_nf+1)); printf '%s\n' "$_nf" > "$NET_FAILS" 2>/dev/null
    if [ "$_nf" -ge 2 ] || ! net_link_up; then net_status_write 0 -1; fi
    return 1
}
# Something disruptive just ran (WiFi reload, network or firewall restart; not the recovery's own steps, they have their own timers): the self-recovery waits
# a while before it adds another one. The time is kept as uptime seconds, so a clock change cannot confuse it.
DISRUPT_MARK=/tmp/wiflow-disrupt
disrupt_mark(){ printf '%s\n' "$(uptime_s)" > "$DISRUPT_MARK" 2>/dev/null || true; }
# v3.1: run a command for at most $1 seconds (no dependency on a timeout applet); 124 when it was stopped.
run_limited(){
    _rs="$1"; shift; "$@" & _rp=$!; _ri=0
    while kill -0 "$_rp" 2>/dev/null; do
        _ri=$((_ri+1)); [ "$_ri" -le $((_rs*5)) ] || { kill "$_rp" 2>/dev/null; wait "$_rp" 2>/dev/null; return 124; }
        sleep 0.2 2>/dev/null || sleep 1
    done
    wait "$_rp"
}
# v3.1: a guest is only let in (and remembered) when the way out really works:
# the router's Internet, DNS through the router, and private DNS (DoT, port 853).
# The checks run together, about 4 s at most. v3.4: any one of four public DoT servers answering is enough; when none
# answers twice in a row while Internet and DNS are fine, the network blocks port 853 and the DoT check is skipped for
# 30 minutes (the log says so). wiflow.core.grant_dot=0 never requires DoT.
grant_verify(){
    _gd="/tmp/wiflow-grant.$$"; rm -rf "$_gd"; mkdir -p "$_gd" 2>/dev/null || return 0
    set -- $(net_status_read)
    if [ "$1" = 1 ] && [ "$2" -lt 10 ]; then : > "$_gd/net"
    else ( net_check_now >/dev/null 2>&1 && : > "$_gd/net" ) & fi
    ( run_limited 3 nslookup connectivitycheck.gstatic.com 127.0.0.1 >/dev/null 2>&1 && : > "$_gd/dns" ) &
    for _dt in 1.1.1.1 8.8.8.8 9.9.9.9 8.8.4.4; do
        ( _tc="$(curl -sk -m 4 --connect-timeout 3 -o /dev/null -w '%{time_connect}' "https://$_dt:853/" 2>/dev/null)"
          awk -v t="${_tc:-0}" 'BEGIN{exit !(t+0>0)}' && : > "$_gd/dot.$_dt" ) &
    done
    wait
    _gn=0; _gs=0; _gt=0
    [ -e "$_gd/net" ] && _gn=1; [ -e "$_gd/dns" ] && _gs=1; ls "$_gd"/dot.* >/dev/null 2>&1 && _gt=1
    rm -rf "$_gd"
    _gq=1; [ "$(uci -q get wiflow.core.grant_dot 2>/dev/null)" = 0 ] && _gq=0
    _gk="$(num_or0 "$(state_get dot_skip_until)")"; [ "$_gk" -gt 0 ] && [ "$(uptime_s)" -lt "$_gk" ] && _gq=0
    if [ "$_gt" = 1 ]; then state_set dot_fails 0
    elif [ "$_gn" = 1 ] && [ "$_gs" = 1 ] && [ "$_gq" = 1 ]; then
        _gf=$(( $(num_or0 "$(state_get dot_fails)") + 1 )); state_set dot_fails "$_gf"
        [ "$_gf" -lt 2 ] || { state_set dot_skip_until $(( $(uptime_s) + 1800 )); state_set dot_fails 0; wlog portal 'DNS riêng tư (cổng 853) không đi được: tạm không yêu cầu trong 30 phút'; }
    fi
    state_set grant_last "$(date +%s) net=$_gn dns=$_gs dot=$_gt" 2>/dev/null || true
    [ "$_gn" = 1 ] && [ "$_gs" = 1 ] && { [ "$_gt" = 1 ] || [ "$_gq" = 0 ]; } && return 0
    wlog portal "Không cấp mạng cho khách: Internet=$_gn DNS=$_gs DNS riêng tư=$_gt"
    return 1
}
# v3.1: the router lost its Internet for good: every guest must sign in again.
guest_revoke_all(){
    /usr/sbin/nft flush set $CAPTIVE_TABLE authed >/dev/null 2>&1 || true
    wlog portal "Mất Internet quá lâu: khách phải đăng nhập lại portal"
}
# v3.1: called every 5 s with the background check: Internet gone for 5 minutes -> guests sign in again.
NET_DOWN_SINCE=/tmp/wiflow-net-down-since
net_down_tick(){
    net_status_load
    if [ "$NS_V" = 0 ]; then
        read -r _dn _ < /proc/uptime 2>/dev/null || _dn=0; _dn="${_dn%%.*}"
        [ -f "$NET_DOWN_SINCE" ] || printf '%s\n' "$_dn" > "$NET_DOWN_SINCE"
        read -r _ds _dr < "$NET_DOWN_SINCE" 2>/dev/null || return 0
        case "$_ds" in ''|*[!0-9]*) return 0;; esac
        if [ $(( _dn - _ds )) -ge "${NET_DOWN_REVOKE:-300}" ] && [ "${_dr:-}" != done ]; then
            portal_nft_ready && guest_revoke_all
            printf '%s done\n' "$_ds" > "$NET_DOWN_SINCE"
        fi
    elif [ "$NS_V" = 1 ]; then [ -f "$NET_DOWN_SINCE" ] && rm -f "$NET_DOWN_SINCE"; fi
    return 0
}
ms_now(){ awk '{printf "%d", $1*1000}' /proc/uptime 2>/dev/null; }
# Last timing lines for /cgi-bin/diag (own files, no lock).
timing_write(){ _tt="/tmp/wiflow-timing-$1.$$"; printf '%s\n' "$2" > "$_tt" 2>/dev/null && mv -f "$_tt" "/tmp/wiflow-timing-$1" 2>/dev/null; }
# Refresh the status when older than $1 seconds (or unknown). A second caller within 6 s keeps the current value
# (never waits); a stale marker (a check that died) is simply overwritten.
net_refresh_if_stale(){
    _nm="$1"; net_status_load
    [ "$NS_V" != '?' ] && [ "$NS_AGE" -lt "$_nm" ] && return 0
    _nl=/tmp/wiflow-netcheck.busy; _nu="$(uptime_s)"; _nb="$(cat "$_nl" 2>/dev/null)"; case "$_nb" in ''|*[!0-9]*) _nb=0;; esac
    [ "$_nb" -gt 0 ] && [ "$_nu" -ge "$_nb" ] && [ $(( _nu - _nb )) -lt 6 ] && return 0
    printf '%s\n' "$_nu" > "$_nl" 2>/dev/null
    net_check_now >/dev/null 2>&1; _nr=$?; rm -f "$_nl"; return $_nr
}
# One pass of the background check (portal-session-loop, every 5 s).
net_maintain(){
    net_status_load
    if net_link_up; then
        if [ "$NS_V" = 1 ]; then net_refresh_if_stale "${WIFLOW_NET_ON:-30}"; else net_refresh_if_stale 5; fi
    else
        [ "$NS_V" = 0 ] && [ "$NS_AGE" -lt 30 ] || net_status_write 0 -1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# RAM log and self-repair watchdog. Everything here lives in RAM (/tmp): no flash wear.
# ---------------------------------------------------------------------------
WLOG=/tmp/wiflow-log
# One line per event: epoch|area|message; kept to about 250 lines.
wlog(){
    _wm="$(printf '%s' "$2" | tr '|\n' '/ ')"
    printf '%s|%s|%s\n' "$(date +%s)" "$1" "$_wm" >> "$WLOG" 2>/dev/null || return 0
    _ws="$(wc -c < "$WLOG" 2>/dev/null | tr -d ' ')"; case "$_ws" in ''|*[!0-9]*) _ws=0;; esac
    if [ "$_ws" -gt 48000 ]; then tail -n 250 "$WLOG" > "$WLOG.t.$$" 2>/dev/null && mv -f "$WLOG.t.$$" "$WLOG"; fi
    logger -t "wiflow-$1" "$_wm" 2>/dev/null || true
    return 0
}
tcp_listening(){ addr="$1"; port="$2"; [ -r /proc/net/tcp ] || return 1; awk -v target="${addr}:${port}" '$2 == target && $4 == "0A" {ok=1} END{exit(ok?0:1)}' /proc/net/tcp; }
cfg_num(){ _cv="$(uci -q get "wiflow.core.$1" 2>/dev/null || true)"; case "$_cv" in ''|*[!0-9]*) _cv="$2";; esac; [ "${#_cv}" -le 7 ] || _cv="$2"; printf '%s' "$_cv"; }
num_or0(){ case "$1" in ''|*[!0-9]*) printf 0;; *) printf '%s' "$1";; esac; }
mem_kb(){ awk -v k="$1:" '$1==k{print $2;exit}' /proc/meminfo 2>/dev/null; }
# --- Memory report (diagnostics only: the log and the support report; nothing here changes how the router runs) ---
# Sets MEM_T and MEM_A (kB, total and available); starts no program.
mem_load(){ MEM_T=0; MEM_A=0; while read -r _mk _mv _; do case "$_mk" in MemTotal:) MEM_T="$_mv";; MemAvailable:) MEM_A="$_mv";; esac; done < /proc/meminfo; }
# One line: RAM left, /tmp (RAM disk), connection table, load.
mem_line(){
    mem_load; _tu="$(df -k /tmp 2>/dev/null | awk 'END{print int($3/1024)}')"
    _cc="$(num_or0 "$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)")"; _cm="$(num_or0 "$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)")"
    read -r _ld _ < /proc/loadavg 2>/dev/null || _ld=0
    printf 'RAM: còn %s MB / %s MB · /tmp %s MB · kết nối %s/%s · tải %s' "$((MEM_A / 1024))" "$((MEM_T / 1024))" "${_tu:-0}" "$_cc" "$_cm" "$_ld"
}
# The biggest programs by resident memory (kB name), one pass over /proc.
mem_top(){
    awk 'FNR==1{if(n!="" && r>0)print r, n; n=""; r=0} /^Name:/{n=$2} /^VmRSS:/{r=$2} END{if(n!="" && r>0)print r, n}' /proc/[0-9]*/status 2>/dev/null | sort -rn | head -n "${1:-6}"
}

# --- Portal content counters (per banner/video: views, clicks; no guest data) --
ADSTATS=/tmp/wiflow-adstats
adstats_add(){ # $1 = v|c, $2 = content item id
    case "$1" in v|c) :;; *) return 1;; esac
    printf '%s' "$2" | grep -Eq '^[A-Za-z0-9_.-]{1,48}$' || return 1
    _as="$(wc -c < "$ADSTATS" 2>/dev/null | tr -d ' ')"; [ "$(num_or0 "$_as")" -lt 200000 ] || return 0
    printf '%s|%s\n' "$1" "$2" >> "$ADSTATS"
}
adstats_take(){
    [ -f "$ADSTATS.sending" ] || { [ -s "$ADSTATS" ] && mv -f "$ADSTATS" "$ADSTATS.sending"; }
    [ -s "$ADSTATS.sending" ] || { printf '[]'; return 0; }
    awk -F'|' '{k[$2]=1; if($1=="v")v[$2]++; else c[$2]++} END{printf "[";n=0;for(i in k){if(n++)printf ",";printf "{\"item\":\"%s\",\"views\":%d,\"clicks\":%d}",i,v[i],c[i]}printf "]"}' "$ADSTATS.sending"
}
adstats_ack(){ rm -f "$ADSTATS.sending"; }

# --- this firmware -------------------------------------------------------------
# WiFi and network are set in LuCI: "the uplink is up" simply means a default route.
secure_configs(){ [ -f /etc/config/wiflow ] && chmod 600 /etc/config/wiflow 2>/dev/null || true; }
# A default route exists (read from the kernel table, no program is started).
net_link_up(){ while read -r _li _ld _lg _lf _lc _lu _lm _lk _lx; do [ "$_ld" = 00000000 ] && [ "$_lk" = 00000000 ] && return 0; done < /proc/net/route; return 1; }
# The agent keeps the clock state in /tmp/wiflow/st (NTP hotplug or WordPress time).
time_valid(){ [ "$(cat /tmp/wiflow/st/time_ok 2>/dev/null)" = true ] || [ "$(state_get wp_time_ok)" = 1 ]; }
# What the guest portal is doing: on (captive rules in force), plan (usage plan ended), nocontent (nothing synced yet)
# or off. Guests have the Internet without the portal in every state but "on".
portal_state_name(){
    plan_locked && { printf plan; return; }
    [ -f "$PORTAL_ACTIVE/portal.json" ] || { printf nocontent; return; }
    portal_nft_ready && { printf on; return; }
    printf off
}
portal_health_json(){
    _tv=false; time_valid && _tv=true
    printf '{"clients_now":%s,"watchdog_restarts":%s,"time_ok":%s,"portal_state":"%s"}' \
        "$(num_or0 "$(guest_online_count)")" "$(num_or0 "$(state_get wd_restarts)")" "$_tv" "$(portal_state_name)"
}
# One line for the log and the support report: addresses given out, guests online.
guest_line(){
    _gl_now="$(date +%s)"
    _gl_ip="$(awk -v now="$_gl_now" '$1 + 0 == 0 || $1 + 0 > now { n++ } END { print n + 0 }' /tmp/dhcp.leases 2>/dev/null)"
    printf 'Địa chỉ đã cấp: %s/250 · khách đang online: %s' "$(num_or0 "$_gl_ip")" "$(num_or0 "$(guest_online_count)")"
}
# Usage plan (v2.5): WordPress says whether the plan runs and when it ends. The end date is kept here, so a router
# that cannot reach WordPress still turns the guest page off on that day (needs a clock that was confirmed).
# Guests keep the Internet while the plan is over.
plan_locked(){
    [ "$(uci -q get wiflow.core.plan_active 2>/dev/null || echo 1)" = 0 ] && return 0
    _pe="$(num_or0 "$(uci -q get wiflow.core.plan_expires 2>/dev/null)")"
    [ "$_pe" -gt 0 ] && time_valid && [ "$(date +%s)" -ge "$_pe" ]
}
# One place that turns the guest portal on: a valid content snapshot is on the router -> flag on + captive rules.
# Safe to call again and again.
portal_activate(){
    if plan_locked; then /usr/lib/wiflow/portal-firewall disable >/dev/null 2>&1 || true; return 0; fi
    [ -f "$PORTAL_ACTIVE/portal.json" ] || return 0
    if [ "$(uci -q get wiflow.core.portal_enabled 2>/dev/null || echo 0)" != 1 ]; then
        uci set wiflow.core.portal_enabled='1'; uci commit wiflow >/dev/null 2>&1 || true
    fi
    /usr/lib/wiflow/portal-firewall ensure >/dev/null 2>&1 || { state_set portal_error 'captive_firewall_enable_failed'; return 1; }
    return 0
}
# Every minute from portal-session-loop: web server and DNS stay up, the connection table and RAM are logged.
watchdog_tick(){
    [ "$(uptime_s)" -ge 180 ] || return 0
    _fix=''; _pe="$(uci -q get wiflow.core.portal_enabled 2>/dev/null || echo 0)"
    if [ "$_pe" = 1 ] && ! tcp_listening 010A0A0A 0820; then
        /etc/init.d/uhttpd restart >/dev/null 2>&1 || true; _fix="$_fix web"; sleep 3
    fi
    pidof dnsmasq >/dev/null 2>&1 || { /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true; _fix="$_fix dnsmasq"; }
    # Connection table nearly full: say so once an hour (the short timeouts in sysctl.d keep it low).
    _cc="$(num_or0 "$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)")"; _cm="$(num_or0 "$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)")"
    if [ "$_cm" -gt 0 ] && [ $((_cc * 100 / _cm)) -ge 90 ] && [ $(( $(uptime_s) - $(num_or0 "$(state_get ct_warn)") )) -ge 3600 ]; then
        state_set ct_warn "$(uptime_s)"; wlog watchdog "Bảng kết nối gần đầy: $_cc/$_cm"
    fi
    # RAM and guests in the log once after the start, then once an hour, and at once (at most every 10 minutes) when RAM
    # runs low with the biggest programs: a slow leak or a runaway program shows up later in the support report.
    mem_load; _up="$(uptime_s)"; _rs="$(state_get ram_log)"; _rl="$(num_or0 "$_rs")"; _low=0
    [ "$MEM_T" -gt 0 ] && [ $((MEM_A * 100 / MEM_T)) -lt 15 ] && _low=1
    if [ -z "$_rs" ] || [ "$_up" -ge $((_rl + 3600)) ] || { [ "$_low" = 1 ] && [ "$_up" -ge $((_rl + 600)) ]; }; then
        state_set ram_log "$_up"; wlog watchdog "$(mem_line) · $(guest_line)"
        [ "$_low" = 1 ] && wlog watchdog "Bộ nhớ thấp, lớn nhất: $(mem_top 3 | awk '{printf "%s%s %d MB", (NR>1?", ":""), $2, $1/1024}')"
    fi
    [ -n "$_fix" ] || return 0
    state_set wd_restarts $(( $(num_or0 "$(state_get wd_restarts)") + 1 ))
    wlog watchdog "Tự sửa lỗi, khởi động lại:$_fix"
    return 0
}
