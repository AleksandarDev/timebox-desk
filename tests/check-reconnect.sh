#!/bin/bash
set -euo pipefail

test_root="$(cd "$(dirname "$0")" && pwd)"
exec "$test_root/check.sh" --reconnect-only
