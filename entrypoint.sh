#!/bin/bash
set -euo pipefail

CONF_DIR=/etc/openvpn/server
CRL_FILE="$CONF_DIR/crl.pem"
PIDS=()
STOPPING=0

# Tunnel subnet for a protocol
function SubnetFor()
{
    local PROTO="$1"

    case "$PROTO" in
        udp) echo "$OVPN_UDP_NETWORK" ;;
        tcp) echo "$OVPN_TCP_NETWORK" ;;
        *)
            echo "ERROR: unknown protocol '$PROTO' in OVPN_PROTOS (use udp and/or tcp)" >&2
            exit 1
            ;;
    esac
}

# Tunnel address of the server for a protocol (first address of its subnet)
function ServerIpFor()
{
    local A
    local B
    local C
    local D
    local IP_NUMBER

    IFS=. read -r A B C D <<< "$(SubnetFor "$1")"
    IP_NUMBER=$(( (A << 24) + (B << 16) + (C << 8) + D + 1 ))
    echo "$(( (IP_NUMBER >> 24) & 255 )).$(( (IP_NUMBER >> 16) & 255 )).$(( (IP_NUMBER >> 8) & 255 )).$(( IP_NUMBER & 255 ))"
}

# Netmask for a prefix length, e.g. 24 -> 255.255.255.0
function PrefixToNetmask()
{
    local PREFIX="$1"
    local MASK=$(( (0xFFFFFFFF << (32 - PREFIX)) & 0xFFFFFFFF ))

    echo "$(( (MASK >> 24) & 255 )).$(( (MASK >> 16) & 255 )).$(( (MASK >> 8) & 255 )).$(( MASK & 255 ))"
}

# DNS settings pushed to clients of a protocol
function DnsPushLines()
{
    local PROTO="$1"
    local DNS
    local DOMAIN
    local FIRST=1

    if [ "$OVPN_DNS" = "docker" ]
    then
        # dnsmasq on the tunnel interface, forwarding to the Docker DNS
        echo "push \"dhcp-option DNS $(ServerIpFor "$PROTO")\""
    else
        for DNS in $OVPN_DNS
        do
            echo "push \"dhcp-option DNS $DNS\""
            # Clients don't send all traffic through the tunnel, so the DNS
            # server needs its own route (block-outside-dns would block it
            # outside the tunnel on Windows)
            echo "push \"route $DNS 255.255.255.255\""
        done
    fi

    for DOMAIN in $OVPN_DNS_SEARCH
    do
        if [ "$FIRST" = "1" ]
        then
            echo "push \"dhcp-option DOMAIN $DOMAIN\""
            FIRST=0
        fi
        echo "push \"dhcp-option DOMAIN-SEARCH $DOMAIN\""
    done

    # Windows asks the DNS servers of all adapters at once and takes the first
    # answer, so the LAN DNS answers "not found" for container names before the
    # VPN DNS does; this blocks DNS outside the tunnel while connected
    # (ignored by other platforms)
    echo "push \"block-outside-dns\""
}

function EnsureTunDevice()
{
    if [ -c /dev/net/tun ]
    then
        return
    fi

    mkdir -p /dev/net
    if ! mknod /dev/net/tun c 10 200
    then
        echo "ERROR: /dev/net/tun missing (pass it with 'devices: [/dev/net/tun]')" >&2
        exit 1
    fi
    chmod 600 /dev/net/tun
}

function InitPki()
{
    if [ ! -f "$EASYRSA_PKI/ca.crt" ]
    then
        echo ">> Initialising PKI in $EASYRSA_PKI"
        easyrsa init-pki
        easyrsa --req-cn="OpenVPN CA" build-ca nopass
        easyrsa build-server-full server nopass
        easyrsa gen-crl
        openvpn --genkey tls-crypt "$EASYRSA_PKI/tc.key"
    fi

    PublishCrl
}

# OpenVPN re-reads the CRL as user nobody, which cannot enter pki/ (mode 700),
# so a world-readable copy is published outside of it (atomically)
function PublishCrl()
{
    mkdir -p "$CONF_DIR"
    install -m 644 "$EASYRSA_PKI/crl.pem" "$CRL_FILE.tmp"
    mv -f "$CRL_FILE.tmp" "$CRL_FILE"
}

