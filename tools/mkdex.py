#!/usr/bin/env python3
"""Build a minimal standalone .dex without a JDK or d8.

The dex contains exactly one class:

    public class Hello {
        public static void main(String[] args) {
            System.out.println(<message>);
        }
    }

That is the smallest program that proves a dex runtime really works: if it
prints, then the loader, the verifier, the interpreter and the class system did
their job. It is also small enough to be generated here, which means the CI boot
check does not need a toolchain to test the payload.

    ./mkdex.py out.dex "Hello from bionic ART"

Format reference: https://source.android.com/docs/core/runtime/dex-format

Every id table in a dex is sorted and ART's verifier enforces it ("Bad index for
field_id.type", "is not sorted" and friends), so the tables are built as
descriptor strings first, sorted per spec, and only then given numeric ids.
"""

import hashlib
import struct
import sys
import zlib

HEADER_SIZE = 0x70
NO_INDEX = 0xFFFFFFFF


def uleb128(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def mutf8(text):
    """Modified UTF-8: only NUL differs (C0 80)."""
    out = bytearray()
    for ch in text:
        out += b"\xc0\x80" if ch == "\0" else ch.encode("utf-8")
    return bytes(out)


def utf16_key(text):
    """Sort key for string_ids: UTF-16 code point order."""
    return [ord(ch) for ch in text]


def pad4(buf):
    while len(buf) % 4:
        buf.append(0)


def shorty(proto):
    """Shorty descriptor: 'L' for references, the raw char for primitives."""
    ret, params = proto
    return "".join("L" if d[0] in "L[" else d for d in (ret,) + params)


def code_item(registers, ins, outs, insns):
    head = struct.pack("<HHHHII", registers, ins, outs, 0, 0, len(insns))
    return head + b"".join(struct.pack("<H", unit) for unit in insns)


def build(message):
    # ---- describe everything as descriptor strings -----------------------
    cls = "LHello;"
    obj = "Ljava/lang/Object;"
    printer = "Ljava/io/PrintStream;"
    system = "Ljava/lang/System;"
    string = "Ljava/lang/String;"
    strings_arr = "[Ljava/lang/String;"
    void = "V"

    proto_main = (void, (strings_arr,))
    proto_println = (void, (string,))

    types = {cls, obj, printer, system, string, strings_arr, void}
    protos = {proto_main, proto_println}
    fields = {(system, printer, "out")}
    methods = {(cls, proto_main, "main"), (printer, proto_println, "println")}

    strings = types | {"Hello", "main", "println", "out", message}
    strings |= {shorty(p) for p in protos}

    # ---- sort per spec, then assign ids ---------------------------------
    string_order = sorted(strings, key=utf16_key)
    string_id = {s: i for i, s in enumerate(string_order)}

    type_order = sorted(types, key=lambda d: string_id[d])
    type_id = {d: i for i, d in enumerate(type_order)}

    proto_order = sorted(protos,
                         key=lambda p: (type_id[p[0]], tuple(type_id[d] for d in p[1])))
    proto_id = {p: i for i, p in enumerate(proto_order)}

    # field_id_item is (class_idx, type_idx, name_idx); it sorts by class_idx,
    # then name_idx, then type_idx
    field_order = sorted(fields,
                         key=lambda f: (type_id[f[0]], string_id[f[2]], type_id[f[1]]))
    field_id = {f: i for i, f in enumerate(field_order)}

    # method_id_item is (class_idx, proto_idx, name_idx); it sorts by class_idx,
    # then name_idx, then proto_idx
    method_order = sorted(methods,
                          key=lambda m: (type_id[m[0]], string_id[m[2]], proto_id[m[1]]))
    method_id = {m: i for i, m in enumerate(method_order)}

    # ---- code ------------------------------------------------------------
    # invoke-virtual is format 35c: three code units,
    #   unit0 = opcode | G << 8 | argument_count << 12
    #   unit1 = C | D << 4 | E << 8 | F << 12      (registers C..G, in order)
    #   unit2 = method index
    # For an instance call C is the receiver, so println(v1) is C=v0, D=v1.
    arg_regs = (0 << 0) | (1 << 4)
    insns = [
        0x1A | (1 << 8), string_id[message],                        # const-string v1
        0x62 | (0 << 8), field_id[(system, printer, "out")],          # sget-object v0
        0x6E | (2 << 12), method_id[(printer, proto_println, "println")], arg_regs,
        0x0E,                                                        # return-void
    ]
    main_code = code_item(registers=2, ins=1, outs=2, insns=insns)

    # ---- layout ----------------------------------------------------------
    n_strings, n_types = len(string_order), len(type_order)
    n_protos, n_fields, n_methods = len(proto_order), len(field_order), len(method_order)

    string_ids_off = HEADER_SIZE
    type_ids_off = string_ids_off + 4 * n_strings
    proto_ids_off = type_ids_off + 4 * n_types
    field_ids_off = proto_ids_off + 12 * n_protos
    method_ids_off = field_ids_off + 8 * n_fields
    class_defs_off = method_ids_off + 8 * n_methods
    data_off = class_defs_off + 32

    data = bytearray()

    def here():
        return data_off + len(data)

    # string_data_item has 1-byte alignment and ART's verifier walks the section
    # sequentially, deriving each item's position from the previous one, so these
    # must be packed with no padding at all -- a pad byte reads as an empty
    # string and the walk then desynchronises.
    string_offsets = []
    for text in string_order:
        string_offsets.append(here())
        data += uleb128(len(text)) + mutf8(text) + b"\x00"

    type_list_offsets = {}
    for proto in proto_order:
        params = proto[1]
        if not params:
            type_list_offsets[proto] = 0
            continue
        pad4(data)
        type_list_offsets[proto] = here()
        data += struct.pack("<I", len(params))
        for descriptor in params:
            data += struct.pack("<HH", type_id[descriptor], 0)

    pad4(data)
    code_off = here()
    data += main_code

    pad4(data)
    class_data_off = here()
    data += uleb128(0)                              # static_fields_size
    data += uleb128(0)                              # instance_fields_size
    data += uleb128(1)                              # direct_methods_size
    data += uleb128(0)                              # virtual_methods_size
    data += uleb128(method_id[(cls, proto_main, "main")])
    data += uleb128(0x0009)                         # public static
    data += uleb128(code_off)

    pad4(data)
    map_off = here()
    entries = [
        (0x0000, 1, 0),
        (0x0001, n_strings, string_ids_off),
        (0x0002, n_types, type_ids_off),
        (0x0003, n_protos, proto_ids_off),
        (0x0004, n_fields, field_ids_off),
        (0x0005, n_methods, method_ids_off),
        (0x0006, 1, class_defs_off),
        (0x1000, 1, map_off),
        (0x2000, 1, class_data_off),
        (0x2001, 1, code_off),
        (0x2002, n_strings, string_offsets[0]),
        (0x1001, len(type_list_offsets), min(type_list_offsets.values())),
    ]
    entries.sort(key=lambda e: e[2])
    data += struct.pack("<I", len(entries))
    for typ, size, off in entries:
        data += struct.pack("<HHII", typ, 0, size, off)

    # ---- id sections -----------------------------------------------------
    string_ids = b"".join(struct.pack("<I", off) for off in string_offsets)
    type_ids = b"".join(struct.pack("<I", string_id[d]) for d in type_order)
    proto_ids = b"".join(
        struct.pack("<III", string_id[shorty(p)], type_id[p[0]], type_list_offsets[p])
        for p in proto_order)
    field_ids = b"".join(struct.pack("<HHI", type_id[c], type_id[t], string_id[n])
                         for c, t, n in field_order)
    method_ids = b"".join(struct.pack("<HHI", type_id[c], proto_id[p], string_id[n])
                          for c, p, n in method_order)
    class_defs = struct.pack("<IIIIIIII", type_id[cls], 0x0001, type_id[obj],
                             0, NO_INDEX, 0, class_data_off, 0)

    body = bytearray()
    body += string_ids + type_ids + proto_ids + field_ids + method_ids + class_defs
    assert len(body) == data_off - HEADER_SIZE, (len(body), data_off)
    body += data

    # ---- header ----------------------------------------------------------
    header = bytearray()
    header += b"dex\n035\x00"
    header += struct.pack("<I", 0)                  # checksum, filled in below
    header += b"\x00" * 20                          # signature, filled in below
    header += struct.pack("<III", HEADER_SIZE + len(body), HEADER_SIZE, 0x12345678)
    header += struct.pack("<II", 0, 0)              # link_size, link_off
    header += struct.pack("<II", map_off, n_strings)  # map_off, string_ids_size
    header += struct.pack("<I", string_ids_off)
    header += struct.pack("<II", n_types, type_ids_off)
    header += struct.pack("<II", n_protos, proto_ids_off)
    header += struct.pack("<II", n_fields, field_ids_off)
    header += struct.pack("<II", n_methods, method_ids_off)
    header += struct.pack("<II", 1, class_defs_off)
    header += struct.pack("<II", len(data), data_off)
    assert len(header) == HEADER_SIZE, len(header)

    dex = bytearray(header)
    dex += body

    # a misplaced header field shows up as a size of zero with a non-zero offset,
    # which is the first thing ART's verifier reports, so check it here instead
    for name, at in (("string", 0x38), ("type", 0x40), ("proto", 0x48),
                     ("field", 0x50), ("method", 0x58), ("class_defs", 0x60)):
        size, off = struct.unpack_from("<II", dex, at)
        assert size > 0 and off > 0 and off % 4 == 0, f"{name}-ids: size {size} off {off}"
    assert struct.unpack_from("<I", dex, 0x34)[0] == map_off
    assert struct.unpack_from("<I", dex, 0x20)[0] == len(dex)

    dex[12:32] = hashlib.sha1(bytes(dex[32:])).digest()
    dex[8:12] = struct.pack("<I", zlib.adler32(bytes(dex[12:])) & 0xFFFFFFFF)
    return bytes(dex)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.stderr.write("usage: mkdex.py OUT.dex [message]\n")
        raise SystemExit(2)
    blob = build(sys.argv[2] if len(sys.argv) > 2 else "Hello from bionic ART")
    with open(sys.argv[1], "wb") as f:
        f.write(blob)
    print(f"wrote {sys.argv[1]} ({len(blob)} bytes)")
