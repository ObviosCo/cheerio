#!/bin/bash
#
# Downloads the models Cheerio bundles for telling speakers apart.
#
# Run once after cloning:
#     ./Scripts/fetch-models.sh
#
# The models are not committed — they're ~108 MB, which would bloat every clone of
# the repo forever. They ARE bundled into the built app: nothing may need the network
# while recording or processing a meeting, so they must already be on disk. This
# script is the build-time half of that arrangement.
#
# Both are CC BY 4.0 and converted to Core ML by FluidInference. Redistribution is
# fine as long as the attribution in THIRD-PARTY-NOTICES.md travels with them (the
# app bundles it).
#
#   Sortformer v2.1 (NVIDIA), 6-bit palettized: who spoke when.
#     https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml
#   Community-1's voice model (pyannote, WeSpeaker), in two halves: whose voice it is.
#     https://huggingface.co/FluidInference/speaker-diarization-coreml
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST_ROOT="${SCRIPT_DIR}/../Cheerio/Resources/Models"

checksum_of() {
    shasum -a 256 "$1" | cut -d' ' -f1
}

# fetch_model NAME SIZE URL, with a manifest on stdin: sha256  relative-path.
# The checksums are pinned so a changed upstream file is a hard failure rather
# than a silently different model.
fetch_model() {
    local name="$1" size="$2" source="$3" dest="${DEST_ROOT}/$1"
    local manifest expected path actual intact failed
    manifest="$(cat)"

    # Already complete and intact? Then this is a no-op, so it's safe to run from a
    # build phase.
    if [ -d "$dest" ]; then
        intact=1
        while read -r expected path; do
            [ -n "$expected" ] || continue
            if [ ! -f "${dest}/${path}" ] || [ "$(checksum_of "${dest}/${path}")" != "$expected" ]; then
                intact=0
                break
            fi
        done <<< "$manifest"
        if [ "$intact" -eq 1 ]; then
            echo "✓ ${name} already present and verified"
            return
        fi
        echo "Existing ${name} is incomplete or modified — re-downloading"
        rm -rf "$dest"
    fi

    echo "Downloading ${name} (~${size})"
    mkdir -p "$dest"

    failed=0
    while read -r expected path; do
        [ -n "$expected" ] || continue
        mkdir -p "$(dirname "${dest}/${path}")"
        printf '  %s ... ' "$path"
        if ! curl -sSfL "${source}/${path}" -o "${dest}/${path}"; then
            echo "DOWNLOAD FAILED"
            failed=1
            break
        fi
        actual="$(checksum_of "${dest}/${path}")"
        if [ "$actual" != "$expected" ]; then
            echo "CHECKSUM MISMATCH"
            echo "      expected $expected"
            echo "      actual   $actual"
            failed=1
            break
        fi
        echo "ok"
    done <<< "$manifest"

    if [ "$failed" -ne 0 ]; then
        # Never leave a half-written model behind — a partial .mlmodelc fails at
        # runtime in a much more confusing way than a missing one.
        rm -rf "$dest"
        echo "✗ Download failed; ${name} was not left in ${DEST_ROOT}" >&2
        exit 1
    fi

    echo "✓ ${name} → ${dest}"
}

SORTFORMER="https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml/resolve/main/v3/palettized"
VOICE="https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/df2625ac79a7ac6b65ad868fee6d80f320da4232"

fetch_model Sortformer_v2.1.mlmodelc "93 MB" "${SORTFORMER}/Sortformer_v2.1.mlmodelc" <<'EOF'
2906b22a79f1d41870fbc9ed0348c9103b06a4794653b6bb0a609bfcd44217b9  analytics/coremldata.bin
96db957cd3c8bb35c1127b2405c360e0e5d2e3a7808b30692f1fb55fd6062719  coremldata.bin
5a8281049b2a65a3be541cfd9f949e84b8fe1c5251ce90e46da1626fed54e58a  model0/analytics/coremldata.bin
c392b563ce501ebe841e1ff7d8a4ff659ee72cdaa6784e16114739feaa37aecc  model0/coremldata.bin
f6b9b011973f566a8037664418abd87c3c878c2b5bcfaa86d4eceebcfba6b4df  model0/model.mil
88a98803e35186b1dfb41d7f748f7cee5093bb6efeb117f56953c17549792fa4  model0/weights/0-weight.bin
5a8281049b2a65a3be541cfd9f949e84b8fe1c5251ce90e46da1626fed54e58a  model1/analytics/coremldata.bin
93887e1d6f29e366d58f88efc4caa3b35e189a960db6f91bae3ea5721e3c825d  model1/coremldata.bin
9b14e85cb0bf274ab646242d9dfbe84ef61cc6956b4d0b203a3fbebc74b40383  model1/model.mil
ebc39adbaef1d895b0c6f432b5480425fecdfac139fb232ddb21d0dd76b923a8  model1/weights/1-weight.bin
EOF

fetch_model VoiceprintFilterbank.mlmodelc "2 MB" "${VOICE}/FBank.mlmodelc" <<'EOF'
0e8bd3a8b82ac123580989f490e4d9245127c535857630b543311268accc3f0a  analytics/coremldata.bin
57ac436bb0671cbb5527a339134d695f752eb77f7a18966b93c6835335595759  coremldata.bin
27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed  model.mil
9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36  weights/weight.bin
EOF

fetch_model VoiceprintEmbedding.mlmodelc "13 MB" "${VOICE}/Embedding.mlmodelc" <<'EOF'
8d6706436639b53830b4dbe8aaf9c9a843f7f582d63e16f3cb8bb7c6ccd58682  analytics/coremldata.bin
4a705bac27d151d9642f37609296042a15602a42253039e0921dc9e75da7e004  coremldata.bin
22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3  model.mil
99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b  weights/weight.bin
EOF
