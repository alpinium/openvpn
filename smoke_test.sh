#!/bin/bash

# Smoke test of a built image, shared by .github/workflows/build.yml and debug_script.sh.
#
# Usage: ./smoke_test.sh <IMAGE> [PLATFORM]
#   IMAGE     - image to test (must carry the labels from labels_script.sh)
#   PLATFORM  - platform of the image (e.g. linux/arm64), checked against
#               the installed architecture; default: native, not checked
#
# Besides static checks it starts the server the same way as docker-compose.yml,
# connects a TCP and a UDP client, revokes a client and stops the server.
# Needs /dev/net/tun on the host.

set -euo pipefail

IMAGE="${1:?usage: smoke_test.sh <IMAGE> [PLATFORM]}"
PLATFORM="${2:-}"

PREFIX="ovpn-smoke-$$"
NETWORK="$PREFIX"
APP_NETWORK="${PREFIX}-app"
SERVER="${PREFIX}-server"
WORK_DIR=$(mktemp -d)
PLATFORM_ARGS=()
FAILED=0

if [ -n "$PLATFORM" ]
then
    PLATFORM_ARGS=(--platform "$PLATFORM")
fi

function Cleanup()
{
    docker rm -f -v "$SERVER" "${PREFIX}-tcp" "${PREFIX}-udp" > /dev/null 2>&1 || true
    docker network rm "$NETWORK" "$APP_NETWORK" > /dev/null 2>&1 || true
    rm -rf "$WORK_DIR"
}

# Check <DESCRIPTION> <COMMAND...>
function Check()
{
    local DESCRIPTION="$1"

    shift
    if "$@"
    then
        echo "OK:     ${DESCRIPTION}"
    else
        echo "FAILED: ${DESCRIPTION}"
        FAILED=1
    fi
}

# Runs a command in a fresh container, without the entrypoint (no PKI init)
function InImage()
{
    docker run --rm "${PLATFORM_ARGS[@]}" --entrypoint "" "$IMAGE" "$@"
}

function Label()
{
    docker inspect --format "{{ index .Config.Labels \"$1\" }}" "$IMAGE"
}

# Equals <EXPECTED> <ACTUAL>
function Equals()
{
    if [ -n "$1" ] && [ "$1" = "$2" ]
    then
        return 0
    fi
    echo "        expected '$1', got '$2'"
    return 1
}

# WaitFor <SECONDS> <COMMAND...> - repeats the command until it succeeds
function WaitFor()
{
    local SECONDS_LEFT="$1"

    shift
    while [ "$SECONDS_LEFT" -gt 0 ]
    do
        if "$@" > /dev/null 2>&1
        then
            return 0
        fi
        sleep 1
        SECONDS_LEFT=$((SECONDS_LEFT - 1))
    done
    return 1
}

# LogContains <CONTAINER> <PATTERN> [MINIMUM] - the pattern is in the log at least MINIMUM times
function LogContains()
{
    [ "$(docker logs "$1" 2>&1 | grep -cE "$2")" -ge "${3:-1}" ]
}

# TunAddress <CONTAINER> <PREFIX> - tun0 of the container has an address from the subnet
function TunAddress()
{
    grep -q "inet $2" <<< "$(docker exec "$1" ip -4 -o addr show tun0 2>/dev/null)"
}

# Resolve <CONTAINER> <DNS_SERVER> <NAME> - the client resolves the name through the VPN DNS
function Resolve()
{
    docker exec "$1" bash -c "echo 'nameserver $2' > /etc/resolv.conf && getent hosts '$3'"
}

# NotLogContains <CONTAINER> <PATTERN> - the pattern is not in the log
function NotLogContains()
{
    ! docker logs "$1" 2>&1 | grep -qE "$2"
}

# DefaultViaTun <CONTAINER> - the client sends all traffic through the tunnel
function DefaultViaTun()
{
    grep -q "dev tun0" <<< "$(docker exec "$1" ip -4 route show 0.0.0.0/1)"
}

function NoDefaultViaTun()
{
    ! DefaultViaTun "$1"
}

# RoutedViaTun <CONTAINER> <IP> - the client sends traffic for the address through the tunnel
function RoutedViaTun()
{
    grep -q "dev tun0" <<< "$(docker exec "$1" ip -4 route get "$2")"
}

# Reaches <CONTAINER> <IP> <PORT> - the client opens a TCP connection to the address
function Reaches()
{
    docker exec "$1" timeout 5 bash -c ": > /dev/tcp/$2/$3"
}

# StartClient <NAME> <PROTO> [OVPN_CLIENT_OPTION...]
#   The clients share the Docker network with the server, unlike real clients
#   (they connect to a public address); the pushed route to that network would
#   send their connection to the server into the tunnel, so they ignore it
function StartClient()
{
    local NAME="$1"
    local PROTO="$2"

    shift 2
    {
        docker exec "$SERVER" ovpn-client "$@" "$NAME" "$PROTO" 2>/dev/null
        echo "pull-filter ignore \"route ${SUBNET%/*} \""
    } > "${WORK_DIR}/${NAME}.ovpn"
    docker run -d --name "${PREFIX}-${NAME}" --network "$NETWORK" "${PLATFORM_ARGS[@]}" \
        --cap-add NET_ADMIN --device /dev/net/tun \
        -v "${WORK_DIR}/${NAME}.ovpn:/client.ovpn:ro" \
        --entrypoint openvpn "$IMAGE" --config /client.ovpn > /dev/null
}

