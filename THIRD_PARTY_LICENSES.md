# Third-Party Licenses & Upstream Attributions

This repository distributes patches, helper tools, and integration scripts built against three upstream open-source projects. Please review and comply with each upstream project's license terms when building or redistributing binaries.

## 1. Sunshine (`LizardByte/Sunshine`)
- **Upstream**: https://github.com/LizardByte/Sunshine
- **Base revision**: `v2026.914.233613` (commit `63d35f7`)
- **License**: GNU General Public License v3.0 (GPL-3.0)
- **Patch**: `patches/sunshine-v2026.914.233613.patch`
- **Standalone additions**: `src/sunshine/vt_direct_encoder.h`, `src/sunshine/vt_direct_encoder.cpp` (licensed under GPL-3.0)

## 2. PlayTools (`PlayCover/PlayTools`)
- **Upstream**: https://github.com/PlayCover/PlayTools
- **Base revision**: commit `32ec1cc` (includes upstream PR `#223` / `bae722f` IOHIDEvent/UITouch phase fix)
- **License**: GNU Affero General Public License v3.0 (AGPL-3.0)
- **Patch**: `patches/playtools-32ec1cc.patch`
- **Standalone additions**: `src/playtools/RemoteTouchBridge.swift` (licensed under AGPL-3.0)

## 3. DeskPad (`Stengo/DeskPad`)
- **Upstream**: https://github.com/Stengo/DeskPad
- **Base revision**: commit `c3349f0`
- **License**: MIT License
- **Patch**: `patches/deskpad-c3349f0.patch`

## 4. Original Utilities (`tools/` and `scripts/`)
- `tools/awdl_guard.c` and scripts in `scripts/` are licensed under GPL-3.0 (see `LICENSE`).

## 5. Sidecar 120Hz Wrapper (`sidecar-120hz/`)
- **License**: GNU General Public License v3.0 (GPL-3.0) (see `LICENSE`).
- **Source**: `sidecar-120hz/sidecar_120hz.m`, `sidecar-120hz/install_sidecar_120hz.sh`, and `sidecar-120hz/restore_stock_playtools.sh` are original repository files.
- **Note on PlayTools**: `install_sidecar_120hz.sh` compiles `sidecar_120hz.m` as a thin dynamic re-exporting wrapper against the user's locally installed stock `PlayTools.framework` (located inside `/Applications/PlayCover.app`); no PlayTools binaries are redistributed by this repository.
