"""Give sideways scrolling the right pointer position in Wine's win32u.so.

process_mouse_message() in dlls/win32u/message.c keeps screen coordinates for
WM_MOUSEWHEEL (0x20a) only and converts WM_MOUSEHWHEEL (0x20e) to window
coordinates. Windows sends both in screen coordinates, so FL Studio scrolls
whatever lies at the wrong spot. The source fix is

    if (message != WM_MOUSEWHEEL && message != WM_MOUSEHWHEEL)

wine-fl ships as a binary, so this edits the compiled check. It refuses any
file it does not recognize.
"""

import struct
import sys

WHEEL, HWHEEL = 0x20A, 0x20E

# cmp $WHEEL,%eax; je wheel; mov 0x9c(%rsp),%edx
CHECK = bytes.fromhex("3d0a020000 0f84")
AFTER_CHECK = bytes.fromhex("8b94249c000000")
# wheel: mov 0xb4(%rsp),%eax; movzwl 0xb0(%rsp),%edx; movl $WHEEL,0x30(%rsp)
WHEEL_PATH = bytes.fromhex("8b8424b4000000 0fb79424b0000000 c74424300a020000")


def jump(opcode: str, source: int, target: int) -> bytes:
    """A jump at address `source`; its displacement counts from its end."""
    code = bytes.fromhex(opcode)
    return code + struct.pack("<i", target - (source + len(code) + 4))


def text_segment(elf: bytes) -> tuple[int, int, int, int]:
    """Program header offset, file offset, address and size of the code."""
    table = struct.unpack_from("<Q", elf, 0x20)[0]
    size, count = struct.unpack_from("<HH", elf, 0x36)
    for header in range(table, table + size * count, size):
        kind, flags, offset, address, _, length = struct.unpack_from("<IIQQQQ", elf, header)
        if kind == 1 and flags & 1:
            return header, offset, address, length
    sys.exit("patch-hwheel: no code segment")


def main(path: str) -> None:
    with open(path, "rb") as file:
        elf = bytearray(file.read())

    header, offset, address, length = text_segment(elf)
    delta = address - offset

    matches = []
    check = elf.find(CHECK)
    while check != -1:
        end = check + len(CHECK) + 4
        wheel = end + struct.unpack_from("<i", elf, end - 4)[0]
        if elf[end:].startswith(AFTER_CHECK) and elf[wheel : wheel + 23] == WHEEL_PATH:
            matches.append((check, end, wheel))
        check = elf.find(CHECK, check + 1)
    if len(matches) != 1:
        sys.exit(f"patch-hwheel: expected one wheel check, found {len(matches)}")
    check, end, wheel = matches[0]

    # The unused rest of the last code page has room for a second comparison.
    cave = offset + length
    room = -(address + length) % 0x1000
    extra = bytearray()
    for message in (WHEEL, HWHEEL):
        extra += b"\x3d" + struct.pack("<I", message)
        extra += jump("0f84", cave + len(extra), wheel)
    extra += jump("e9", cave + len(extra), end)
    if len(extra) > room or any(elf[cave : cave + len(extra)]):
        sys.exit("patch-hwheel: no free space after the code")
    elf[cave : cave + len(extra)] = extra
    struct.pack_into("<QQ", elf, header + 32, length + len(extra), length + len(extra))

    elf[check:end] = jump("e9", check, cave).ljust(end - check, b"\x90")
    # The shared path stored the constant WHEEL; store the real message (%eax).
    path_code = bytes.fromhex("89442430 8b8424b4000000 0fb79424b0000000")
    elf[wheel : wheel + 23] = path_code.ljust(23, b"\x90")

    with open(path, "wb") as file:
        file.write(elf)
    print(f"patch-hwheel: patched {check + delta:#x}")


main(sys.argv[1])
