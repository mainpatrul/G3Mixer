from pathlib import Path
import tempfile,subprocess,struct
plugin=Path("build/fixture/Gain_artefacts/Release/VST3/Gain.vst3").resolve()
with tempfile.TemporaryDirectory() as tmp:
 state=Path(tmp)/"state"
 for n in range(2):
    block=struct.pack("<ff",0.5,-0.25)*128
    for i in range(2):
        r=subprocess.run(["build/fx/g3-fx",plugin,state,Path(tmp)/"editor"],input=block,capture_output=True,timeout=10)
        assert r.returncode==0,(r.returncode,r.stderr[:300])
        block=r.stdout[8:]
    assert block==struct.pack("<ff",0.125,-0.0625)*128
    assert state.stat().st_size>0
    print("PASS two inserts, stereo gain, preset",state.stat().st_size)
