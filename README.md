# MechMote

MechMote shows what a machine **sounds like** and **how its housing vibrates** on the same timeline. A Seeed Studio XIAO nRF52840 Sense sits on the housing and sends both signals over Bluetooth to an iPhone. You can watch the levels live, record a run, and compare it with another measurement taken at the same spot.

[MechMote on Synatello](https://synatello.com/#/mechmote) · [Build the sensor and print the case](hardware/README.md) · [Run the iPhone app and connect a board](docs/first-run.md)

## From sensor samples to replay

These clips follow one session on an iPhone 15 Pro Max. In **Live → Spectrum**, two frequency plots scroll together. Opening the saved measurement changes how you read them. Its entire timeline fits on screen, and dragging the bottom slider moves a cursor through both plots.

<a href="docs/media/live-spectrum.mp4"><img src="docs/media/live-spectrum.jpg" width="240" alt="Live sound and vibration spectrograms with their sample rates, BLE throughput and the session gap counter."></a>
<a href="docs/media/recording-replay.mp4"><img src="docs/media/recording-spectrum.jpg" width="240" alt="A saved 6.3-second measurement with a cursor across the two spectrograms and a playback slider below."></a>

| What the recording shows | Watch |
|---|---|
| An explicit start enables the sensors. The iPhone begins receiving data and displays vibration and sound RMS in 40 ms windows. | [Start and live levels · 8 s](docs/media/live-levels.mp4) |
| The live spectrum labels the two incoming sample rates as 16.0 kSa/s for sound and 0.42 kSa/s for vibration. The screen also reports throughput and gaps detected during the session. | [Dual spectrogram · 6 s](docs/media/live-spectrum.mp4) |
| Recording has its own start and stop. Stopping opens the saved run with whole-recording RMS and both time traces. | [Record and save · 11 s](docs/media/quick-recording.mp4) |
| Scrubbing the saved run selects an instant on both traces. Switching to Spectrum keeps the selected time. | [Inspect a saved measurement · 11.5 s](docs/media/recording-replay.mp4) |

## A first experiment

A kitchen extractor fan has a low setting that rattles and a high setting that sounds smoother. Is the difference mostly in the air, or can you also see it in the housing?

1. With the fan off, attach the sensor to a stationary part of the housing. Mark the position. Open **Live** and tap **Start live measurement**.
2. Select **Levels** to see how strongly the housing vibrates and how much sound reaches the microphone. Select **Spectrum** to see which frequencies persist. Record one steady interval at low speed and a second at high speed, leaving the mount and microphone opening in the same position.
3. In **Measurements**, open the low-speed recording and choose **Compare with…**. Select the high-speed run and use **Comparison range** to pick two steady intervals. Compare the vibration RMS in **mm/s²**, the change in sound level in **dB**, and the frequencies visible in each channel. You can return to either recording and move the playback cursor to inspect the moment the fan stops.

A band that appears in both channels at one speed is something you can test again. Speed, load, room noise and mounting all affect the result. The app preserves gaps in received data and flags limits on comparisons. Use the traces to choose what to investigate next.

## Choose a starting point

| What you have | What to do |
|---|---|
| A Mac and no sensor | Run the app in the iPhone simulator and select **Try demo**. The 16-second speaker sweep replays measurements recorded with a real XIAO. [Build the app](docs/first-run.md) |
| An original XIAO nRF52840 Sense and a USB-C iPhone | Install the app from source on the phone. Use a USB-C data cable for the first firmware installation, choose your own six-digit PIN, then start a live measurement over Bluetooth. USB power is enough for the first run. [First installation](docs/first-run.md#set-up-a-sensor) |
| A 3D printer | Print one base and one lid. The case is 47.2 × 24.5 × 11.6 mm assembled. It snaps closed and has a small hole for the board's RESET switch. The cell and magnets are optional. [Parts, wiring and print orientation](hardware/README.md) |
| A sensor that already has a PIN | Choose **Connect sensor** and use its existing PIN. A cable **Update** preserves the registration. [Connection and recovery](docs/first-run.md) |

## Inside the sensor

<a href="hardware/assembly.mp4"><picture><source media="(prefers-reduced-motion: reduce)" srcset="hardware/assembly.webp"><img src="hardware/assembly-loop.webp" width="720" alt="The snap-fit case opens to show the XIAO beside the battery, the battery leads beneath the board, and two magnets in the base."></picture></a>

[Watch the 12-second assembly film (MP4)](hardware/assembly.mp4) · [Base STL](hardware/base.stl) · [Lid STL](hardware/lid.stl) · [Editable enclosure STEP](hardware/enclosure.step) · [Render credits](hardware/credits.md)

## Data and privacy

Live measurements use the sensor's microphone and accelerometer after PIN authentication and an explicit start. **Record** saves the received samples on the phone. Playback, comparison and ZIP export work locally. An exported measurement can contain intelligible speech from near the sensor. **Remember** stores the sensor PIN in the phone's Keychain for reconnects.

## Release and source

This source release contains **iOS 0.4.0 (build 97)** and the development firmware **0.3.0-dev4** for the original Sense. Debug includes a blank firmware template that the installer personalizes on the phone. Release builds omit the template. The cable installation, authenticated live measurements and battery telemetry have been exercised with an iPhone 15 Pro Max and an original Sense. Independent security review and extended acquisition testing remain open. [Build and verification instructions](docs/first-run.md)

| Directory | Contents |
|---|---|
| [hardware](hardware/README.md) | Assembly guide, printable parts, CAD and animation |
| [ios](ios) | SwiftUI app, Bluetooth client, replay and comparison |
| [firmware](firmware) | Sensor acquisition, DSP, power reporting and secure BLE transport |
| [security](security) | Shared PIN authentication and encrypted-session library |
| [tools](tools) | Reproducible build check and measurement analysis tools |

The project software uses MIT and the case design uses CERN-OHL-P-2.0. The enclosure animation and its previews use CC BY-SA 4.0 and incorporate Seeed Studio's board model and photograph. Third-party firmware components carry their own notices. [Software license](LICENSE) · [Hardware license](hardware/LICENSE) · [Media credits](hardware/credits.md) · [Firmware notices](ios/MechMote/Resources/FirmwareNotices.txt)
