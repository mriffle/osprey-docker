#!/usr/bin/env bash
# Smoke tests of a built image, as CI and the release workflow run them:
#
#   tests/smoke.sh IMAGE [EXPECTED_VERSION]
#
# Runs the container as Nextflow does: as a user the image does not know, with a HOME it cannot
# write, in a bind-mounted work directory, through `bash -c`. Checks the version, the help, the
# tools Nextflow needs, and a CPU library prediction from a two-protein FASTA (libtorch,
# AlphaPeptDeep and Chronologer). There is no search here: no MS data file is small enough to
# keep in the repository. Needs Docker and python3 (for sqlite3) on the host.
#
# The GPU image is recognised by its CUDA runtime (/opt/osprey-cuda) and tested further: without
# a GPU Osprey must fall back to the CPU with --device auto and say why not with --device gpu.
# With SMOKE_GPU=1 a library is also predicted on the GPU, which needs an NVIDIA GPU that Docker
# can use; CI has none.
#
# SMOKE_WORKDIR names the directory to work in (it must be visible to the Docker daemon);
# default: a new temporary directory, removed at the end.

set -euo pipefail

image="${1:?usage: tests/smoke.sh IMAGE [EXPECTED_VERSION]}"
expected_version="${2:-}"

if [ -n "${SMOKE_WORKDIR:-}" ]; then
    work="${SMOKE_WORKDIR}"
    mkdir -p "${work}"
else
    work="$(mktemp -d)"
    trap 'rm -rf "${work}"' EXIT
fi
work="$(cd "${work}" && pwd)"
chmod 777 "${work}"

# As Nextflow runs a task: an unknown uid, no writable home, the work directory mounted at its
# own path and made the working directory.
run() {
    docker run --rm -u 54321:54321 -e HOME=/nonexistent \
        -v "${work}:${work}" -w "${work}" "${image}" "$@"
}

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

