# Local PX4 v1.18 development image (Ubuntu 24.04).
#
# The toolchain comes from PX4's official development image
# (px4io/px4-dev). This file only adds the USB/DFU, debugger, and small
# host-utility packages that the official image omits but the workspace
# scripts need, so builds stay small and fast and remain in sync with PX4's
# supported setup.
#
# This Dockerfile has no COPY/ADD, so it is built with an empty context.
#
# Gazebo is not part of the official base image. Build with INSTALL_GAZEBO=1
# (setup_px4_dev.sh --gazebo) to add Harmonic alongside the built-in SIH simulator.

ARG PX4_VERSION=v1.18.0
ARG PX4_BASE_IMAGE=px4io/px4-dev:${PX4_VERSION}

FROM ${PX4_BASE_IMAGE}

# Global ARGs are out of scope after FROM; redeclare to use them below.
ARG PX4_VERSION

LABEL org.opencontainers.image.title="Local PX4 development environment"
LABEL org.opencontainers.image.description="Official PX4 dev toolchain plus USB/DFU utilities and debuggers"
LABEL org.opencontainers.image.version="${PX4_VERSION}"

# Build-time only; does not persist into running containers.
ARG DEBIAN_FRONTEND=noninteractive
ARG INSTALL_GAZEBO=0
ENV PIP_DISABLE_PIP_VERSION_CHECK=1

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# dfu-util and usbutils are used by build_firmware.sh; gdb and gdb-multiarch
# are used for debugging (and checked by the setup script); the remaining
# packages are small utilities the official image does not install.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bc \
        dfu-util \
        gdb \
        gdb-multiarch \
        iproute2 \
        lsof \
        procps \
        usbutils \
    && rm -rf /var/lib/apt/lists/*

# Follow PX4's Ubuntu setup: Gazebo Harmonic from OSRF's signed repository.
# Kept optional so SIH-only environments do not download the graphics stack.
RUN if [ "${INSTALL_GAZEBO}" = 1 ]; then \
        . /etc/os-release \
        && curl --fail --location --retry 3 \
            https://packages.osrfoundation.org/gazebo.gpg \
            --output /usr/share/keyrings/pkgs-osrf-archive-keyring.gpg \
        && printf 'deb [arch=%s signed-by=/usr/share/keyrings/pkgs-osrf-archive-keyring.gpg] https://packages.osrfoundation.org/gazebo/ubuntu-stable %s main\n' \
            "$(dpkg --print-architecture)" "${VERSION_CODENAME}" \
            > /etc/apt/sources.list.d/gazebo-stable.list \
        && apt-get update \
        && apt-get install -y --no-install-recommends \
            gz-harmonic cppzmq-dev libeigen3-dev libunwind-dev protobuf-compiler \
            libopencv-dev pkg-config \
            libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
            gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
        && rm -rf /var/lib/apt/lists/*; \
    elif [ "${INSTALL_GAZEBO}" != 0 ]; then \
        echo 'INSTALL_GAZEBO must be 0 or 1' >&2; exit 1; \
    fi

# The source tree is bind-mounted from the host owned by the invoking user.
RUN git config --system --add safe.directory '*'

WORKDIR /workspace

CMD ["/bin/bash"]
