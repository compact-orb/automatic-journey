# PS4 Graphics Driver Patches

Driver patches for PlayStation 4 (Liverpool, PCI `0x9920`/`0x9922`/`0x9923`) and
PlayStation 4 Pro (Gladius, PCI `0x9924`) running Linux (`amdgpu` + Mesa 26.2.7,
Base and Neo modes).

Third-party patch licenses are listed below (all patched upstream driver sources
are MIT).

## `media-libs/mesa`

| Patch | Purpose | Origin / License |
| --- | --- | --- |
| `0001-amd-ps4-liverpool-gladius-identity.patch` | Add Liverpool/Gladius PCI IDs, ASIC rev subranges, GFX7 family enum entries, raster configs, and RADV sparse residency. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-mesa.patch`, `ps4-gladius-support.patch`; unspecified), fixed |
| `0002-amd-ps4-unaligned-vertex-fetch.patch` | Force element-aligned typed vertex fetches in ACO and LLVM (GFX6-like hardware constraint). | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-vertex-fetch.patch`; unspecified) |
| `0003-radv-ps4-draw-time-misaligned-vertex-fetch.patch` | Enable RADV VS prologs to detect and split misaligned vertex fetches at draw time via aligned dword MUBUF loads. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-vertex-fetch-draw-time.patch`; unspecified) |
| `0004-aco-ps4-no-flat-global.patch` | Route global memory ops through `MUBUF` (`addr64`) in ACO; `FLAT` global ops hang the GPU. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-aco-addressing.patch`; unspecified) |
| `0005-radv-ps4-no-hiz.patch` | Disable RADV HiZ (`HTILE`) to avoid `ring gfx timeout` hangs. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-radv-depth.patch`; unspecified) |
| `0006-amd-gladius-vgt-params.patch` | Apply Hawaii-class 4-SE `IA_MULTI_VGT_PARAM` workarounds, dual uconfig/context emission, and streamout sync on Gladius in RADV and RadeonSI. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-vgt-params.patch`; unspecified) |
| `0007-amd-gladius-neo-fixes.patch` | Disable CMASK fast clears and adjust `IA_MULTI_VGT_PARAM` (`EN_INST_OPT`, `PARTIAL_ES_WAVE_ON`, tess+GS/streamout/prim-restart) for Gladius Neo mode in RADV and RadeonSI. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-gladius-neo-fixes.patch`; unspecified) |
| `0008-radv-ps4-indirect-draw-packets.patch` | Emit 5-dword `DRAW_[INDEX_]INDIRECT_MULTI` when `count_va` and `draw_id` are unset, and PS4 opcodes `0x9C`/`0x9D` for the 8-dword form. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (`ps4-radv-indirect.patch`; unspecified) |
| `0009-radv-ps4-no-set-predication.patch` | Disable `SET_PREDICATION`, `VK_EXT_conditional_rendering`, and predicated FCE passes (CP firmware hangs on `BOOL64`). | [iHaiDeeZ/ps4-kit](https://github.com/iHaiDeeZ/ps4-kit) `0009`/`0011` (MIT) |
| `0010-radv-gfx7-line-stipple-persp-center.patch` | Use `PERSP_CENTER_ENA` instead of `LINE_STIPPLE_TEX_ENA` on GFX6–7 to prevent SPI hangs on dummy pixel shaders. | [iHaiDeeZ/ps4-kit](https://github.com/iHaiDeeZ/ps4-kit) (MIT) |
| `0011-radv-ps4-legacy-gs-ring-size.patch` | Enforce an 8 MiB minimum size and 2x backing allocation for legacy ES/GS rings to match PS4 VGT wrapping and prevent write VM faults. | [iHaiDeeZ/ps4-kit](https://github.com/iHaiDeeZ/ps4-kit) `0014`/`0021` (MIT) |
| `0012-radv-ps4-no-compute-queue.patch` | Disable RADV async compute queues (`comp_1.x.y`) on Liverpool/Gladius so compute runs on the graphics queue. | Local (Unlicense) |
| `0013-amd-gladius-clamp-render-backends-to-8.patch` | Clamp Gladius `max_render_backends` to 8 (`0xff`) so RADV occlusion queries do not wait on nonexistent RBs 8..15 on 16-RB kernels. | Local (Unlicense) |

## Other packages

- `x11-libs/libdrm/libdrm.patch`, `x11-drivers/xf86-video-amdgpu/xf86-video-amdgpu.patch`:
  Liverpool/Gladius support ported from
  [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux)
  (unspecified).
