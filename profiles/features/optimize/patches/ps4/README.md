# PS4 driver patches

- `ps4-mesa.patch`, `ps4-vertex-fetch.patch`, `libdrm.patch`,
  `xf86-video-amdgpu.patch`: ported from
  [DionKill/ps4-video-archlinux](https://github.com/DionKill/ps4-video-archlinux)
  (patched sources: MIT).
- `0002-radv-ps4-no-hiz.patch`, `0003-aco-ps4-no-flat-global.patch`,
  `0004-gladius-4se-ia-multi-vgt-param.patch`: from
  [blue0x1/ps4-multiboot](https://github.com/blue0x1/ps4-multiboot) (GPL-2.0;
  patched Mesa sources: MIT).
- `0005-radv-ps4-no-compute-queue.patch`: local patch disabling RADV async
  compute queues (`comp_1.x.y`) on Liverpool/Gladius to prevent GPU hangs under
  DXVK/Vulkan (compute shaders fall back to the `gfx` queue).
- `0006-gladius-neo-no-cmask-fast-clear.patch`,
  `0007-radeonsi-gladius-neo-no-htile.patch`: from
  [rtyker/ps4-linux-baikal](https://github.com/rtyker/ps4-linux-baikal)
  (patched Mesa sources: MIT); disables CMASK fast clear and radeonsi HTILE on
  Gladius in 4-SE (Neo) mode (RADV HTILE is already disabled by
  `0002-radv-ps4-no-hiz.patch`).
