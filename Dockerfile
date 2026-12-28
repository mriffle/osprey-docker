# Osprey, the DIA search engine of ProteoWizard (pwiz_tools/Osprey), built from source for
# Linux and run natively on .NET (no Wine). See README.md.
#
# Two images come from this file:
#   docker build .                the CPU image (also --target cpu)
#   docker build --target gpu .   the CPU image plus the NVIDIA CUDA runtime, about 6 GB more

# The pwiz commit to build. A newer one: see "Updating to a newer pwiz commit" in README.md.
ARG PWIZ_COMMIT=289621bb9934aac1d03c97b6dcb3e8f12e325872

# ---- build ----------------------------------------------------------------------------------
# The SDK image has git and pwsh, which the build needs: pwiz's VendorPinsGenerator reads git,
# and Osprey's Directory.Build.targets stamps the version (its last number is the day of the commit's
# year: 26.1.2.361) and the commit hash with pwsh from git. Without them the last number is 0.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build

ARG PWIZ_COMMIT

ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1 \
    DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1

# Only the commit itself (depth 1) and only the files Osprey's build reads (sparse; the blobs of
# the rest of pwiz, including about 240 MB of vendor test data, are never downloaded).
WORKDIR /src/pwiz
RUN git init -q . \
    && git remote add origin https://github.com/ProteoWizard/pwiz.git \
    && git sparse-checkout init --no-cone \
    && printf '%s\n' \
        '/*' \
        '!/*/' \
        '/build/' \
        '/libraries/' \
        '/vendor-archives/' \
        '/pwiz/' \
        '!/pwiz/**/*_Test.data*' \
        '/pwiz_tools/Directory.Build.props' \
        '/pwiz_tools/Directory.Build.targets' \
        '/pwiz_tools/Osprey/' \
        '/pwiz_tools/CarafeSharp/' \
        '/pwiz_tools/Shared/CommonUtil/' \
        '/pwiz_tools/Shared/ProteowizardWrapper/' \
        '/pwiz_tools/Shared/ProteowizardWrapper.PwizSharp/' \
        '/pwiz_tools/Shared/BiblioSpec/' \
        '/pwiz_tools/Shared/Lib/' \
       | git sparse-checkout set --no-cone --stdin \
    && git fetch -q --depth 1 --filter=blob:none origin "${PWIZ_COMMIT}" \
    && git checkout -q FETCH_HEAD \
    && git log -1 --format='pwiz commit %H, committed %cs'

