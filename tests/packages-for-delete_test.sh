#! /bin/bash
# Regression tests for scripts/packages-for-delete.sh.
# They mock docker and curl so a missing RepoDigest cannot select every version.

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script="${root}/scripts/packages-for-delete.sh"

if ! command -v timeout >/dev/null 2>&1; then
  echo "timeout is required" >&2
  exit 1
fi

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local message="$3"
  if [ "$actual" != "$expected" ]; then
    fail "${message}: expected [${expected}] but got [${actual}]"
  fi
}

run_case() {
  local mode="$1"
  local tmp docker_mock curl_mock
  tmp=$(mktemp -d)
  docker_mock="${tmp}/docker"
  curl_mock="${tmp}/curl"
  case_stdout="${tmp}/stdout"
  case_stderr="${tmp}/stderr"
  case_output="${tmp}/github_output"
  case_status=0

  cat > "$docker_mock" << 'EOF'
#! /bin/bash
set -eu
case "$1" in
  manifest)
    if [ "${MOCK_MODE}" = "missing" ]; then
      echo "manifest unknown" >&2
      exit 1
    fi
    if [ "${MOCK_MODE}" = "null_digest" ]; then
      printf '%s\n' '{"manifests":[{"digest":"sha256:aaa"},{"digest":null}]}'
      exit 0
    fi
    printf '%s\n' '{"manifests":[{"digest":"sha256:aaa"},{"digest":"sha256:bbb"}]}'
    ;;
  pull)
    if [ "${MOCK_MODE}" = "pull_fail" ] || [ "${MOCK_MODE}" = "missing" ]; then
      echo "Error response from daemon: pull failed" >&2
      exit 1
    fi
    echo "Pulled ${2}"
    ;;
  inspect)
    if [ "${MOCK_MODE}" = "happy" ] || [ "${MOCK_MODE}" = "null_digest" ]; then
      printf '%s\n' '"RepoDigests": [' '    "ghcr.io/example/app@sha256:ccc"'
      exit 0
    fi
    printf '%s\n' '[]'
    ;;
  *)
    echo "unexpected docker command: $*" >&2
    exit 1
    ;;
esac
EOF

  cat > "$curl_mock" << 'EOF'
#! /bin/bash
echo '"id": 10,'
echo '"name": "sha256:aaa"'
echo '"id": 20,'
echo '"name": "sha256:bbb"'
echo '"id": 30,'
echo '"name": "sha256:ccc"'
i=31
while [ "$i" -le 127 ]; do
  echo "\"id\": ${i},"
  printf '"name": "sha256:%064d"\n' "$i"
  i=$((i + 1))
done
EOF

  chmod +x "$docker_mock" "$curl_mock"

  set +e
  PATH="${tmp}:${PATH}" \
    MOCK_MODE="$mode" \
    ORGANIZATION_NAME=example \
    COMPONENT_NAME=app \
    COMPONENT_TAG=feature \
    ACCESS_TOKEN=token \
    GITHUB_OUTPUT="$case_output" \
    timeout 10 bash "$script" >"$case_stdout" 2>"$case_stderr"
  case_status=$?
  set -e
}

ids_output() {
  if [ -f "$case_output" ]; then
    sed -n 's/^ids-for-delete=//p' "$case_output"
  fi
}

assert_no_ids() {
  local message="$1"
  if [ -f "$case_output" ] && [ -s "$case_output" ]; then
    fail "${message} wrote ids: $(cat "$case_output")"
  fi
}

echo "1. docker pull failure stops before selecting versions"
run_case pull_fail
assert_eq "$case_status" "1" "pull_fail status"
assert_no_ids "pull_fail"
grep -q "docker pull failed for ghcr.io/example/app:feature (exit 1); no image digest was returned" "$case_stderr" \
  || fail "pull_fail did not explain the missing digest: $(cat "$case_stderr")"

echo "2. docker inspect without RepoDigest stops before selecting versions"
run_case inspect_empty
assert_eq "$case_status" "1" "inspect_empty status"
assert_no_ids "inspect_empty"
grep -q "docker inspect returned no RepoDigest for ghcr.io/example/app:feature" "$case_stderr" \
  || fail "inspect_empty did not explain the missing digest: $(cat "$case_stderr")"

echo "3. successful pull also deletes the pulled RepoDigest"
run_case happy
assert_eq "$case_status" "0" "happy status"
assert_eq "$(ids_output)" "10,20,30" "happy ids"

echo "4. missing image reports that there is nothing to delete"
run_case missing
assert_eq "$case_status" "0" "missing status"
assert_no_ids "missing image"
grep -q "No images to delete" "$case_stdout" \
  || fail "missing image did not report that there was nothing to delete: $(cat "$case_stdout")"

echo "5. an empty digest alternative aborts before any ids are selected"
run_case null_digest
assert_eq "$case_status" "1" "null_digest status"
grep -q "empty alternative" "$case_stderr" || fail "null_digest did not refuse the pattern: $(cat "$case_stderr")"
if [ -f "$case_output" ] && [ -s "$case_output" ]; then
  fail "null_digest wrote ids: $(cat "$case_output")"
fi

echo "All packages-for-delete regression tests passed"
