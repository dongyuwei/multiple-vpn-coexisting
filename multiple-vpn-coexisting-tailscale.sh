#!/bin/bash
#
# Compatibility wrapper: forwards to the single entry point with the tailscale channel
# preselected. See multiple-vpn-coexisting.sh.
#
cd "$(dirname "$0")" && exec bash ./multiple-vpn-coexisting.sh --channel tailscale "$@"
