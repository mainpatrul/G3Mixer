from pathlib import Path
import subprocess,plistlib,struct
root=Path('build/test/Gain.vst3')
binary=root/'Contents/MacOS/Gain'
binary.parent.mkdir(parents=True,exist_ok=True)
(root/'Contents/Info.plist').write_bytes(plistlib.dumps(dict(CFBundleExecutable='Gain',CFBundleIdentifier='local.g3.test.gain',CFBundlePackageType='BNDL')))
subprocess.run(['clang++','-std=c++17','-bundle','-Ivendor','tools/vst-fixture.cpp','-o',binary],check=True)
subprocess.run(['codesign','--force','--sign','-',root],check=True)
host='build/console/G3Mixer.app/Contents/MacOS/g3-vst-host'
data=struct.pack('<ff',0.5,-0.5)*128*100
result=subprocess.run([host,root.absolute()],input=data,capture_output=True,timeout=10,check=True)
assert result.stdout==struct.pack('<II',0x47335633,0)+struct.pack('<ff',0.25,-0.125)*128*100
print('PASS 12800 stereo frames through macOS VST3 bundle, independent L/R gains')
