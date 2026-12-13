# First run on iPhone

If MechMote is already on your phone, skip to [Set up a sensor](#set-up-a-sensor). You can also choose **Try demo** on the welcome screen to explore a recorded speaker sweep. The steps below use app 0.4.0 (build 97) and firmware `0.3.0-dev4`.

## Run the app from source

1. On a Mac, install Xcode with iOS support and install Rust using rustup. The project was built with Xcode 26.1. If Xcode reports a missing Metal compiler, install **Metal Toolchain** in **Xcode → Settings → Components**. [Rust installation](https://rustup.rs/) · [Xcode components](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)
2. From the repository root, prepare the Rust library used by the app. These commands cover an iPhone and an Apple silicon iPhone simulator.

   ```sh
   rustup toolchain install 1.91.1
   rustup target add --toolchain 1.91.1 aarch64-apple-ios aarch64-apple-ios-sim
   open ios/MechMote.xcodeproj
   ```

3. For a physical iPhone, sign in with your Apple Account in Xcode. Create `ios/Signing.local.xcconfig` with your own team ID and unique bundle identifier. Git ignores this local file.

   ```xcconfig
   DEVELOPMENT_TEAM = YOUR_TEAM_ID
   MECHMOTE_BUNDLE_ID = com.example.yourname.MechMote
   ```

4. Select the **MechMote** scheme and your iPhone (iOS 17 or later). Enable Developer Mode on the phone if prompted, then run **Debug**. For the demo alone, select an iPhone simulator. Debug includes the firmware template for a cable installation. [Apple’s Developer Mode guide](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)

## Set up a sensor

**Already registered?** Choose **Connect sensor → Start scanning**, select the sensor if prompted and enter its existing six-digit PIN. To move to another iPhone, first tap **Sensor → Disconnect** on the connected phone, then follow the same steps on the new one. **Remember this MechMote** saves the PIN in that phone’s Keychain. **Auto-connect** reconnects to the remembered sensor.

**New board?** Use the original XIAO nRF52840 Sense, a USB-C iPhone and a USB-C data cable. Keep the board’s RESET switch accessible until setup is complete. [Hardware and assembly guide](../hardware/README.md)

1. Disconnect the iPhone from the Mac. Open MechMote, choose **Install firmware → First install**, and plug the board into the unlocked iPhone. Allow the accessory if asked. Tap **Cable connected**.
2. Press the board’s RESET switch twice quickly. Tap **Choose XIAO drive**. Under **Browse → Locations**, open the board’s drive and tap **Open**. Its top folder contains `INFO_UF2.TXT`.
3. After **Bootloader detected**, tap **Install MechMote firmware**. Choose and confirm your six-digit PIN in the popup, then tap **Install**. Keep the board powered. Its USB drive disappears as the board restarts.
4. Allow Bluetooth access. The app scans for the restarted sensor and verifies the installation. Select your sensor if several appear. At **PIN verified**, tap **Start live measurement** to enable the microphone and accelerometer.
5. Wait for **Firmware verified** and the first sound (dBFS) and vibration (mm/s²) readings. Gently tap the table beside the sensor to check the response. Tap **Open Live** to see **Levels** and **Spectrum**.

## Capture and inspect one measurement

1. With a connected sensor, tap **Start live measurement** if readings are off. In **Levels**, watch the two RMS readings and check **Receiving sound and vibration** above the graphs. [Watch the live start](media/live-levels.mp4)
2. Select **Spectrum**. Sound occupies the upper frequency plot and vibration the lower one. Both cover the last 12 seconds. The line below the plots reports stream gaps when detected. [Watch the live spectrum](media/live-spectrum.mp4)
3. Tap **Record**. On the first recording, confirm **Recordings include sound**. Let the timer run, then tap **Stop**. In the filmed session, this opened **Quick recording** with a 6.3-second timeline. [Watch recording and saving](media/quick-recording.mp4)
4. Drag the bottom slider in **Levels**, then choose **Spectrum** and drag it again. The full recording stays in view while the cursor moves. Tap **Done** to return to Live. [Watch the replay controls](media/recording-replay.mp4)

## If setup stalls

| What you see | What to do |
|---|---|
| No XIAO drive | Unlock the iPhone, check the data cable and double-press RESET again. Choose the root of the external drive. The installer checks the original Sense board ID and factory S140 7.3.0 radio firmware. |
| A registered board refuses first install | **Update** keeps its existing PIN. To replace a forgotten PIN, reconnect by cable, choose **Take ownership**, and confirm **Erase history on this sensor and replace its PIN**. This erases the sensor’s stored history. |
| Waiting for connection or verification | Keep the XIAO powered, disconnect any other connected phone and select **Try again**. If prompted to wait after unsuccessful PIN attempts, allow the cooldown to finish. **Sensor → Copy diagnostics** provides the reported connection state. |

## Rebuild and verify the firmware

The regular Debug build uses the bundled template. To reproduce it from source on an Apple silicon Mac, also install Python 3 and Arduino CLI (tested with 1.3.1). From the repository root, run the following with the Rust toolchain from step 2 already installed.

```sh
index=https://files.seeedstudio.com/arduino/package_seeeduino_boards_index.json
arduino-cli core update-index --additional-urls "$index"
arduino-cli core install Seeeduino:nrf52@1.1.13 --additional-urls "$index"
rustup target add --toolchain 1.91.1 thumbv7em-none-eabihf
tools/dev-check
```

The check builds the firmware, compares its application bytes with the bundled template, runs the host tests and builds the iOS app. It can run with the board unplugged. Use the iPhone installer to personalize the template and keep any personalized firmware file private.
