#!/usr/bin/env bash
set -euo pipefail
script_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# In the repository the installer is install-macos-server.sh; a server package names it install.sh.
installer="$script_dir/install-macos-server.sh"
[[ -f $installer ]] || installer="$script_dir/install.sh"
exec "$installer" --uninstall
