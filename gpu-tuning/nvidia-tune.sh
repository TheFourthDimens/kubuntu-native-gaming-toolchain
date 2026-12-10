#!/bin/bash
set -euo pipefail

GPU_POWER_LIMIT_W=285
GPU_MIN_CLOCK_MHZ=210
GPU_MAX_CLOCK_MHZ=2850
GPU_CORE_OFFSET_MHZ=0
GPU_MEM_OFFSET_MHZ=0

[[ -f /etc/native-toolchain.conf ]] && source /etc/native-toolchain.conf

/usr/bin/nvidia-smi -pm 1
/usr/bin/nvidia-smi -pl "$GPU_POWER_LIMIT_W"
/usr/bin/nvidia-smi -lgc "${GPU_MIN_CLOCK_MHZ},${GPU_MAX_CLOCK_MHZ}"

/usr/bin/python3 -c "
import ctypes
class NvmlClockOffset(ctypes.Structure):
    _fields_ = [
        ('version', ctypes.c_uint),
        ('type', ctypes.c_int),
        ('pstate', ctypes.c_int),
        ('clockOffsetMHz', ctypes.c_int),
        ('minClockOffsetMHz', ctypes.c_int),
        ('maxClockOffsetMHz', ctypes.c_int),
    ]

nvml = ctypes.CDLL('libnvidia-ml.so.1')
nvml.nvmlInit_v2()
handle = ctypes.c_void_p()
nvml.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(handle))
for dom, off in [(0, ${GPU_CORE_OFFSET_MHZ}), (2, ${GPU_MEM_OFFSET_MHZ})]:
    info = NvmlClockOffset()
    info.version = (1 << 24) | ctypes.sizeof(NvmlClockOffset)
    info.type = dom
    info.pstate = 0
    info.clockOffsetMHz = off
    nvml.nvmlDeviceSetClockOffsets(handle, ctypes.byref(info))
nvml.nvmlShutdown()
"
