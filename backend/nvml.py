"""NVIDIA adapter 0 through a held NVML handle, for resident.py.

Returns the same nine fields, in the same order, as collect.sh's per-tick
nvidia-smi query, so the shell parses either source with one code path.
Identity, clocks, link and the per-process table stay with the cached XML
dump in collect.sh. NVML reports whole degrees; nvidia-smi may report
fractions.

Based on Davedes83's Omasense omc_gpu.py (MIT, d4f9e09).
"""
import ctypes as c

NOT_SUPPORTED = 3


class Memory(c.Structure):
    _fields_ = [('version', c.c_uint)] + [
        (n, c.c_ulonglong) for n in ('total', 'reserved', 'free', 'used')]


class GPU:
    def __init__(self, lib=None):
        self.lib = lib or c.CDLL('libnvidia-ml.so.1')
        self.handle = c.c_void_p()
        if self.lib.nvmlInit_v2():
            raise OSError('NVML init')
        try:
            if self.lib.nvmlDeviceGetHandleByIndex_v2(0, c.byref(self.handle)):
                raise OSError('adapter unavailable')
        except Exception:
            self.close()
            raise

    def close(self):
        self.lib.nvmlShutdown()

    def read(self):
        """One CSV line, or OSError: the caller then uses nvidia-smi instead."""
        def query(name, *args, optional=False):
            rc = getattr(self.lib, 'nvmlDeviceGet' + name)(self.handle, *args)
            if rc and not (optional and rc == NOT_SUPPORTED):
                raise OSError('NVML query failed')
            return not rc

        def number(name, *args, period=False, optional=False):
            value = c.c_uint()
            extra = [c.byref(c.c_uint())] if period else []
            # nvidia-smi prints "[N/A]" for these, which the shell reads as 0.
            return value.value if query(name, *args, c.byref(value), *extra, optional=optional) else 0

        rates = (c.c_uint * 2)()
        memory = Memory(version=c.sizeof(Memory) | (2 << 24))
        query('UtilizationRates', c.byref(rates))
        query('MemoryInfo_v2', c.byref(memory))
        fields = [rates[0], memory.used // 1048576, memory.total // 1048576,
                  number('Temperature', 0),
                  '%.2f' % (number('PowerUsage', optional=True) / 1000),
                  number('FanSpeed', optional=True), number('ClockInfo', 1, optional=True),
                  number('EncoderUtilization', period=True, optional=True),
                  number('DecoderUtilization', period=True, optional=True)]
        if not fields[2] or fields[1] > fields[2] or max(fields[0], *fields[-2:]) > 100:
            raise OSError('invalid NVML data')
        return ','.join(map(str, fields))