function WriteServerConf()
{
    local PROTO="$1"
    local CONF="$CONF_DIR/$PROTO.conf"

    if [ -f "$CONF" ]
    then
        return
    fi

    echo ">> Generating $CONF"
    mkdir -p "$CONF_DIR"
    {
        cat <<EOF
port 1194
proto $PROTO
dev tun
topology subnet
server $(SubnetFor "$PROTO") $OVPN_NETMASK

ca $EASYRSA_PKI/ca.crt
cert $EASYRSA_PKI/issued/server.crt
key $EASYRSA_PKI/private/server.key
dh none
tls-crypt $EASYRSA_PKI/tc.key
crl-verify $CRL_FILE
tls-version-min 1.2
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305

$(DnsPushLines "$PROTO")

keepalive 10 120
persist-key
persist-tun
user nobody
group nogroup
status /tmp/openvpn-$PROTO-status.log
verb 3
EOF
        if [ "$PROTO" = "udp" ]
        then
            echo "explicit-exit-notify 1"
        fi
    } > "$CONF"
}

# Routes to the Docker networks the container is attached to, pushed to clients
# as openvpn arguments: detected on every start, so they follow changes of the
# networks without regenerating the server configs
function RouteArgs()
{
    local SUBNET
    local KEYWORD
    local DEV
    local REST

    # e.g. "172.30.0.0/24 dev eth0 proto kernel scope link src 172.30.0.2"
    while read -r SUBNET KEYWORD DEV REST
    do
        if [ "$KEYWORD" != "dev" ] || [[ "$DEV" == tun* ]] || [[ "$SUBNET" != */* ]]
        then
            continue
        fi
        echo "--push"
        echo "route ${SUBNET%/*} $(PrefixToNetmask "${SUBNET#*/}")"
    done < <(ip -4 -o route show scope link)
}

# Client traffic leaving the container through any interface except the tunnels
# (internet, the host, attached networks of other projects) is masqueraded,
# so replies come back to this container
function SetupNat()
{
    local PROTO
    local SUBNET

    if [ "$OVPN_NAT" != "1" ]
    then
        return
    fi

    for PROTO in $OVPN_PROTOS
    do
        SUBNET="$(SubnetFor "$PROTO")/$OVPN_NETMASK"
        if ! iptables -t nat -C POSTROUTING -s "$SUBNET" ! -o tun+ -j MASQUERADE 2>/dev/null
        then
            iptables -t nat -A POSTROUTING -s "$SUBNET" ! -o tun+ -j MASQUERADE
        fi
        echo ">> NAT ($PROTO): $SUBNET -> all interfaces except tun"
    done
}

function CheckForwarding()
{
    if [ "$(cat /proc/sys/net/ipv4/ip_forward)" != "1" ]
    then
        echo "WARNING: net.ipv4.ip_forward=0, clients won't reach the Docker networks nor the internet" >&2
    fi
}

function StopServers()
{
    STOPPING=1
    kill -TERM "${PIDS[@]}" 2>/dev/null || true
}

# DNS forwarder for VPN clients: answers on the tunnel interfaces only and asks
# the Docker DNS, so clients resolve container names (and everything else).
# Short TTL: container addresses change when containers are recreated.
function StartDns()
{
    dnsmasq \
        --keep-in-foreground \
        --pid-file= \
        --log-facility=- \
        --no-resolv \
        --no-hosts \
        --server=127.0.0.11 \
        --interface='tun*' \
        --user=dnsmasq \
        --group=nogroup \
        --no-negcache \
        --max-ttl=30 \
        --max-cache-ttl=30 \
        > >(sed -u "s/^/[dns] /") 2>&1 &
    PIDS+=($!)
}

# One OpenVPN per protocol; if any of them exits, stop all (Docker restarts the container)
function RunServers()
{
    local PROTO
    local RC
    local ROUTE_ARGS=()
    local ARG
    local I

    while read -r ARG
    do
        ROUTE_ARGS+=("$ARG")
    done < <(RouteArgs)
    for (( I = 1; I < ${#ROUTE_ARGS[@]}; I += 2 ))
    do
        echo ">> Pushing to clients: ${ROUTE_ARGS[$I]}"
    done

    trap StopServers TERM INT

    if [ "$OVPN_DNS" = "docker" ]
    then
        StartDns
    fi

    for PROTO in $OVPN_PROTOS
    do
        openvpn --config "$CONF_DIR/$PROTO.conf" "${ROUTE_ARGS[@]}" > >(sed -u "s/^/[$PROTO] /") 2>&1 &
        PIDS+=($!)
    done

    set +e
    wait -n "${PIDS[@]}"
    RC=$?
    if [ "$STOPPING" = "1" ]
    then
        RC=0
    fi
    StopServers
    wait "${PIDS[@]}"
    exit "$RC"
}

function Main()
{
    local PROTO

    EnsureTunDevice
    InitPki
    for PROTO in $OVPN_PROTOS
    do
        WriteServerConf "$PROTO"
    done
    SetupNat
    CheckForwarding

    # Custom command (e.g. a shell) instead of the servers
    if [ $# -gt 0 ]
    then
        exec "$@"
    fi

    RunServers
}

Main "$@"
