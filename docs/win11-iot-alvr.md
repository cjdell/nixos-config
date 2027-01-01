# win11-iot physical display and ALVR notes

## Environment and scope

- The VM is `win11-iot` on `kabylakeitx-nixos`; administer it over SSH at `192.168.49.177` using the credentials documented in `/ds-public/win11-iot/README.md`.
- The passed-through RTX 2060 and Quest-only USB device are preserved; HID devices remain on Linux. QEMU video was set to `none`, and the physical `PL2280H` display is used instead of the emulated QEMU display.
- The domain uses an `ich9` sound device at PCI slot `0e` with the host PipeWire socket at `/run/user/1000`; Windows reports `High Definition Audio Device` as `OK`.
- The virtual disk was expanded to 100 GiB and C:/NTFS was extended. Snapshot `before-c-resize` was created before the resize.

## Display and dashboard problems

- The virtual display was temporarily re-enabled as `ROOT\DISPLAY\0000` to make dashboard GUI capture and clicking possible, then disabled after testing. Its `Error` status means it is disabled, not that the RTX card failed.
- ALVR dashboard GUI processes must run in the interactive Administrator session, not SSH session 0. Session-0 launches produced OpenGL/`NoGlutinConfigs` failures.
- The dashboard was launched with `__GL_THREADED_OPTIMIZATIONS=0`; this avoided the OpenGL failure without changing global NVIDIA settings.
- PsExec became unreliable with `Error creating key file ... The handle is invalid`. It is not needed for the final ALVR connection; use the interactive console for GUI work and SSH for ADB, process, and network checks.
- The primary-display flag cannot be queried reliably from SSH session 0. Confirm `PL2280H` as primary in the interactive Windows display settings if needed.

## ALVR installation

- Installed the official ALVR 20.14.1 Windows streamer, launcher, and Quest client packages. Files are under `C:\ALVR`; the Quest APK is `C:\ALVR\alvr_client_android.apk`.
- `openvrpaths.vrpath` contains the external ALVR driver at `C:\ALVR\`. SteamVR loads `C:\ALVR\bin\win64\driver_alvr_server.dll`, and the ALVR HMD is active.
- The dashboard listens on `0.0.0.0:8082`; the required Windows firewall rules for ALVR and ADB ports are configured.

## Wired Quest connection

- ADB sees Quest serial `1PASH9ATV69467`. The saved domain is `/ds-public/win11-iot/win11-iot-zvol-rtx-quest-usb-audio.xml`; `/tmp/opencode/quest-usb-current.xml` is the hotplug helper if the headset re-enumerates after a VM reboot.
- ALVR wired mode uses ADB forwarding to localhost, not the Quest LAN address. The required forwards are `adb forward tcp:9943 tcp:9943` and `adb forward tcp:9944 tcp:9944`.
- Enable **Wired Connection** in the ALVR dashboard and trust `client.wired`. The server then connects to `127.0.0.1`; manual LAN-IP entries are unnecessary for this wired setup.
- The initial blocker was Quest power state, not the PC. The ALVR activity had `mResumed=false` and `mStopped=true`, while `dumpsys power` showed `mWakefulness=Asleep`. Launching ALVR while asleep caused it to pause immediately.
- Wake the headset and keep it awake with `adb shell svc power stayon true` and `adb shell input keyevent 224`. The ALVR activity then reports `mResumed=true`, and the server establishes both TCP connections.
- If the headset sleeps again, repeat the wake commands. ALVR reconnects automatically; a physical button/controller test is still required to confirm controller input end to end.

## Verification

- `C:\Users\Administrator\Downloads\alvr_streamer_windows\session.json` reports `client.wired` as `Streaming` with `current_ip=127.0.0.1`. The `C:\ALVR\session.json` copy is not the active session file.
- `Get-NetTCPConnection` shows established connections from `vrserver.exe` to `127.0.0.1:9943` and `127.0.0.1:9944`.
- Quest logcat contains `Stream starting` and `Connected to server`; SteamVR logs show the ALVR driver and HMD loaded successfully.
