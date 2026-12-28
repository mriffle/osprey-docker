# CLAUDE.md

Guidance for Claude Code when working in this repository.

## What this is

The Dockerfile, smoke tests and GitHub workflows that build and publish
`quay.io/protio/osprey`: Osprey, the DIA search engine of ProteoWizard
(`pwiz_tools/Osprey` in github.com/ProteoWizard/pwiz), built from source for Linux and run
natively on .NET 10. No Osprey code lives here. `README.md` says how the image is built, how
to move it to a newer pwiz commit, and how to release; read it first.

It sits in an umbrella directory beside the `nf-skyline-dia-ms` workflow, which runs the image.
Each is its own git repository.

## Rules

- **No Wine, ever.** Osprey is managed .NET and reads Thermo `.raw` natively.
- **The image tag is the Osprey version** that `osprey --version` prints (26.1.2.361), the
  release tag is `v` and that version, and a published tag is never overwritten (an image-only
  change gets `-1`, `-2`, ...). Osprey only accepts intermediate files written by the same
  version, so a version must mean one build.
- **One pwiz commit, in one place**: `ARG PWIZ_COMMIT` at the top of the `Dockerfile`.
- **Nextflow runs the image**: no `ENTRYPOINT`; `bash` and `ps` present; it must run as any
  uid with an unwritable `HOME`, from any working directory. `tests/smoke.sh` checks this.
- **No `OSPREY_*` variable in the image**: Osprey refuses one it does not know, and the
  known ones are developer switches. Do not set `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT`: the
  Thermo reader needs ICU.
- **Vendor licenses**: the image is built with `-p:IAgreeToVendorLicenses=true` and must keep
  the EULA files in `/opt/osprey` and the notice in `README.md`.
- The CPU library prediction (`--fasta`) must keep working: the smoke test predicts a library.
- **Two images of one build**: the CPU image (`--target cpu`, the default) and the GPU image
  (`--target gpu`, tag `<version>-gpu`), which is the CPU image plus the CUDA runtime in
  `/opt/osprey-cuda`. Keep them so: the workflow mixes both in one search. Nothing of CUDA goes into
  the CPU image. The workflow names `/opt/osprey-cuda` and reads two of Osprey's messages
  (`Predicting on the GPU`, `asks for the GPU, but`); the smoke test checks all three.

## Commands

```bash
docker build -t osprey:dev .                       # a few minutes
tests/smoke.sh osprey:dev [EXPECTED_VERSION]       # under a minute
docker build --target gpu -t osprey:dev-gpu .      # a few minutes more, some 20 GB of disk
SMOKE_GPU=1 tests/smoke.sh osprey:dev-gpu          # leave out SMOKE_GPU=1 without a GPU
```

`tests/smoke.sh` needs Docker and `python3`. Its work directory must be visible to the Docker
daemon: when Docker runs on another host than the shell (a sandbox), set `SMOKE_WORKDIR` to a
directory that both see.

Workflows: `.github/workflows/ci.yml` (every push: build, smoke tests) and `release.yml` (a
published release: build, smoke tests including the version, push to quay.io with the secrets
`QUAY_USERNAME` and `QUAY_PASSWORD`). Neither can be run locally; keep them simple.
