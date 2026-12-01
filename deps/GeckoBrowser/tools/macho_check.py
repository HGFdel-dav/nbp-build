"""Bounded Mach-O metadata parser, no execution and no third-party packages."""
import struct
import mmap
from project_common import CheckError

ARM64 = 0x0100000C

def version(value):
    return (value >> 16, (value >> 8) & 255, value & 255)

def inspect_macho(path):
    if path.stat().st_size < 4:
        raise CheckError('Truncated Mach-O: ' + str(path))
    with path.open('rb') as handle:
        with mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as data:
            return _inspect_data(data, path)

def _inspect_data(data, path):
    if len(data) < 4:
        raise CheckError('Truncated Mach-O: ' + str(path))
    magics = {b'\xca\xfe\xba\xbe': ('>', False), b'\xbe\xba\xfe\xca': ('<', False),
              b'\xca\xfe\xba\xbf': ('>', True), b'\xbf\xba\xfe\xca': ('<', True)}
    slices = []
    if data[:4] in magics:
        endian, fat64 = magics[data[:4]]
        if len(data) < 8:
            raise CheckError('Truncated fat header')
        n = struct.unpack_from(endian + 'I', data, 4)[0]
        size = 32 if fat64 else 20
        if not 1 <= n <= 16 or 8 + n * size > len(data):
            raise CheckError('Invalid fat architecture table')
        for i in range(n):
            entry = struct.unpack_from(endian + ('IIQQII' if fat64 else 'IIIII'), data, 8 + i * size)
            cpu, subtype, offset, length = entry[:4]
            if offset < 8 + n * size or length < 32 or offset + length > len(data):
                raise CheckError('Invalid fat slice bounds')
            if any(offset < old_offset + old_size and old_offset < offset + length for old_offset, old_size, _, _ in slices):
                raise CheckError('Overlapping fat slices')
            slices.append((offset, length, cpu, subtype))
    else:
        slices = [(0, len(data), None, None)]
    result = []
    for start, length, fatcpu, fatsubtype in slices:
        if data[start:start+4] == b'\xcf\xfa\xed\xfe':
            endian = '<'
        elif data[start:start+4] == b'\xfe\xed\xfa\xcf':
            endian = '>'
        else:
            raise CheckError('Not a 64-bit Mach-O: ' + str(path))
        if length < 32:
            raise CheckError('Truncated Mach-O header')
        magic, cpu, subtype, filetype, count, command_bytes, flags, reserved = struct.unpack_from(endian + '8I', data, start)
        if cpu != ARM64 or (subtype & 0xffffff) != 0:
            raise CheckError('Requires plain arm64, not arm64e/simulator/other CPU: ' + str(path))
        if fatcpu is not None and (cpu != fatcpu or subtype != fatsubtype):
            raise CheckError('Fat table and Mach-O header disagree')
        if filetype != 6:
            raise CheckError('Gecko runtime payload must be MH_DYLIB: ' + str(path))
        if count > 8192 or command_bytes > length - 32:
            raise CheckError('Invalid load command count or size')
        cursor, end = start + 32, start + 32 + command_bytes
        build, dependencies, install_id = [], [], None
        for _ in range(count):
            if cursor + 8 > end:
                raise CheckError('Truncated load command')
            command, size = struct.unpack_from(endian + 'II', data, cursor)
            if size < 8 or size % 8 or cursor + size > end:
                raise CheckError('Invalid load command length')
            if command == 0x32:
                if size < 24:
                    raise CheckError('Truncated LC_BUILD_VERSION')
                platform, minimum, sdk, tools = struct.unpack_from(endian + '4I', data, cursor + 8)
                if 24 + 8 * tools > size:
                    raise CheckError('Invalid LC_BUILD_VERSION tool table')
                build.append((platform, version(minimum), version(sdk)))
            elif command == 0x25:
                if size < 16:
                    raise CheckError('Truncated LC_VERSION_MIN_IPHONEOS')
                minimum, sdk = struct.unpack_from(endian + 'II', data, cursor + 8)
                build.append((2, version(minimum), version(sdk)))
            elif command in (0x24, 0x2f, 0x30):
                raise CheckError('Non-iPhoneOS minimum version load command')
            if command in (0xc, 0xd, 0x80000018, 0x8000001f, 0x20, 0x80000023):
                if size < 24:
                    raise CheckError('Truncated dylib command')
                offset = struct.unpack_from(endian + 'I', data, cursor + 8)[0]
                if offset < 24 or offset >= size:
                    raise CheckError('Bad dylib string offset')
                raw = data[cursor+offset:cursor+size]
                if b'\0' not in raw:
                    raise CheckError('Unterminated dylib string')
                name = raw.split(b'\0', 1)[0].decode('utf-8', errors='strict')
                if command == 0xd:
                    install_id = name
                else:
                    dependencies.append(name)
            cursor += size
        if cursor != end or len(build) != 1:
            raise CheckError('Missing/ambiguous platform metadata or load command mismatch')
        platform, minimum, sdk = build[0]
        if platform != 2 or minimum == (0, 0, 0) or minimum > (15, 5, 0):
            raise CheckError('Requires iPhoneOS minimum <=15.5, not simulator/newer OS: ' + str(path))
        if sdk == (0, 0, 0):
            raise CheckError('Missing engine SDK version')
        result.append({'architecture': 'arm64', 'platform': 'iPhoneOS', 'minimum_os': list(minimum),
                       'built_sdk': list(sdk), 'install_id': install_id, 'dependencies': dependencies})
    return result