# Self-contained linux-x64, as pwiz_tools/Osprey/package.ps1 publishes it.
#   IAgreeToVendorLicenses=true  reads Thermo .raw natively (and Bruker/Waters, which Osprey
#                                 does not need); the vendor EULAs are copied beside the program.
#   PwizWarningsAsErrors=false   pwiz-sharp's warnings stay warnings, as on pwiz's own CI.
#   LibTorchPackageSetId=        skips restoring the CUDA libtorch packages (several GB), which
#                                 serve only --install-cuda-runtime (see the cuda stage). The CPU
#                                 libtorch in torch/cpu, which --fasta predicts with, is unaffected.
RUN dotnet publish pwiz_tools/Osprey/Osprey/Osprey.csproj \
        -c Release -f net10.0 -r linux-x64 --self-contained true \
        -p:PublishSingleFile=false -p:Platform=x64 \
        -p:IAgreeToVendorLicenses=true \
        -p:PwizWarningsAsErrors=false \
        -p:LibTorchPackageSetId= \
        -o /opt/osprey \
    && find /opt/osprey -name '*.pdb' -delete \
    && cp LICENSE /opt/osprey/LICENSE \
    && cp pwiz/data/vendor_readers/*/EULA.*.txt /opt/osprey/ \
    && mkdir -p /opt/osprey/Documentation \
    && cp pwiz_tools/Osprey/Documentation/Help/en/CommandLine.html \
          pwiz_tools/Osprey/Osprey-workflow.html /opt/osprey/Documentation/

# The build must have stamped the version and must hold the Thermo reader; stop here otherwise.
RUN version="$(/opt/osprey/Osprey --version 2>&1)" \
    && echo "${version}" \
    && echo "${version}" | grep -Eq '^Osprey v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ \([0-9a-f]+\)$' \
    && ! echo "${version}" | grep -Eq 'v[0-9]+\.[0-9]+\.[0-9]+\.0 |dirty' \
    && test -f /opt/osprey/ThermoFisher.CommonCore.RawFileReader.dll \
    && test -f /opt/osprey/EULA.Thermo.txt \
    && test -d /opt/osprey/torch/cpu \
    && ! ls /opt/osprey/torch/*.packages.txt 2>/dev/null

# ---- cuda: the NVIDIA runtime of the GPU image ------------------------------------------------
# Osprey loads its CUDA libtorch from a folder that `--install-cuda-runtime` fills from nuget.org.
# It checks each package against a list of hashes that pwiz's build writes from the restored
# packages, so they are restored here once to write that list. Not part of the CPU image's build.
FROM build AS cuda

RUN dotnet restore pwiz_tools/Osprey/Osprey/Osprey.csproj -r linux-x64 \
        -p:Platform=x64 -p:IAgreeToVendorLicenses=true \
    && dotnet msbuild pwiz_tools/Osprey/Osprey/Osprey.csproj -t:WriteLibTorchPackageSet \
        -p:Configuration=Release -p:TargetFramework=net10.0 -p:RuntimeIdentifier=linux-x64 \
        -p:Platform=x64 -p:IAgreeToVendorLicenses=true \
    && list="$(find pwiz_tools/Osprey/Osprey/obj -name 'libtorch-cuda-*.packages.txt')" \
    && test -s "${list}" \
    && cp "${list}" /opt/osprey/torch/ \
    && rm -rf /root/.nuget/packages/libtorch-cuda-* \
    && /opt/osprey/Osprey --install-cuda-runtime --torch-runtimes /opt/osprey-cuda \
    && test -f /opt/osprey-cuda/libtorch-cuda-*/libtorch-runtime.txt

# ---- runtime: the CPU image -------------------------------------------------------------------
# runtime-deps: the native libraries a self-contained .NET program needs, ICU included (the
# Thermo reader needs a real culture, so globalization must not be invariant). Ubuntu 24.04.
FROM mcr.microsoft.com/dotnet/runtime-deps:10.0 AS cpu

ARG PWIZ_COMMIT

# procps: Nextflow measures a task with `ps`. bash, which Nextflow runs task scripts with, is
# in the base image.
RUN apt-get update \
    && apt-get install -y --no-install-recommends procps \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build /opt/osprey /opt/osprey
RUN ln -s /opt/osprey/Osprey /usr/local/bin/osprey \
    && ln -s /opt/osprey/Osprey /usr/local/bin/Osprey

# No OSPREY_* variable is set here: Osprey refuses one it does not know, and the rest are
# developer switches.
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1

LABEL org.opencontainers.image.title="osprey" \
      org.opencontainers.image.description="Osprey DIA search engine (ProteoWizard), built for Linux; reads mzML and Thermo .raw" \
      org.opencontainers.image.source="https://github.com/mriffle/osprey-docker" \
      org.opencontainers.image.licenses="Apache-2.0 AND LicenseRef-Thermo-RawFileReader-EULA" \
      org.proteowizard.pwiz.commit="${PWIZ_COMMIT}" \
      vendor-licenses="This image contains the Thermo Fisher RawFileReader, Bruker and Waters libraries under their own licenses (/opt/osprey/EULA.*.txt). By using it you agree to them."

CMD ["osprey", "--help"]

# ---- the GPU image ----------------------------------------------------------------------------
# The CPU image, the same Osprey files included, plus the CUDA runtime and its package list.
# Osprey uses it when it is given `--torch-runtimes /opt/osprey-cuda` and --device auto or gpu.
FROM cpu AS gpu

COPY --from=cuda /opt/osprey-cuda /opt/osprey-cuda
COPY --from=cuda /opt/osprey/torch/*.packages.txt /opt/osprey/torch/

LABEL org.opencontainers.image.description="Osprey DIA search engine (ProteoWizard), built for Linux; reads mzML and Thermo .raw; with the NVIDIA CUDA runtime for library prediction on a GPU"

# ---- what `docker build .` makes ---------------------------------------------------------------
FROM cpu
