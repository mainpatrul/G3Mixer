#!/usr/bin/env python3
"""Dump G3 USB traffic from a USBPcap/Wireshark capture.

Usage:
    ./tools/parse_usbpcap.py g3-full.pcapng [--addr 2.1] [--only-interrupt]

Auto-detects the G3 bus/address from its device descriptor (VID 0x352f).
Requires tshark (brew install wireshark).
"""
import subprocess
import sys

VID = 0x352F
FIELDS = [
    "frame.number",
    "frame.time_relative",
    "usb.bus_id",
    "usb.device_address",
    "usb.urb_type",
    "usb.endpoint_address",
    "usb.transfer_type",
    "usb.capdata",
    "usb.data_fragment",
    "usbhid.data",
    "usb.bmRequestType",
    "usb.setup.bRequest",
    "usb.setup.wValue",
    "usb.setup.wIndex",
    "usb.setup.wLength",
]


def run_tshark(path, display_filter):
    cmd = ["tshark", "-r", path, "-Y", display_filter,
           "-T", "fields", "-E", "separator=|", "-E", "occurrence=a"]
    for f in FIELDS:
        cmd += ["-e", f]
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(out.stderr.strip() or "tshark failed")
    for line in out.stdout.splitlines():
        yield dict(zip(FIELDS, line.split("|")))


def total_packets(path):
    out = subprocess.run(["capinfos", "-c", "-M", path], capture_output=True, text=True)
    for line in out.stdout.splitlines():
        if "Number of packets" in line:
            return line.split(":")[-1].strip()
    return "?"


def hexbytes(s):
    return bytes.fromhex(s.replace(":", "").replace(" ", "")) if s else b""


def maono_decode(b):
    if len(b) < 8 or b[0] != 0xC4:
        return None
    ln = int.from_bytes(b[1:3], "little")
    if ln < 8 or len(b) < ln:
        return None
    body = b[:ln]
    csum = int.from_bytes(body[-2:], "little")
    calc = (-sum(body[:-2])) & 0xFFFF
    ok = "csum ok" if csum == calc else "csum BAD"
    typ = body[4]
    words = [int.from_bytes(body[i:i + 2], "little") for i in range(5, len(body) - 2, 2)]
    return f"Maono type={typ} words={words} {ok}"


def find_g3(path):
    seen = {}
    for r in run_tshark(path, f"usb.idVendor == {VID}"):
        key = (r["usb.bus_id"], r["usb.device_address"])
        seen[key] = seen.get(key, 0) + 1
    return seen


def main():
    path = sys.argv[1]
    only_int = "--only-interrupt" in sys.argv
    addr_arg = None
    if "--addr" in sys.argv:
        addr_arg = sys.argv[sys.argv.index("--addr") + 1]

    print(f"# file: {path}  packets: {total_packets(path)}", file=sys.stderr)

    if addr_arg:
        pairs = [tuple(addr_arg.split("."))]
    else:
        pairs = list(find_g3(path))
        print(f"# G3 descriptor seen at bus.device: {pairs}", file=sys.stderr)
    if not pairs:
        print("# no G3 descriptor found; dumping whole file", file=sys.stderr)

    if pairs:
        flt = " || ".join(f"(usb.bus_id == {b} && usb.device_address == {a})" for b, a in pairs)
    else:
        flt = "usb.transfer_type"
    if only_int:
        flt = f"({flt}) && usb.transfer_type == 0x01"

    for r in run_tshark(path, flt):
        cap = hexbytes(r["usb.capdata"] or r["usb.data_fragment"] or r["usbhid.data"])
        setup = ""
        if r["usb.setup.bRequest"]:
            setup = (f"setup bm={r['usb.bmRequestType']} req={r['usb.setup.bRequest']} "
                     f"val={r['usb.setup.wValue']} idx={r['usb.setup.wIndex']} len={r['usb.setup.wLength']}")
        if not cap and not setup:
            continue
        ep = r["usb.endpoint_address"]
        direction = "IN " if ep and int(ep, 16) & 0x80 else "OUT"
        line = (f"{float(r['frame.time_relative']):9.3f} bus{r['usb.bus_id']} dev{r['usb.device_address']} "
                f"{r['usb.urb_type']:1} ep={ep:>4} {direction} {cap.hex(' ')}")
        dec = maono_decode(cap)
        if dec:
            line += f"   <- {dec}"
        if setup:
            line += f"   [{setup}]"
        print(line)


if __name__ == "__main__":
    main()
