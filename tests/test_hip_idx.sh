#!/usr/bin/env bash
# test_hip_idx.sh — hip_idx must return the dGPU's position among GPU agents, whichever comes first.
# rocminfo repeats each GPU's name in its ISA list; counting those gave 3 instead of 1 for a second GPU.
# Run: tests/test_hip_idx.sh
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/_common.sh"
GFX=gfx1102

agent(){ printf '  Name:                    %s\n  Device Type:             GPU\n      Name:                    amdgcn-amd-amdhsa--%s\n      Name:                    amdgcn-amd-amdhsa--gfx11-generic\n' "$1" "$1"; }
cpu(){ printf '  Name:                    AMD Ryzen 9 7940HS\n  Device Type:             CPU\n'; }

rocminfo(){ cpu; agent gfx1102; agent gfx1103; }
[ "$(hip_idx)" = 0 ] || { echo "FAIL: dGPU first -> $(hip_idx), want 0"; exit 1; }
rocminfo(){ cpu; agent gfx1103; agent gfx1102; }
[ "$(hip_idx)" = 1 ] || { echo "FAIL: dGPU second -> $(hip_idx), want 1"; exit 1; }
rocminfo(){ return 1; }
[ "$(hip_idx)" = 0 ] || { echo "FAIL: no rocminfo -> $(hip_idx), want fallback 0"; exit 1; }
echo "ok: hip_idx"
