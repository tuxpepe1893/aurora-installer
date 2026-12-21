#!/bin/bash
# SPDX-License-Identifier: MIT

# Dracut sources hooks, including on images where /bin/sh is not Bash.
/usr/lib/aurora-whole-disk/initramfs-runner ||
  die "Aurora partition geometry is stale or post-switch verification failed; refusing to mount root."
