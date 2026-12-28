# alderlake-thinkpad ALVR notes

- 2026-12-28: ALVR 20.14.1 fixes were committed as `7358eae5` and deployed locally to alderlake-thinkpad with remote builders disabled.
- The Vulkan-to-VAAPI mapping and Intel modifier fixes are in place; captured frames are readable, but encoded-image quality is still bad.
- Measured streaming averaged roughly 44–45 client FPS rather than a sustained 72 FPS, with no packet loss observed; the Speed preset and disabling server pacing did not improve the average.
- Next investigation: encoded-image quality and sustained frame rate. The current configuration is Balanced VAAPI at 1440×1600 per eye, 72 Hz, 200 Mbps, with game audio and microphone enabled.
