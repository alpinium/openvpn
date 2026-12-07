#!/bin/bash

# Prints image labels, one KEY=VALUE per line (for "docker build --label" and
# the "labels" input of docker/build-push-action).
# Shared by .github/workflows/build.yml and debug_script.sh.
#
# Input (environment):
#   DEBIAN_CODENAME  - Debian release the image is built on (e.g. trixie)
#   PLATFORM         - target platform (e.g. linux/arm64), empty = native
#   VCS_REF          - git commit
#   BUILD_DATE       - build time (RFC 3339)
#   SOURCE_URL       - repository URL (optional)
#
# The Debian point release and the OpenVPN package version are read from the
# freshly pulled base image, i.e. what the build is going to install;
# smoke_test.sh verifies that they match the built image.

set -euo pipefail

function ReadBaseVersions()
{
    local PLATFORM_ARGS=()

    if [ -n "${PLATFORM:-}" ]
    then
        PLATFORM_ARGS=(--platform "$PLATFORM")
    fi

    docker run --rm --quiet --pull always "${PLATFORM_ARGS[@]}" "debian:${DEBIAN_CODENAME}-slim" sh -c '
        apt-get update -qq > /dev/null
        cat /etc/debian_version
        apt-cache show --no-all-versions openvpn | sed -n "s/^Version: //p"'
}

function Main()
{
    local VERSIONS
    local DEBIAN_POINT_RELEASE
    local OPENVPN_PACKAGE_VERSION
    local OPENVPN_VERSION

    : "${DEBIAN_CODENAME:?DEBIAN_CODENAME is required}"
    : "${VCS_REF:?VCS_REF is required}"
    : "${BUILD_DATE:?BUILD_DATE is required}"

    VERSIONS=$(ReadBaseVersions)
    DEBIAN_POINT_RELEASE=$(sed -n 1p <<< "$VERSIONS")
    OPENVPN_PACKAGE_VERSION=$(sed -n 2p <<< "$VERSIONS")

    if [ -z "$DEBIAN_POINT_RELEASE" ] || [ -z "$OPENVPN_PACKAGE_VERSION" ]
    then
        echo "Cannot read versions from debian:${DEBIAN_CODENAME}-slim" >&2
        exit 1
    fi

    # 2.6.14-1+deb13u1 -> 2.6.14 (without epoch and Debian revision)
    OPENVPN_VERSION="${OPENVPN_PACKAGE_VERSION#*:}"
    OPENVPN_VERSION="${OPENVPN_VERSION%%-*}"

    echo "org.opencontainers.image.title=openvpn"
    echo "org.opencontainers.image.description=OpenVPN server (UDP + TCP) on Debian ${DEBIAN_CODENAME}"
    echo "org.opencontainers.image.version=${OPENVPN_VERSION}"
    echo "org.opencontainers.image.revision=${VCS_REF}"
    echo "org.opencontainers.image.created=${BUILD_DATE}"
    echo "org.opencontainers.image.base.name=docker.io/library/debian:${DEBIAN_CODENAME}-slim"
    if [ -n "${SOURCE_URL:-}" ]
    then
        echo "org.opencontainers.image.source=${SOURCE_URL}"
    fi
    echo "debian.codename=${DEBIAN_CODENAME}"
    echo "debian.point-release=${DEBIAN_POINT_RELEASE}"
    echo "openvpn.version=${OPENVPN_VERSION}"
    echo "openvpn.package-version=${OPENVPN_PACKAGE_VERSION}"
}

Main "$@"
