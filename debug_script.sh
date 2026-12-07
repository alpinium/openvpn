#!/bin/bash

# Builds the image locally the same way as .github/workflows/build.yml,
# runs the smoke test and keeps the result in the local Docker image store.
# Nothing is pushed anywhere.
#
# Usage: ./debug_script.sh [PLATFORM] [DEBIAN]
#   PLATFORM  - target platform (e.g. linux/arm64), default: native platform
#               (a foreign platform needs QEMU / binfmt on the host)
#   DEBIAN    - Debian codename, default: trixie (same as in CI)
#
# Examples:
#   ./debug_script.sh                 # native platform
#   ./debug_script.sh linux/arm64

set -euo pipefail
IFS=$'\n\t'

BASE_PATH=$(readlink --canonicalize "${BASH_SOURCE:-$0}")
BASE_DIRECTORY="${BASE_PATH%/*}"

PLATFORM="${1:-}"
DEBIAN_CODENAME="${2:-trixie}"
IMAGE="openvpn-debug"

function CheckCommands()
{
    local COMMAND

    for COMMAND in docker git
    do
        if ! command -v "$COMMAND" > /dev/null
        then
            echo "Missing required command: ${COMMAND}"
            exit 1
        fi
    done
}

function Main()
{
    local TAG="${IMAGE}:${DEBIAN_CODENAME}"
    local PLATFORM_ARGS=()
    local LABEL_ARGS=()
    local LABELS
    local LABEL
    local VCS_REF
    local BUILD_DATE

    CheckCommands

    if [ -n "$PLATFORM" ]
    then
        PLATFORM_ARGS=(--platform "$PLATFORM")
    fi

    # Same label values as in CI, the commit is marked "-dirty" when there are uncommitted changes
    VCS_REF=$(git -C "$BASE_DIRECTORY" describe --always --dirty --abbrev=40 --match='' 2>/dev/null || true)
    BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    echo "###########"
    echo "DEBIAN_CODENAME: ${DEBIAN_CODENAME}"
    echo "PLATFORM: ${PLATFORM:-native}"
    echo "IMAGE: ${TAG}"
    echo "###########"

    LABELS=$(DEBIAN_CODENAME="$DEBIAN_CODENAME" PLATFORM="$PLATFORM" \
        VCS_REF="${VCS_REF:-unknown}" BUILD_DATE="$BUILD_DATE" \
        bash "${BASE_DIRECTORY}/labels_script.sh")
    echo "$LABELS"
    while read -r LABEL
    do
        LABEL_ARGS+=(--label "$LABEL")
    done <<< "$LABELS"

    docker buildx build \
        --load \
        --pull \
        "${PLATFORM_ARGS[@]}" \
        --build-arg "DEBIAN_CODENAME=${DEBIAN_CODENAME}" \
        "${LABEL_ARGS[@]}" \
        --tag "$TAG" \
        "$BASE_DIRECTORY"

    echo "###########"
    if bash "${BASE_DIRECTORY}/smoke_test.sh" "$TAG" "$PLATFORM"
    then
        echo "###########"
        echo "OK:     ${TAG}"
    else
        echo "###########"
        echo "FAILED: ${TAG}"
        exit 1
    fi
}

Main "$@"
