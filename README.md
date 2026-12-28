# osprey-docker

A Linux container image of [Osprey](https://github.com/ProteoWizard/pwiz/tree/master/pwiz_tools/Osprey),
the peptide-centric DIA search engine of ProteoWizard, for the
[nf-skyline-dia-ms](https://github.com/mriffle/nf-skyline-dia-ms) workflow and anyone else who
wants to run it on Linux.

```bash
docker run --rm -v "$PWD:$PWD" -w "$PWD" quay.io/protio/osprey:26.1.2.361 \
    osprey -i run1.raw run2.raw --fasta human.fasta -o results.blib --threads 8
```

- Osprey is C# on .NET 10. It runs natively: no Wine, no Windows.
- It reads **mzML** (centroided) and **Thermo `.raw`** directly. Other vendor formats: convert
  to centroided mzML first.
- `--fasta` predicts the spectral library in the process, on the CPU (AlphaPeptDeep and
  Chronologer through libtorch). A second image, with `-gpu` after the tag, can also predict on
  an NVIDIA GPU; see [The GPU image](#the-gpu-image).
- The command is `osprey` (also `Osprey`). The image has no entrypoint, and has `bash` and `ps`,
  so Nextflow can run it as it runs any image, as any user.
- The image tag is the Osprey version (`osprey --version` prints `Osprey v26.1.2.361 (289621bb99)`).

Osprey's own documentation is in the image under `/opt/osprey/Documentation/` and in the pwiz
repository: `pwiz_tools/Osprey/README.md` and `pwiz_tools/Osprey/docs/`. `osprey --help` prints
every option.

## The GPU image

`quay.io/protio/osprey:26.1.2.361-gpu` is the CPU image, with the same Osprey files, plus
NVIDIA's CUDA 12.8 build of libtorch in `/opt/osprey-cuda`. That makes it 6.9 GB (4.3 GB to
download) where the CPU image is 0.8 GB (0.3 GB), which is why there are two. Only library
prediction and the tuning of the prediction models use a GPU; the search does not.

```bash
docker run --rm --gpus all -v "$PWD:$PWD" -w "$PWD" quay.io/protio/osprey:26.1.2.361-gpu \
    osprey --task PredictLibrary --fasta human.fasta -o human.blib \
    --device auto --torch-runtimes /opt/osprey-cuda --threads 16
```

- **`--torch-runtimes /opt/osprey-cuda` is needed.** Osprey otherwise looks for the CUDA runtime
  in the user's home directory and predicts on the CPU.
- `--device auto` uses the GPU if it can and the CPU if it cannot; the log says
  `Predicting on the GPU (...)` or `Predicting on the CPU`. `--device gpu` stops and says why
  when there is no GPU it can use.
- The host needs an NVIDIA driver for CUDA 12.8 (release 570 or later), a GPU of compute
  capability 7.0 or later, and the NVIDIA Container Toolkit.
- The steps of one search can be divided between the two images of one version.
- *Measured* (2026-12-16, RTX 4090, 16 CPUs): the library of the human Swiss-Prot FASTA, 4.49
  million precursors, in 10 minutes on the GPU and 20 on the CPUs. The models ran about 5 times as
  fast; writing the library, on the CPU, then took most of the time.

## Running it from Nextflow (or any workflow engine that stages files as symlinks)

Nextflow stages inputs as symbolic links. Osprey follows them: since pwiz `2e9fd50`
(26.1.1.348) the library, its cache and the intermediate files one task hands the next are
identified by the file behind the link (pwiz #5142, #5151), so they can be staged as Nextflow
stages them. Tested with the image of that version (2026-12-14), and the first point with this
one (2026-12-28):

- **Thermo `.raw` files can be read through a symlink** since pwiz `5b6212f` (#5143), which
  this image has: a linked `.raw` file was read under the link's name, where 26.1.1.348 stopped
  with "Thermo RAW file reports IsError" and had to be given the resolved path
  (`-i "$(readlink -f run.raw)"`). Symlinked mzML files were always fine.
- Pass `--threads ${task.cpus}` and set `DOTNET_PROCESSOR_COUNT` to the same number: Osprey and
  .NET otherwise plan for every processor the container sees, which under Docker's default
  `--cpu-shares` is all of the host's.
- `--resolution auto` measures the first input; give `--resolution hram` (or `unit`) so every
  task of a split run is configured the same without measuring.

Library prediction (`--fasta`, `--task PredictLibrary`) no longer crashes in libtorch on large
libraries (pwiz #5145) and needs no garbage-collector settings: the human Swiss-Prot FASTA
(4.49 million precursors) predicted at a peak of 9.6 GB on 16 threads.

## Vendor licenses

The image is built with `-p:IAgreeToVendorLicenses=true`, so it contains vendor libraries that
are not open source: **Thermo Fisher's RawFileReader** (which reads `.raw` files), and, because
the build brings them along, Bruker's and Waters' Linux readers. Each is under its own license;
the texts are in the image as `/opt/osprey/EULA.*.txt`.

> RawFileReader reading tool. Copyright © 2016 by Thermo Fisher Scientific, Inc. All rights reserved.

By using this image you agree to those licenses. Among other things, the Thermo license allows
RawFileReader to be redistributed only together with other software, does not allow you to
redistribute it on its own, and does not allow commercial use without Thermo's consent. Read
`/opt/osprey/EULA.Thermo.txt` before you use the image:

```bash
docker run --rm quay.io/protio/osprey:26.1.2.361 cat /opt/osprey/EULA.Thermo.txt
```

Osprey and ProteoWizard are under the Apache License 2.0 (`/opt/osprey/LICENSE`); the
AlphaPeptDeep and Chronologer models and libtorch have their licenses beside them
(`/opt/osprey/models/*/LICENSE.txt`, `/opt/osprey/torch/cpu/LICENSE-LIBTORCH.txt`). This
repository is under the Apache License 2.0 too.

## How it is built

`Dockerfile`. `docker build .` makes the CPU image, in two stages:

1. **Build**, on `mcr.microsoft.com/dotnet/sdk:10.0`, which has the `git` and `pwsh` the build
   needs. It fetches only the pinned pwiz commit (`ARG PWIZ_COMMIT`), depth 1, and only the parts
   of the tree Osprey's build reads (a sparse checkout). Then, as pwiz's
   `pwiz_tools/Osprey/package.ps1` does:

   ```
   dotnet publish pwiz_tools/Osprey/Osprey/Osprey.csproj -c Release -f net10.0 -r linux-x64
       --self-contained true -p:PublishSingleFile=false -p:Platform=x64
       -p:IAgreeToVendorLicenses=true -p:PwizWarningsAsErrors=false -p:LibTorchPackageSetId=
   ```

   - The build stamps the version itself, from the commit's date and hash, with `pwsh` and
     `git`; the Dockerfile stops if the result is unstamped (a version that ends in `.0`).
   - `-p:LibTorchPackageSetId=` keeps the build from restoring the CUDA libtorch packages
     (several GB) that serve only `--install-cuda-runtime`. The CPU libtorch is unaffected.
   - The `.pdb` files are deleted; pwiz's `LICENSE`, the vendor EULAs and Osprey's HTML help
     are copied beside the program.
2. **Runtime**, on `mcr.microsoft.com/dotnet/runtime-deps:10.0` (Ubuntu 24.04, with ICU, which
   the Thermo reader needs), plus `procps`. Osprey is in `/opt/osprey`, with `osprey` and
   `Osprey` in `/usr/local/bin`.

The image is about 815 MB, most of it libtorch (475 MB). The build takes a few minutes.

`docker build --target gpu .` makes the GPU image, with one more stage before it: **cuda** restores
the CUDA packages, has pwiz's build write the list of their hashes, and runs Osprey's own
`--install-cuda-runtime`, which downloads the packages and checks them against the list. The GPU
image is the CPU image plus that runtime and list. This takes a few minutes more, downloads about
4 GB twice, and needs some 20 GB of disk (estimated).

```bash
docker build -t osprey:dev .
tests/smoke.sh osprey:dev                 # or: tests/smoke.sh osprey:dev 26.1.2.361
docker build --target gpu -t osprey:dev-gpu .
SMOKE_GPU=1 tests/smoke.sh osprey:dev-gpu # without SMOKE_GPU=1 on a machine with no GPU
```

`tests/smoke.sh` runs the image as Nextflow does (an unknown user, a HOME it cannot write, a
mounted work directory) and checks the version, the help, `bash` and `ps`, that there is no
entrypoint, the license files, and a CPU library prediction from a two-protein FASTA. It does
not search: no MS data file is small enough to keep here. For the GPU image it also checks the
CUDA runtime and the fallback to the CPU, and with `SMOKE_GPU=1` a prediction on the GPU. CI runs
it on both images on every push, without a GPU: **run it with `SMOKE_GPU=1` on a machine that has
one before a release.**

## Updating to a newer pwiz commit

1. Pick a pwiz `master` commit that changes Osprey (or anything it builds from).
2. Set `ARG PWIZ_COMMIT` at the top of the `Dockerfile` to its full hash. A one-off build can
   pass `--build-arg PWIZ_COMMIT=<sha>` instead.
3. Build and run the smoke tests. The last number of the version is the day of the year of
   the commit's date (26.1.2.361 is 2026-12-27; the numbers before it are pwiz's version line,
   which was 26.1.1 until 2026-12-26), so `osprey --version` tells you the tag to use. Two
   commits of one day have the same version: don't publish the second.
4. If the build fails, compare with pwiz's own Linux build, `pwiz_tools/Osprey/tcbuild.sh` and
   `package.ps1`. Likely causes: a new project outside the sparse checkout (add its folder to
   the list in the `Dockerfile`), a new SDK version in `global.json`, or a change in
   `pwiz_tools/CarafeSharp/LibTorchRuntimeLayout.targets` (the Dockerfile checks that no CUDA
   package list is in the CPU image, and its cuda stage relies on the target
   `WriteLibTorchPackageSet`).
5. Commit, then release (below).

Osprey's outputs carry its version, and its intermediate files are only accepted by the same
version, so every task of one search must use the same version (the CPU and the GPU image of one
release count as the same).

## Releasing

Publish a GitHub release whose tag is `v` and the Osprey version: `v26.1.2.361`. The release
workflow builds both images, runs the smoke tests, checks that the Osprey in them is that version,
and pushes `quay.io/protio/osprey:26.1.2.361` and `quay.io/protio/osprey:26.1.2.361-gpu`. For a new image of an Osprey version that is
already published (a change to the Dockerfile only), use `v26.1.2.361-1`, `-2`, ...; the
workflow never overwrites a tag on quay.io.

The workflow needs the repository secrets `QUAY_USERNAME` and `QUAY_PASSWORD` (a quay.io robot
account that may write to `quay.io/protio/osprey`).