function StaticChecks()
{
    local DEBIAN_CODENAME

    DEBIAN_CODENAME=$(Label debian.codename)

    Check "openvpn runs" InImage sh -c 'openvpn --version | grep -q "^OpenVPN 2\."'
    Check "easyrsa runs" InImage sh -c 'easyrsa --version | grep -qi easyrsa'
    Check "helper scripts present" InImage sh -c 'command -v ovpn-client > /dev/null && command -v ovpn-revoke > /dev/null && command -v ovpn-list > /dev/null'
    Check "Debian codename matches label" \
        Equals "$DEBIAN_CODENAME" "$(InImage sh -c '. /etc/os-release && echo "$VERSION_CODENAME"')"
    Check "Debian point release matches label" \
        Equals "$(Label debian.point-release)" "$(InImage cat /etc/debian_version)"
    # shellcheck disable=SC2016 # ${Version} is a dpkg-query format field, not a variable
    Check "OpenVPN version matches label" \
        Equals "$(Label openvpn.package-version)" "$(InImage dpkg-query -W -f '${Version}' openvpn)"
    if [ -n "$PLATFORM" ]
    then
        Check "architecture is ${PLATFORM#linux/}" \
            Equals "${PLATFORM#linux/}" "$(InImage dpkg --print-architecture)"
    fi
}

function FunctionalChecks()
{
    local SUBNET
    local APP_SUBNET
    local SERVER_APP_IP

    docker network create "$NETWORK" > /dev/null
    docker network create "$APP_NETWORK" > /dev/null
    SUBNET=$(docker network inspect --format '{{ (index .IPAM.Config 0).Subnet }}' "$NETWORK")
    APP_SUBNET=$(docker network inspect --format '{{ (index .IPAM.Config 0).Subnet }}' "$APP_NETWORK")

    # Same privileges as docker-compose.yml, also attached to a second network
    # (like OPENVPN_EXTERNAL_NETWORK) the clients are not in
    docker create --name "$SERVER" --network "$NETWORK" "${PLATFORM_ARGS[@]}" \
        --cap-drop ALL \
        --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SETUID --cap-add SETGID \
        --cap-add SETPCAP --cap-add KILL --cap-add NET_BIND_SERVICE \
        --device /dev/net/tun \
        --sysctl net.ipv4.ip_forward=1 \
        -e OVPN_SERVER="$SERVER" \
        -e OVPN_DNS_SEARCH="$NETWORK" \
        "$IMAGE" > /dev/null
    docker network connect "$APP_NETWORK" "$SERVER"
    docker start "$SERVER" > /dev/null
    SERVER_APP_IP=$(docker inspect --format "{{ (index .NetworkSettings.Networks \"$APP_NETWORK\").IPAddress }}" "$SERVER")

    Check "server starts (UDP + TCP)" \
        WaitFor 120 LogContains "$SERVER" "Initialization Sequence Completed" 2
    if [ "$FAILED" -ne 0 ]
    then
        return
    fi

    StartClient tcp tcp
    StartClient udp udp --gateway
    Check "TCP client connects" WaitFor 60 TunAddress "${PREFIX}-tcp" "10.9.0."
    Check "UDP client connects" WaitFor 60 TunAddress "${PREFIX}-udp" "10.8.0."

    Check "routes to both Docker networks are pushed" \
        LogContains "${PREFIX}-tcp" "route ${SUBNET%/*} .*route ${APP_SUBNET%/*} |route ${APP_SUBNET%/*} .*route ${SUBNET%/*} "
    Check "other Docker network is routed through the VPN" RoutedViaTun "${PREFIX}-tcp" "$SERVER_APP_IP"
    Check "client reaches the other Docker network" \
        Reaches "${PREFIX}-tcp" "$SERVER_APP_IP" 1194
    Check "default gateway is not pushed" NotLogContains "${PREFIX}-tcp" "redirect-gateway"
    Check "client without --gateway keeps its default route" NoDefaultViaTun "${PREFIX}-tcp"
    Check "client with --gateway routes everything through the VPN" DefaultViaTun "${PREFIX}-udp"
    Check "search domain is pushed" LogContains "${PREFIX}-tcp" "dhcp-option DOMAIN-SEARCH ${NETWORK}"
    Check "block-outside-dns is pushed (Windows)" LogContains "${PREFIX}-tcp" "block-outside-dns"
    Check "VPN DNS resolves a container name" Resolve "${PREFIX}-tcp" 10.9.0.1 "$SERVER"
    Check "VPN DNS resolves container.network" Resolve "${PREFIX}-udp" 10.8.0.1 "${SERVER}.${NETWORK}"
    Check "VPN DNS resolves an internet name" Resolve "${PREFIX}-tcp" 10.9.0.1 debian.org

    docker exec "$SERVER" ovpn-revoke udp > /dev/null 2>&1
    docker restart "${PREFIX}-udp" > /dev/null
    Check "revoked client is rejected" WaitFor 60 LogContains "$SERVER" "certificate revoked"
    Check "ovpn-list shows the revoked client" \
        grep -qE "^udp +revoked " <<< "$(docker exec "$SERVER" ovpn-list)"
    Check "revoked name can be issued again" \
        docker exec "$SERVER" sh -c 'ovpn-client udp udp > /dev/null 2>&1'
    Check "ovpn-list shows the re-issued client" \
        grep -qE "^udp +valid " <<< "$(docker exec "$SERVER" ovpn-list)"

    docker stop -t 10 "$SERVER" > /dev/null
    Check "server stops gracefully" \
        Equals 0 "$(docker inspect --format '{{ .State.ExitCode }}' "$SERVER")"
}

function Main()
{
    trap Cleanup EXIT

    echo "Smoke test of ${IMAGE} (${PLATFORM:-native})"
    StaticChecks
    FunctionalChecks

    if [ "$FAILED" -ne 0 ]
    then
        echo "########### server log"
        docker logs "$SERVER" 2>&1 | tail -50 || true
        exit 1
    fi
}

Main "$@"
