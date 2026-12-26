#!/bin/bash
set -euo pipefail

player=$1
full=$2
excerpt=$3
formats=$4
root=$5

expect_rejection() {
    local report=$1
    local expected=$2
    local status=0
    mkdir -p "${report}/state"
    "${player}" "${full}" "${excerpt}" "${report}" "${report}/state" > "${report}/output" 2>&1 || status=$?
    local result
    result="$(cat "${report}/output")"
    if [[ "${status}" != 1 || "${result}" != "FAIL: ${expected} "* || "${result}" == *$'\n'* ]]; then
        cat "${report}/output" >&2
        printf 'Expected fixture rejection for %s\n' "${expected}" >&2
        exit 1
    fi
}

mkdir -p "${root}/missing-high/media/formats" "${root}/missing-stereo/media/formats" "${root}/wrong-rate/media/formats"
cp "${formats}/Stereo.wav" "${root}/missing-high/media/formats/"
cp "${formats}/High-rate.flac" "${root}/missing-stereo/media/formats/"
cp "${formats}/Stereo.wav" "${root}/wrong-rate/media/formats/"
cp "${excerpt}" "${root}/wrong-rate/media/formats/High-rate.flac"
expect_rejection "${root}/missing-high" High-rate.flac
expect_rejection "${root}/missing-stereo" Stereo.wav
expect_rejection "${root}/missing-directory" formats
expect_rejection "${root}/wrong-rate" High-rate.flac
if [[ -n "${MUZIKA_TEST_RUN:-}" ]]; then
    set -C
    printf '%s' "${MUZIKA_TEST_RUN##*/}" > "${MUZIKA_TEST_RUN}/Fixtures"
fi
