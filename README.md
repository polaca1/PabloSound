# Pablo Sound

**Wide, physical stereo using your Mac and an external display.** A local audio router that assigns left and right channels to speakers according to your display arrangement.

## What it does

- Automatically maps an integrated Mac display and one external HDMI/DisplayPort display arranged side by side to left and right audio outputs.
- Provides shared master level, independent speaker attenuation, live meters and explicit test tones.
- Supports optional outer-channel routing and a shared inner center where both outputs report two channels.
- Natural mode preserves the original channel mix; optional widening modes alter the balance and can color the sound.
- Optional microphone-assisted relative calibration and exportable technical diagnostics.

## Requirements and limitations

Apple Silicon Mac, macOS 26 or later, one integrated display and exactly one external display with a working, uniquely identifiable HDMI/DisplayPort audio output. Configure the displays horizontally in System Settings. Mirrored, vertically stacked, clamshell, multi-monitor, Bluetooth-only and arbitrary speaker-pair layouts are not supported. Xcode 26 or later with command-line tools and Python 3 are needed to build. The current UI is in Spanish.

Actual speaker mapping depends on device firmware; two reported logical channels do not guarantee distinct physical speakers. Independent clocks, device latency, room acoustics, and DRM can limit quality. This is not a surround-sound system or a tool for separating tracks. Start at low volume.

## Quick start

1. Unzip the release and move Pablo Sound.app to Applications. Open **Guía rápida / Quick start** in the window or menu bar.
2. Connect and arrange the displays side by side, then select **Activar estéreo**. Accept the system-audio permission if prompted; it is only requested when you activate routing.
3. Test left/right at low volume, leave width on Natural initially, and adjust both speaker trims as needed. The inner-center setting starts at zero; experiment only if your outputs support it.
4. The optional **Calibrar con micrófono** uses the default input and synthetic test noise when you explicitly start calibration. Allow microphone access if you choose this feature. Review the recommendation before applying it.
5. Press **Restaurar audio** or quit to return to normal audio.

Do not use Pablo Mixer simultaneously. The router has a bounded recovery mechanism for temporary Core Audio enumeration failures and endpoint changes; actual disconnect/reconnect behavior still needs physical testing.

## Build and verification

Run `./build.sh`. It compiles native SwiftUI/Core Audio source and the original editable Icon Composer artwork, signs the app ad hoc, verifies the signature, and executes the synthetic matrix, diagnostic and reconnect tests. The release ZIP is written to `build/`. No GUI launch, installation, actual sound or microphone capture is needed for these tests.

The build is Apple Silicon, **ad-hoc signed, not Developer ID signed or notarized**. macOS may block it; you can inspect and compile the source yourself. Do not disable system security protections.

## Privacy

Audio is processed locally and transiently, without audio recording or network upload. Calibration requires explicit microphone activation and records no audio file. Settings stay on the Mac; numeric synthetic test reports may be written locally. Diagnostic export is user-initiated and includes technical state, timing and signal-level summaries instead of audio content or raw device identifiers. Review it before sharing.

The included icon is composed of original vector channel and wave shapes and needs no external asset package.

## Español

Enrutador estéreo local para un Mac y un monitor HDMI/DisplayPort con sonido. La guía rápida de la app explica cómo colocar las dos pantallas, activar el permiso de audio, probar ambos canales y restaurar el sonido. La calibración con micrófono es opcional; usa Natural para evitar coloración.

## Status

Public preview 0.6.12, based on the 0.6.11 recovery candidate. Synthetic tests validate digital processing and recovery state logic, not the acoustic results or a real hardware reconnect. No license grant is included.
