# Containerfile — nitropy in a throwaway container for Nitrokey 3 firmware updates
#
# Based on the official installation guide:
#   https://docs.nitrokey.com/software/nitropy/all-platforms/installation
#   (pipx-based install; supported Python versions: 3.9-3.13)
#
# Base image pinned by digest to alpine:3.25.1 as provided.
# The digest makes the image content immutable regardless of the tag:
#   FROM docker.io/library/alpine@sha256:4982316723c1242097cdb63f1362899011d8f95168da8a619a774453b7d9e1c1
# Verify it yourself when pulling, e.g.:
#   podman pull docker.io/library/alpine@sha256:4982316723c1242097cdb63f1362899011d8f95168da8a619a774453b7d9e1c1
#   podman image inspect docker.io/library/alpine@sha256:498... --format '{{.RepoTags}}'

FROM docker.io/library/alpine:3.25.1@sha256:4982316723c1242097cdb63f1362899011d8f95168da8a619a774453b7d9e1c1

LABEL org.opencontainers.image.title="nitropy" \
      org.opencontainers.image.description="Nitrokey 3 firmware update tool (pynitrokey) in an ephemeral container" \
      org.opencontainers.image.source="https://github.com/Nitrokey/pynitrokey"

# --- Dependencies -----------------------------------------------------------
# Runtime tools (guide: pipx route)
#   python3, py3-pipx        Python + pipx for an isolated nitropy venv
# Build dependencies
#   gcc musl-dev             compiler for wheels without musllinux binaries
#   python3-dev              Python headers (guide: libpython3-dev / python3-devel)
#   linux-headers            kernel headers needed by some build steps
# Device/runtime libraries nitropy links against on Linux
#   eudev-dev                libudev (guide: libudev-dev)
#   libusb-dev               libusb-1.0, used for USB communication
#   hidapi-dev               HID transport used for the Nitrokey 3
RUN apk add --no-cache \
    python3 \
    pipx \
    gcc \
    musl-dev \
    python3-dev \
    linux-headers \
    eudev-dev \
    libusb-dev \
    hidapi-dev

# --- Create the non-root runtime user ------------------------------------------
ARG UID=1000
RUN adduser -D -u ${UID} -s /sbin/nologin nitropy \
    && mkdir -p /firmware /opt/pipx \
    && chown nitropy:nitropy /firmware /opt/pipx

USER nitropy

# --- Install nitropy (official guide: pipx install pynitrokey) ---------------
ARG PYNITROKEY_VERSION=0.15.1
ENV HOME=/home/nitropy \
    PIPX_HOME=/opt/pipx \
    PIPX_BIN_DIR=/opt/pipx/bin \
    PATH=/opt/pipx/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin

# --- Install nitropy (official guide: pipx install pynitrokey) ---------------
ARG PYNITROKEY_VERSION=0.15.1
RUN pipx install "pynitrokey==${PYNITROKEY_VERSION}"

# --- Bake the firmware image into the container ------------------------------
# Runs as `nitropy`, so the root-warning path of nitropy never triggers.
# Downloads the latest stable firmware release (ships as ZIP, e.g.
# firmware-nk3-v2.0.0.zip); `nitropy nk3 update <zip>` accepts the archive
# directly and selects the right image for the device variant at flash time.
RUN cd /firmware \
    && nitropy nk3 fetch-update \
    && mv -v firmware-nk3-*.zip nk3.zip \
    && sha256sum nk3.zip | tee nk3.zip.sha256

# Sanity check at build time: fails the build if the toolchain is broken
RUN cd /firmware \
    && nitropy version \
    && python3 --version \
    && ls -alh \
    && sha256sum -c nk3.zip.sha256

# nitropy writes its logs to /tmp/nitropy.log.*
ENTRYPOINT ["nitropy"]
CMD ["--help"]
