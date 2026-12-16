#!/bin/bash
set -euo pipefail
exec >&2

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "${root}"
export PATH="/opt/homebrew/bin:${PATH}"
unset MYPYPATH MYPY_CONFIG_FILE SHELLCHECK_OPTS
export MYPY_CACHE_DIR="$1/mypy-cache"
wheels="${MUZIKA_WHEELS:-${root}/.build/checks}"
if [[ "${1:-}" == --prepare ]]; then
    python3.15 -Werror -I -m pip --isolated --disable-pip-version-check --no-cache-dir download \
        --require-hashes --only-binary=:all: --dest "${wheels}" -r Scripts/pip.lock -r Scripts/checks.lock
    exit 0
fi
if [[ ! -d "${wheels}" ]]; then
    printf '%s\n' 'Run bash Scripts/check-tools.sh --prepare to cache the pinned check tools.' >&2
    exit 1
fi
tools="${1:?Missing scratch directory}/tools"
mkdir -p "$1"
mkdir "${tools}"
python3.15 -Werror -I -m venv --without-pip "${tools}"
python3.15 -Werror -I -m pip --isolated --disable-pip-version-check --no-cache-dir install \
    --prefix "${tools}" --ignore-installed --no-index --no-compile --quiet --find-links "${wheels}" \
    --require-hashes --only-binary=:all: -r Scripts/pip.lock
"${tools}/bin/python3.15" -Werror -I -m pip --isolated --disable-pip-version-check --no-cache-dir install \
    --no-index --no-compile --quiet --find-links "${wheels}" --require-hashes --only-binary=:all: -r Scripts/checks.lock
"${tools}/bin/python3.15" -Werror -I -m pip --isolated --disable-pip-version-check --no-cache-dir check
"${tools}/bin/python3.15" -Werror -I -m mypy --version | grep '^mypy 2\.4\.1 '
"${tools}/bin/shellcheck" --version | grep '^version: 0\.12\.0$'

find "${root}" -type d \( -path "$1" -o -name .git -o -name .build -o -name .superpowers \) -prune -o \
    -type f \( -name '*.sh' -o -name '*.py' -o -name '*.pyi' \) -print0 > "$1/sources"
modules=()
scripts=()
while IFS= read -r -d '' file; do
    case "${file}" in
        *.sh) bash -n "${file}"; scripts+=("${file}") ;;
        *.py|*.pyi) modules+=("${file}") ;;
        *) exit 1 ;;
    esac
done < "$1/sources"
"${tools}/bin/shellcheck" --norc --enable=all --severity=style "${scripts[@]}"
printf '[mypy]\n' > "$1/mypy.ini"
"${tools}/bin/python3.15" -Werror -I -m mypy --config-file "$1/mypy.ini" \
    --xml-report "$1/report" \
    --strict --disallow-any-expr --disallow-any-explicit --disallow-any-decorated --disallow-any-unimported \
    --disallow-any-generics --disallow-subclassing-any --warn-unreachable --strict-equality-for-none \
    --strict-bytes --no-incremental --warn-unused-configs --disallow-redefinition \
    --enable-error-code explicit-override --enable-error-code mutable-override --enable-error-code redundant-self \
    --enable-error-code unimported-reveal --enable-error-code exhaustive-match \
    --enable-error-code ignore-without-code --enable-error-code unused-awaitable \
    --enable-error-code possibly-undefined --enable-error-code redundant-expr --enable-error-code truthy-bool \
    --enable-error-code truthy-iterable --enable-error-code deprecated "${modules[@]}"
"${tools}/bin/python3.15" -Werror -I Scripts/check_types.py "$1/report" "${modules[@]}"
