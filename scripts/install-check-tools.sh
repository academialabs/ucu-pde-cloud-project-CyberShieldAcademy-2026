#!/usr/bin/env bash
set -euo pipefail
tool_dir=${1:-/tmp/cybershield-check-tools}
mkdir -p "$tool_dir"
tool_dir=$(cd "$tool_dir" && pwd)
download_release_file() {
  local url=$1 destination=$2 attempt
  for attempt in 1 2 3; do
    printf 'Downloading %s (attempt %s/3)\n' "$url" "$attempt"
    # Refresh the release redirect on each attempt instead of reusing a cached,
    # expired signed asset URL. Retry HTTP failures such as 618 as well.
    if curl --fail --silent --show-error --location \
      --connect-timeout 15 --max-time 180 \
      "$url?cachebust=$(date +%s%N)-$attempt" -o "$destination"; then
      return 0
    fi
    if [ "$attempt" -lt 3 ]; then sleep 2; fi
  done
  printf 'Failed to download %s after 3 attempts\n' "$url" >&2
  return 1
}
install_release() (
  repo=$1 version=$2 artifact=$3 checksums=$4
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  cd "$work"
  download_release_file "https://github.com/$repo/releases/download/v$version/$artifact" "$artifact"
  download_release_file "https://github.com/$repo/releases/download/v$version/$checksums" checksums
  sha256sum --check --ignore-missing checksums
  case "$artifact" in
    *.zip) unzip -q "$artifact" ;;
    *.tar.gz) tar -xzf "$artifact" ;;
  esac
  for executable in tflint trivy actionlint; do
    if [ -f "$executable" ]; then install -m 0755 "$executable" "$tool_dir/$executable"; fi
  done
)
install_release terraform-linters/tflint 0.66.0 tflint_linux_amd64.zip checksums.txt
install_release aquasecurity/trivy 0.76.2 trivy_0.76.2_Linux-64bit.tar.gz trivy_0.76.2_checksums.txt
install_release rhysd/actionlint 1.7.12 actionlint_1.7.12_linux_amd64.tar.gz actionlint_1.7.12_checksums.txt
if [ -n "${GITHUB_PATH:-}" ]; then printf '%s\n' "$tool_dir" >> "$GITHUB_PATH"; fi
