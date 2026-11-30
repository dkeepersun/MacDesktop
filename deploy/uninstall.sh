#!/usr/bin/env bash
# Remove the Mac Desktop services and programs; keep the configuration and data. See README.md.
set -euo pipefail
deploy_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
exec bash "$deploy_dir/install.sh" --uninstall
