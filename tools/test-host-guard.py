"""Exercise the child protocol without opening HID or writing to the device."""
import pathlib, sys
import subprocess

build = pathlib.Path(__file__).resolve().parents[1] / "build"
paths = [build / folder / "G3Mixer.app/Contents/MacOS/g3-host-guard" for folder in ("dist", "console", "")]
guard = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else next((p for p in paths if p.is_file()), None)
if not guard:
    sys.exit("Build G3 Mixer before running tests")
enter = ["c40b0000030b10010012ff", "c40b000003022100000bff", "c40b000003032100000aff"]
restore = ["c40b00000302216400a7fe", "c40b00000303216400a6fe", "c40b0000030b10000013ff"]

def dry(commands):
    result = subprocess.run([str(guard), "--dry-run"], input=commands, capture_output=True, text=True, timeout=8, check=True)
    frames = [line.removeprefix("DRY ") for line in result.stderr.splitlines()]
    return result.stdout.splitlines(), frames

lines, frames = dry("")
assert lines == ["READY", "RESTORED"] and frames == []
lines, frames = dry("HOST\nBEAT\nRESTORE\n")
assert lines == ["READY", "HOST", "RESTORED"] and frames == enter + restore
lines, frames = dry("HOST\n")
assert frames == enter + restore  # EOF restores without an explicit stop command.
lines, frames = dry(f"HOST\nDISPLAY {0x2047} 1\nDISPLAY {0x2036} 36\nDISPLAY {0x2103} 0\nDISPLAY {0x2036} 101\nRESTORE\n")
assert lines == ["READY","HOST","DISPLAY","DISPLAY","INVALID","INVALID","RESTORED"]
assert len(frames) == 8 and frames[3].startswith("c40b00000347200100") and frames[4].startswith("c40b00000336202400")
lines, frames = dry("HOST\nDISPLAY 8227 0\nDISPLAY 8227 100\nDISPLAY 8227 101\nRESTORE\n")
assert lines[2:5] == ["DISPLAY","DISPLAY","INVALID"] and frames[4].startswith("c40b00000323206400")
for address in [0x2027,0x2029,0x2028,0x203b,0x203c,0x2049,0x204c,0x204f,0x2052]:
    lines, frames = dry("HOST\n" + "".join(f"DISPLAY {address} {i}\n" for i in range(9)) + "RESTORE\n")
    assert lines[2:10] == ["DISPLAY"]*8 and lines[10] == "INVALID"
    for i, frame in enumerate(frames[3:-3]):
        raw = bytes.fromhex(frame)
        assert int.from_bytes(raw[5:7],"little")==address and raw[7:9]==bytes([i,0])
        assert (sum(raw[:-2])+int.from_bytes(raw[-2:],"little"))%65536==0
print("PASS all 72 palette commands and invalid index rejection")
child = subprocess.Popen([str(guard), "--dry-run"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
assert child.stdout.readline().strip() == "READY"
child.stdin.write("HOST\n"); child.stdin.flush()
assert child.stdout.readline().strip() == "HOST"
child.wait(timeout=6)  # Keep stdin open, deliberately withhold the heartbeat.
assert child.stdout.read().strip() == "RESTORED"
assert [line.removeprefix("DRY ") for line in child.stderr.read().splitlines()] == enter + restore
child.stdin.close()
print("PASS dry-run: no writes before HOST, exact Windows frames, normal restore, EOF/crash restore, heartbeat timeout restore. No hardware writes made.")

for addr,limit in [(0x2022,1),(0x2024,10),(0x2056,1),(0x205b,1),
                   (0x204a,2),(0x204d,2),(0x2050,2),(0x2053,2)]:
    lines,frames = dry("HOST\n"+"".join(f"DISPLAY {addr} {i}\n" for i in range(limit+2))+"RESTORE\n")
    assert lines[2:] == ["DISPLAY"]*(limit+1)+["INVALID","RESTORED"]
    for i,frame in enumerate(frames[3:4+limit]):
        payload = bytes.fromhex(frame)
        assert payload[5:9] == addr.to_bytes(2,'little') + bytes([i,0])
        assert (sum(payload[:-2])+int.from_bytes(payload[-2:],'little'))%65536 == 0
    if limit == 2:
        assert frames[-4:-1] == restore and frames[-1] == frames[4]
for addr in (0x2058,0x2059,0x205e,0x205f,0x2039,0x203a,0x204b):
    assert dry(f"HOST\nDISPLAY {addr} 1\nRESTORE\n")[0][2] == "INVALID"
print("PASS ring, inactive keys, pad states, idle cleanup and blocked control writes")
lines,frames=dry("HOST\n"+"".join(f"CONTROL {addr} {value}\n" for addr,value in [(0x2058,0),(0x2058,1),(0x205e,0),(0x205e,1),(0x205e,2),(0x2058,2),(0x205e,3),(0x2102,1),(0x205f,2)])+"RESTORE\n")
assert lines == ["READY","HOST"]+["CONTROL"]*5+["INVALID"]*4+["RESTORED"]
assert frames[5:8] == ["c40b0000035e200000b0fe","c40b0000035e200100affe","c40b0000035e200200aefe"]
assert dry("CONTROL 8280 1\n")[1] == []
print("PASS explicit Monitor and standard NR controls only in HOST, Windows NR packets")

lines,frames = dry("HOST\nROUTER\nROUTER\n")
assert lines == ["READY","HOST","ROUTER","FAILED","RESTORED"] and frames == enter + restore
print("PASS simulated Router lease, duplicate rejection and pipe closure")
