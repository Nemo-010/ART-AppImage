#!/usr/bin/env python3
"""Build a minimal standalone .dex without a JDK or d8.

The dex contains exactly one class:

    public class Hello {
        public static void main(String[] args) {
            System.out.println(<message>);
        }
    }

That is the smallest program that proves a dex runtime really works: if it
prints, then the loader, the verifier, the interpreter and the JNI-less class
system all did their job.

    ./mkdex.py out.dex "Hello from bionic ART"

Format reference: https://source.android.com/docs/core/runtime/dex-format
Every offset is computed here; nothing is hardcoded.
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


def pad4(buf):
    while len(buf) % 4:
        buf.append(0)


class Builder:
    def __init__(self):
        self.strings = {}       # text -> id
        self.types = {}         # descriptor -> id
        self.protos = {}        # (ret, params) -> id
        self.fields = {}        # (cls, name, type) -> id
        self.methods = {}       # (cls, name, proto) -> id
        self.classes = []

    def string(self, text):
        if text not in self.strings:
            self.strings[text] = len(self.strings)
        return self.strings[text]

    def type(self, descriptor):
        if descriptor not in self.types:
            self.types[descriptor] = len(self.types)
        self.string(descriptor)  # type_ids index into string_ids
        return self.types[descriptor]

    def proto(self, ret, params, shorty):
        params = tuple(params)
        key = (ret, params)
        if key not in self.protos:
            self.protos[key] = {"id": len(self.protos), "shorty": self.string(shorty),
                                "ret": ret, "params": params}
        return self.protos[key]["id"]

    def field(self, cls, name, typ):
        key = (cls, self.string(name), typ)
        if key not in self.fields:
            self.fields[key] = len(self.fields)
        return self.fields[key]

    def method(self, cls, name, proto):
        key = (cls, self.string(name), proto)
        if key not in self.methods:
            self.methods[key] = len(self.methods)
        return self.methods[key]


def code_item(registers, ins, outs, insns):
    body = struct.pack("<HHHHII", registers, ins, outs, 0, 0, len(insns))
    return body + b"".join(struct.pack("<H", unit) for unit in insns)


def build(message):
    b = Builder()

    hello = b.type("LHello;")
    obj = b.type("Ljava/lang/Object;")
    lstr = b.type("Ljava/lang/String;")
    lstrarr = b.type("[Ljava/lang/String;")
    void = b.type("V")
    printstream = b.type("Ljava/io/PrintStream;")
    system = b.type("Ljava/lang/System;")

    proto_main = b.proto(void, [lstrarr], "VL")
    proto_println = b.proto(void, [lstr], "VL")

    main_m = b.method(hello, "main", proto_main)
    println_m = b.method(printstream, "println", proto_println)
    out_f = b.field(system, "out", printstream)
    msg = b.string(message)

    # v1 = "<message>" ; v0 = System.out ; v0.println(v1) ; return
    #
    # invoke-virtual is format 35c: three code units,
    #   unit0 = opcode | G << 8 | argument_count << 12
    #   unit1 = C | D << 4 | E << 8 | F << 12      (registers C..G, in order)
    #   unit2 = method index
    # For an instance call C is the receiver and the arguments follow, so
    # println(v1) is C=v0 (the PrintStream), D=v1 (the String).
    arg_regs = (0 << 0) | (1 << 4)   # C=v0, D=v1
    insns = [
        0x1A | (1 << 8), msg,                     # const-string v1, "<message>"
        0x62 | (0 << 8), out_f,                   # sget-object v0, System.out
        0x6E | (2 << 12), println_m, arg_regs,    # invoke-virtual {v0, v1}
        0x0E,                                     # return-void
    ]
    b.classes.append({
        "type": hello,
        "super": obj,
        # public static void main(String[])
        "methods": [{"idx": main_m, "flags": 0x0009, "code": code_item(2, 1, 2, insns)}],
    })

    # --- layout -------------------------------------------------------
    # the id sections have a fixed size, so the data section can be placed
    # and every offset inside it can be written absolutely on the first pass.
    n_strings, n_types = len(b.strings), len(b.types)
    n_protos, n_fields, n_methods = len(b.protos), len(b.fields), len(b.methods)
    n_classes = len(b.classes)

    string_ids_off = HEADER_SIZE
    type_ids_off = string_ids_off + 4 * n_strings
    proto_ids_off = type_ids_off + 4 * n_types
    field_ids_off = proto_ids_off + 12 * n_protos
    method_ids_off = field_ids_off + 8 * n_fields
    class_defs_off = method_ids_off + 8 * n_methods
    data_off = class_defs_off + 32 * n_classes

    data = bytearray()

    def here():
        return data_off + len(data)

    # string_data_item, in id order, so the offsets can go straight into string_ids
    string_offsets = []
    for text in sorted(b.strings, key=b.strings.get):
        pad4(data)  # not required, but keeps offsets predictable when debugging
        string_offsets.append(here())
        data += uleb128(len(text)) + mutf8(text) + b"\x00"

    # type_list for each prototype that takes arguments
    type_list_offsets = {}
    for proto in sorted(b.protos.values(), key=lambda p: p["id"]):
        if not proto["params"]:
            type_list_offsets[proto["id"]] = 0
            continue
        pad4(data)
        type_list_offsets[proto["id"]] = here()
        data += struct.pack("<I", len(proto["params"]))
        for t in proto["params"]:
            data += struct.pack("<HH", t, 0)

    # code items first, so the class data can point at them
    code_offsets = []
    for cls in b.classes:
        for m in cls["methods"]:
            pad4(data)
            code_offsets.append(here())
            data += m["code"]

    # class_data_item
    pad4(data)
    class_data_offsets = []
    code_iter = iter(code_offsets)
    for cls in b.classes:
        class_data_offsets.append(here())
        data += uleb128(0)  # static_fields_size
        data += uleb128(0)  # instance_fields_size
        data += uleb128(len(cls["methods"]))  # direct_methods_size
        data += uleb128(0)  # virtual_methods_size
        prev = 0
        for m in cls["methods"]:
            idx = m["idx"]
            data += uleb128(idx - prev)
            prev = idx
            data += uleb128(m["flags"])
            data += uleb128(next(code_iter))

    # map_list
    pad4(data)
    map_off = here()
    map_entries = [
        (0x0000, 1, 0),
        (0x0001, n_strings, string_ids_off),
        (0x0002, n_types, type_ids_off),
        (0x0003, n_protos, proto_ids_off),
        (0x0004, n_fields, field_ids_off),
        (0x0005, n_methods, method_ids_off),
        (0x0006, n_classes, class_defs_off),
        (0x1000, 1, map_off),
        (0x1001, len(type_list_offsets), min(type_list_offsets.values())),
        (0x2000, n_classes, class_data_offsets[0]),
        (0x2001, len(code_offsets), code_offsets[0]),
        (0x2002, n_strings, string_offsets[0]),
    ]
    map_entries.sort(key=lambda e: e[2])
    data += struct.pack("<I", len(map_entries))
    for typ, size, off in map_entries:
        data += struct.pack("<HHII", typ, 0, size, off)

    # --- id sections --------------------------------------------------
    string_ids = b"".join(struct.pack("<I", o) for o in string_offsets)
    type_ids = b"".join(struct.pack("<I", b.strings[d]) for d in
                        sorted(b.types, key=b.types.get))
    proto_ids = b"".join(
        struct.pack("<III", p["shorty"], p["ret"], type_list_offsets[p["id"]])
        for p in sorted(b.protos.values(), key=lambda p: p["id"]))
    field_ids = b"".join(struct.pack("<HHI", cls, name, typ) for cls, name, typ in
                         sorted(b.fields, key=b.fields.get))
    method_ids = b"".join(struct.pack("<HHI", cls, proto, name) for cls, name, proto in
                          sorted(b.methods, key=b.methods.get))
    class_defs = b"".join(
        struct.pack("<IIIIIIII", cls["type"], 0x0001, cls["super"], 0,
                    NO_INDEX, 0, class_data_offsets[i], 0)
        for i, cls in enumerate(b.classes))

    body = bytearray()
    body += string_ids + type_ids + proto_ids + field_ids + method_ids + class_defs
    assert len(body) == data_off - HEADER_SIZE, (len(body), data_off)
    body += data

    # --- header -------------------------------------------------------
    file_size = HEADER_SIZE + len(body)
    header = bytearray()
    header += b"dex\n035\x00"
    header += struct.pack("<I", 0)          # checksum
    header += b"\x00" * 20                  # signature
    header += struct.pack("<III", file_size, HEADER_SIZE, 0x12345678)
    header += struct.pack("<II", 0, 0)          # link_size, link_off
    header += struct.pack("<II", map_off, n_strings)  # map_off, string_ids_size
    header += struct.pack("<I", string_ids_off)
    header += struct.pack("<II", n_types, type_ids_off)
    header += struct.pack("<II", n_protos, proto_ids_off)
    header += struct.pack("<II", n_fields, field_ids_off)
    header += struct.pack("<II", n_methods, method_ids_off)
    header += struct.pack("<II", n_classes, class_defs_off)
    header += struct.pack("<II", len(data), data_off)
    assert len(header) == HEADER_SIZE, len(header)

    dex = bytearray(header)
    dex += body

    # ART's verifier rejects a size/off pair where the size is zero and the
    # offset is not, which is exactly what a misplaced header field looks like.
    for name, size_off in (("string", 0x38), ("type", 0x40), ("proto", 0x48),
                           ("field", 0x50), ("method", 0x58), ("class_defs", 0x60)):
        size, off = struct.unpack_from("<II", dex, size_off)
        assert size > 0, f"{name}-ids size is zero"
        assert off > 0, f"{name}-ids offset is zero"
    assert struct.unpack_from("<I", dex, 0x34)[0] == map_off
    # signature covers everything after itself, checksum everything after itself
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
