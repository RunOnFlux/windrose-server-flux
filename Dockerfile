# Windrose dedicated server image for Flux.
#
# Written from scratch. It keeps the contract of the community image the Flux marketplace
# deployed before (indifferentbroccoli/windrose-server-docker): the Windows server under Wine,
# installed and updated with DepotDownloader into /home/steam/server-files, configured by the
# same environment variables, so an existing server moves by changing the repotag only. What it
# adds is fsync Wine, a supervisor (restart in place, crash budget, save-friendly stop), a
# scheduled restart (at the time: Windrose gives no way to see players), a status file and world helpers for the
# games hub. See README.md.
# Opt-in (WINDROSE_PLUS_ENABLED=true): WindrosePlus, for a live map and a console. See
# scripts/flux-wp.sh.
# The base. CI builds it pinned to the digest it resolved and records that digest in the
# org.opencontainers.image.base.digest label, which the scheduled check compares against
# (.github/ci/needs-rebuild.sh).
ARG BASE_IMAGE=ubuntu:22.04

# WindrosePlus and what it needs, all PINNED by version AND checksum and baked in: nothing is
# downloaded when a server starts. Moving any of them is a deliberate change, tested on a real
# server (the loader and the DLL read the game's memory, so a game update can break them).
FROM ${BASE_IMAGE} AS windroseplus
ARG WINDROSE_PLUS_VERSION=1.3.31
ARG WINDROSE_PLUS_SHA256=1abd3c62e039b86113e06b77ad8a6c2a67f7060cb3c4dc915e95fc74225665b8
ARG HEIGHTMAP_EXPORTER_SHA256=238fc6e44955d1467cf03d91897135a2bb17a6cfff7231ca3c14232357f77d54
# The UE4SS build that WindrosePlus version is tested with (its install.ps1 names it).
ARG UE4SS_BUILD=v3.0.1-944-g0196ef29
ARG UE4SS_SHA256=b7be182458695a95d5d862d0a5f279e23fa5ef5b93566648e181191958ea45bd
ARG PWSH_VERSION=7.6.11
ARG PWSH_SHA256=8c0150127a24e1d2058b725d205fde9c64217934f9ff7bb1b5e14ccc68a2d798
RUN apt-get update -y && apt-get install -y --no-install-recommends ca-certificates wget unzip && \
    wp="https://github.com/HumanGenome/WindrosePlus/releases/download/v${WINDROSE_PLUS_VERSION}" && \
    wget -qO /tmp/wp.zip "${wp}/WindrosePlus.zip" && \
    wget -qO /tmp/HeightmapExporter.dll "${wp}/HeightmapExporter.dll" && \
    wget -qO /tmp/ue4ss.zip "https://github.com/UE4SS-RE/RE-UE4SS/releases/download/experimental/UE4SS_${UE4SS_BUILD}.zip" && \
    wget -qO /tmp/pwsh.tar.gz "https://github.com/PowerShell/PowerShell/releases/download/v${PWSH_VERSION}/powershell-${PWSH_VERSION}-linux-x64.tar.gz" && \
    printf '%s  %s\n' "${WINDROSE_PLUS_SHA256}" /tmp/wp.zip "${HEIGHTMAP_EXPORTER_SHA256}" /tmp/HeightmapExporter.dll \
      "${UE4SS_SHA256}" /tmp/ue4ss.zip "${PWSH_SHA256}" /tmp/pwsh.tar.gz | sha256sum -c - && \
    mkdir -p /tmp/x /out/pwsh /out/wp/loader /out/wp/tools && \
    unzip -q /tmp/wp.zip -d /tmp/x && \
    unzip -q /tmp/ue4ss.zip -d /out/wp/loader && \
    tar -xzf /tmp/pwsh.tar.gz -C /out/pwsh && chmod 0755 /out/pwsh/pwsh && \
    cp -r /tmp/x/WindrosePlus /out/wp/mod && \
    cp -r /tmp/x/server /tmp/x/config /tmp/x/UE4SS-settings.ini /tmp/x/LICENSE /tmp/x/THIRD-PARTY-NOTICES.md /out/wp/ && \
    cp /tmp/x/tools/generateTiles.ps1 /out/wp/tools/ && cp -r /tmp/x/tools/lib /out/wp/tools/lib && \
    cp /tmp/HeightmapExporter.dll /out/wp/ && \
    echo "${WINDROSE_PLUS_VERSION}" >/out/wp/VERSION

FROM ${BASE_IMAGE}

ARG DEBIAN_FRONTEND=noninteractive
ARG FLUX_IMAGE_VERSION=dev
# Wine 10.0 staging-tkg from Kron4ek/Wine-Builds, for its fsync. Upstream Wine (the stock
# image's is 11.0) sends every thread wait of a Windows server through wineserver; fsync does
# those waits on futexes in the game's own process (same move as enshrouded-server-flux and
# vrising-server-flux). PINNED by version AND checksum. Wine 11 and TKG builds from 10.16 on
# are ntsync-only, which needs /dev/ntsync, a device Flux cannot pass into a container.
# Moving Wine is a deliberate change, tested on a real server, never a side effect of a rebuild.
ARG WINE_VERSION=10.0
ARG WINE_TKG_SHA256=fe9b45a6ac181c7fe6290ea83e3a6d4abb8ca08d79236ffd95ede5413a9faa80
# The Steam depot downloader (the stock image's too), pinned by version AND checksum.
ARG DEPOT_DOWNLOADER_VERSION=3.4.0
ARG DEPOT_DOWNLOADER_SHA256=a999dec66b4850fc961bd50366696d23c2d0fad7b18790e6a5647b2f19097a53