echo "== version"
version_line="$(run osprey --version 2>&1)"
echo "${version_line}"
[[ "${version_line}" =~ ^Osprey\ v([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\ \(([0-9a-f]+)\)$ ]] \
    || fail "unexpected --version output"
version="${BASH_REMATCH[1]}"
[[ "${version}" != *.0 ]] || fail "the version was not stamped (${version})"
if [ -n "${expected_version}" ] && [ "${version}" != "${expected_version}" ]; then
    fail "the image is Osprey ${version}, expected ${expected_version}"
fi
[ "$(run Osprey --version 2>&1)" = "${version_line}" ] || fail "Osprey and osprey differ"

echo "== help"
run osprey --help > "${work}/help.txt" || fail "--help failed"
grep -q 'USAGE: Osprey' "${work}/help.txt" || fail "--help has no USAGE line"

echo "== what Nextflow needs: bash, ps, no entrypoint"
run bash -c 'ps -o pid,comm > /dev/null && command -v osprey' || fail "bash or ps missing"
entrypoint="$(docker image inspect --format '{{json .Config.Entrypoint}}' "${image}")"
[ "${entrypoint}" = "null" ] || [ "${entrypoint}" = "[]" ] || fail "the image has an entrypoint: ${entrypoint}"

echo "== the vendor licenses are in the image"
run bash -c 'ls /opt/osprey/EULA.Thermo.txt /opt/osprey/LICENSE' > /dev/null || fail "license files missing"

echo "== CPU library prediction from a FASTA"
cat > "${work}/tiny.fasta" <<'EOF'
>sp|P02768|ALBU_HUMAN Albumin OS=Homo sapiens OX=9606 GN=ALB PE=1 SV=2
MKWVTFISLLFLFSSAYSRGVFRRDAHKSEVAHRFKDLGEENFKALVLIAFAQYLQQCPFEDHVKLVNEVTEFAKTCVADESAENCDKSLHTLFGDKLCTVATLRETYGEMADCCAKQEPERNECFLQHKDDNPNLPRLVRPEVDVMCTAFHDNEETFLKKYLYEIARRHPYFYAPELLFFAKRYKAAFTECCQAADKAACLLPKLDELRDEGKASSAKQRLKCASLQKFGERAFKAWAVARLSQRFPKAEFAEVSKLVTDLTKVHTECCHGDLLECADDRADLAKYICENQDSISSKLKECCEKPLLEKSHCIAEVENDEMPADLPSLAADFVESKDVCKNYAEAKDVFLGMFLYEYARRHPDYSVVLLLRLAKTYETTLEKCCAAADPHECYAKVFDEFKPLVEEPQNLIKQNCELFEQLGEYKFQNALLVRYTKKVPQVSTPTLVEVSRNLGKVGSKCCKHPEAKRMPCAEDYLSVVLNQLCVLHEKTPVSDRVTKCCTESLVNRRPCFSALEVDETYVPKEFNAETFTFHADICTLSEKERQIKKQTALVELVKHKPKATKEQLKAVMDDFAAFVEKCCKADDKETCFAEEGKKLVAASQAALGL
>sp|P68871|HBB_HUMAN Hemoglobin subunit beta OS=Homo sapiens OX=9606 GN=HBB PE=1 SV=2
MVHLTPEEKSAVTALWGKVNVDEVGGEALGRLLVVYPWTQRFFESFGDLSTPDAVMGNPKVKAHGKKVLGAFSDGLAHLDNLKGTFATLSELHCDKLHVDPENFRLLGNVLVCVLAHHFGKEFTPPVQAAYQKVVAGVANALAHKYH
EOF
run bash -c 'osprey --task PredictLibrary --fasta tiny.fasta -o tiny.blib --device cpu --threads 2' \
    > "${work}/predict.log" 2>&1 || { cat "${work}/predict.log"; fail "library prediction failed"; }
[ -s "${work}/tiny.predicted.blib" ] || { cat "${work}/predict.log"; fail "no tiny.predicted.blib"; }
python3 - "${work}/tiny.predicted.blib" <<'EOF'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
n = con.execute("SELECT COUNT(*) FROM RefSpectra").fetchone()[0]
peaks = con.execute("SELECT COUNT(*) FROM RefSpectraPeaks").fetchone()[0]
decoys = con.execute("SELECT COUNT(*) FROM DecoyPairs").fetchone()[0]
# Charge states of a peptide share its predicted retention time.
rts = con.execute("SELECT COUNT(DISTINCT retentionTime) FROM RefSpectra").fetchone()[0]
print(f"{n} precursors, {peaks} with peaks, {decoys} in decoy pairs, {rts} retention times")
if n < 100 or peaks != n or decoys != n or rts < n // 5:
    sys.exit("FAIL: the predicted library is not what a prediction makes")
EOF

cuda=/opt/osprey-cuda
if run test -d "${cuda}"; then
    echo "== GPU image: the CUDA runtime is complete"
    run bash -c "ls ${cuda}/libtorch-cuda-*/libtorch-runtime.txt ${cuda}/libtorch-cuda-*/libtorch_cuda.so" > /dev/null \
        || fail "the CUDA runtime is not installed in ${cuda}"
    run bash -c 'ls /opt/osprey/torch/libtorch-cuda-*.packages.txt' > /dev/null \
        || fail "the CUDA runtime's package list is missing: Osprey would not look for the runtime"

    echo "== GPU image, no GPU: --device auto predicts on the CPU, --device gpu says why it cannot"
    run osprey --task PredictLibrary --fasta tiny.fasta -o auto.blib --device auto --torch-runtimes "${cuda}" --threads 2 \
        > "${work}/auto.log" 2>&1 || { cat "${work}/auto.log"; fail "--device auto failed without a GPU"; }
    grep -q 'Predicting on the CPU' "${work}/auto.log" || fail "--device auto did not report the CPU"
    if run osprey --task PredictLibrary --fasta tiny.fasta -o gpu.blib --device gpu --torch-runtimes "${cuda}" \
        > "${work}/gpu.log" 2>&1; then
        fail "--device gpu did not fail without a GPU"
    fi
    # The workflow reads this sentence and the two 'Predicting on the' lines.
    grep -q 'asks for the GPU, but ' "${work}/gpu.log" || { cat "${work}/gpu.log"; fail "--device gpu gave no reason"; }

    if [ "${SMOKE_GPU:-}" = 1 ]; then
        echo "== GPU image, with a GPU"
        docker run --rm --gpus all -u 54321:54321 -e HOME=/nonexistent -v "${work}:${work}" -w "${work}" "${image}" \
            osprey --task PredictLibrary --fasta tiny.fasta -o gpu.blib --device auto --torch-runtimes "${cuda}" --threads 2 \
            > "${work}/gpu.log" 2>&1 || { cat "${work}/gpu.log"; fail "the prediction on the GPU failed"; }
        grep 'Predicting on the GPU' "${work}/gpu.log" || { cat "${work}/gpu.log"; fail "the GPU was not used"; }
        [ -s "${work}/gpu.predicted.blib" ] || fail "no gpu.predicted.blib"
    fi
else
    echo "== CPU image: no CUDA package list"
    ! run bash -c 'ls /opt/osprey/torch/*.packages.txt' > /dev/null 2>&1 \
        || fail "the CPU image lists CUDA packages it does not have"
fi

echo "OK: Osprey ${version}"
