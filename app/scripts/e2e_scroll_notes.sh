#!/bin/bash
set -euo pipefail
exec "$(dirname "$0")/e2e_background.sh" scroll_notes