# The libraries Wine loads for a headless server under Xvfb (X11, fonts, TLS, Kerberos for
# winbind); audio, scanners, cameras, printing and GStreamer are left out.
RUN apt-get update -y && \
    apt-get upgrade -y --no-install-recommends && \
    apt-get install -y --no-install-recommends ca-certificates wget xz-utils unzip && \
    apt-get install -y --no-install-recommends \
        libx11-6 libxext6 libxrender1 libxi6 libxrandr2 libxcursor1 libxcomposite1 libxfixes3 \
        libxinerama1 libxxf86vm1 libxkbcommon0 libgl1 libglu1-mesa libfreetype6 libfontconfig1 \
        libgnutls30 libunwind8 libudev1 libdbus-1-3 libkrb5-3 libgssapi-krb5-2 libpng16-16 \
        libssl3 zlib1g libstdc++6 \
        winbind xvfb xauth tzdata procps jq util-linux && \
    pkg="wine-${WINE_VERSION}-staging-tkg-amd64-wow64" && \
    wget -qO "/tmp/${pkg}.tar.xz" \
      "https://github.com/Kron4ek/Wine-Builds/releases/download/${WINE_VERSION}/${pkg}.tar.xz" && \
    echo "${WINE_TKG_SHA256}  /tmp/${pkg}.tar.xz" | sha256sum -c - && \
    tar -xJf "/tmp/${pkg}.tar.xz" -C /opt && mv "/opt/${pkg}" /opt/wine && rm "/tmp/${pkg}.tar.xz" && \
    test -x /opt/wine/bin/wine && \
    wget -qO /tmp/dd.zip \
      "https://github.com/SteamRE/DepotDownloader/releases/download/DepotDownloader_${DEPOT_DOWNLOADER_VERSION}/DepotDownloader-linux-x64.zip" && \
    echo "${DEPOT_DOWNLOADER_SHA256}  /tmp/dd.zip" | sha256sum -c - && \
    mkdir -p /depotdownloader && unzip -q /tmp/dd.zip -d /depotdownloader && rm /tmp/dd.zip && \
    chmod 0755 /depotdownloader/DepotDownloader && \
    apt-get remove -y --purge wget xz-utils unzip && \
    apt-get autoremove -y && apt-get clean && \
    rm -rf /var/lib/apt/lists/* && \
    useradd -m -s /bin/bash -u 1000 steam && \
    mkdir -p /home/steam/server /home/steam/server-files /home/steam/.flux /var/log/flux && \
    chown steam:steam /home/steam/server-files /home/steam/.flux

COPY --from=windroseplus /out/pwsh /opt/pwsh
COPY --from=windroseplus /out/wp /opt/windroseplus
COPY scripts/flux-lib.sh scripts/flux-wp.sh scripts/flux-entrypoint.sh scripts/flux-scheduler.sh scripts/flux-windrose /opt/flux/
# /home/steam/server/init.sh is the stock image's entrypoint. A Flux spec made for it may wrap it
# (`commands`), and a spec keeps its commands when only the repotag changes, so the name stays.
RUN chmod 0755 /opt/flux/* && \
    ln -s /opt/flux/flux-windrose /usr/local/bin/flux-windrose && \
    ln -s /opt/flux/flux-entrypoint.sh /home/steam/server/init.sh && \
    ln -s /opt/flux/flux-entrypoint.sh /entrypoint.sh

# Wine's fixme: lines are noise; its err: lines go to /var/log/flux/wine.log, never the container log.
# WINEFSYNC needs futex_waitv (Linux 5.16+, allowed by Docker's default seccomp profile); where it
# is missing Wine falls back to esync, and only then to wineserver. Proof that it is on: a
# /dev/shm/wine-*-fsync file in the container. The Wine prefix is NOT baked in (Wine copies its
# DLLs into it, 1.4 GB on every node's pull); the supervisor creates it on the first start.
ENV PATH=/opt/wine/bin:${PATH} \
    HOME=/home/steam \
    WINEPREFIX=/home/steam/.wine \
    WINEARCH=win64 \
    WINEDLLOVERRIDES="mscoree,mshtml=;dwmapi=n,b" \
    WINEFSYNC=1 \
    WINEESYNC=1 \
    WINEDEBUG=fixme-all \
    DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
    UPDATE_ON_START=true \
    POWERSHELL_TELEMETRY_OPTOUT=1 \
    POWERSHELL_UPDATECHECK=Off \
    FLUX_IMAGE_VERSION=${FLUX_IMAGE_VERSION} \
    FLUX_WINE_VERSION=${WINE_VERSION}

VOLUME ["/home/steam/server-files"]
WORKDIR /home/steam/server

# A first start downloads about 2.9 GB and creates the Wine prefix, so the grace is generous.
# FluxOS does not act on health; this is for anyone running the image by hand.
HEALTHCHECK --interval=60s --timeout=10s --start-period=20m --retries=3 \
    CMD pgrep -f "^[^ ]*WindroseServer-Win64-Shipping.exe( |\$)" >/dev/null || exit 1

CMD ["/opt/flux/flux-entrypoint.sh"]
