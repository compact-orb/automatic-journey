# PS4 Graphics Driver Patches

Driver patches for PlayStation 4 (Liverpool, PCI `0x9920`/`0x9922`/`0x9923`) and
PlayStation 4 Pro (Gladius, PCI `0x9924`) running Linux (`amdgpu` + Mesa 26.2.7,
standard Base-mode payloads).

Local patches are covered by the repository [Unlicense](../../../../../LICENSE).
Third-party patch licenses are listed below (all patched upstream driver sources
are MIT).

## `media-libs/mesa`

| Patch | Purpose | Origin / License |
| --- | --- | --- |
| `0001-amd-ps4-liverpool-gladius-identity.patch` | Add Liverpool/Gladius PCI IDs, ASIC rev subranges, GFX7 family enum entries, and raster configs. | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (unspecified), fixed |
| `0002-amd-ps4-unaligned-vertex-fetch.patch` | Force element-aligned typed vertex fetches in ACO and LLVM (GFX6-like hardware constraint). | [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux) (unspecified) |
| `0003-aco-ps4-no-flat-global.patch` | Route global memory ops through `MUBUF` (`addr64`) in ACO; `FLAT` global ops hang the GPU. | [blue0x1/ps4-multiboot](https://github.com/blue0x1/ps4-multiboot) (GPL-2.0) |
| `0004-radv-ps4-no-hiz.patch` | Disable RADV HiZ (`HTILE`) to avoid `ring gfx timeout` hangs. | [blue0x1/ps4-multiboot](https://github.com/blue0x1/ps4-multiboot) (GPL-2.0) |
| `0005-radv-ps4-no-compute-queue.patch` | Disable RADV async compute queues; run compute shaders on the graphics queue. | Local |
| `0006-radv-ps4-no-set-predication.patch` | Disable `SET_PREDICATION`, `VK_EXT_conditional_rendering`, and predicated FCE passes (CP firmware hangs on `BOOL64`). | [iHaiDeeZ/ps4-kit](https://github.com/iHaiDeeZ/ps4-kit) `0009`/`0011` (MIT) |
| `0007-radv-ps4-split-draw-indirect-multi.patch` | Split `DRAW_INDIRECT_MULTI` into single indirect draw packets when `count_va` is NULL. | [iHaiDeeZ/ps4-kit](https://github.com/iHaiDeeZ/ps4-kit) `0035` (MIT) |
| `0008-radv-gfx7-line-stipple-persp-center.patch` | Use `PERSP_CENTER_ENA` instead of `LINE_STIPPLE_TEX_ENA` on GFX6–7 to prevent SPI hangs on dummy pixel shaders. | [iHaiDeeZ/ps4-kit](https://github.com/iHaiDeeZ/ps4-kit) (MIT) |
| `0009-radv-ps4-legacy-gs-ring-size.patch` | Enforce an 8 MiB minimum size and 2x backing allocation for legacy ES/GS rings to match PS4 VGT wrapping and prevent write VM faults. | [iHaiDeeZ/ps4-kit](https://github.com/iHaiDeeZ/ps4-kit) `0014`/`0021` (MIT) |
| `0010-amd-gladius-clamp-render-backends-to-8.patch` | Clamp Gladius to 8 physical render backends (`0xff`) when kernels report 16 (`0xffff`), fixing RADV occlusion query stalls. | Local |

## Other packages

- `x11-libs/libdrm/libdrm.patch`, `x11-drivers/xf86-video-amdgpu/xf86-video-amdgpu.patch`:
  Liverpool/Gladius support ported from
  [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux)
  (unspecified).
