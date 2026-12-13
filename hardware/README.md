# Build the MechMote sensor

You can take your first measurement with just a XIAO and a USB cable. The board carries the microphone and the three-axis accelerometer. The case gives it a repeatable mounting position, and an optional rechargeable cell lets you remove the cable while measuring. The sensor attaches to the outside of the machine. All measurement data travels to the iPhone over Bluetooth.

[![Exploded CAD view of the snap-on lid, XIAO, battery, magnets and base](assembly.webp)](assembly.mp4)

[Watch or download the assembly animation (MP4)](assembly.mp4) · [Print the base](base.stl) · [Print the lid](lid.stl) · [Open both parts in CAD (STEP)](enclosure.step) · [Render credits](credits.md)

## Parts

| Item | What to use |
|---|---|
| Sensor | One original **Seeed Studio XIAO nRF52840 Sense**, SKU **102010469**, with bare edge pads. The enclosure fits the 21 × 17.8 mm board without soldered pin headers. The firmware installer checks for this specific Sense model. [Seeed board and ordering details](https://www.seeedstudio.com/Seeed-XIAO-BLE-Sense-nRF52840-p-5253.html) |
| Phone and cable | A USB-C iPhone running iOS 17 or later, the MechMote Debug app and a USB-C **data** cable for firmware installation. For USB-powered measurements, a USB supply can power the board after setup. [Build the iPhone app](../docs/first-run.md) |
| Case | One printed base and one printed lid. They snap together. The lid has openings for the microphone and LEDs and a 2 mm access hole for the board's RESET switch. |
| Magnetic mount, optional | Two rectangular neodymium magnets, **19 × 9 × 2 mm** each, and thin electrical insulating tape. A rigid external clamp is another mounting option. |
| Battery, optional | One protected, prewired **3.7 V single-cell Li-Po**. The design uses a **150 mAh, 21 × 20 × 5 mm** pack. Check the actual pack, including its protection circuit and leads, against the space available. For this build you also need a multimeter, soldering tools and thin mounting tape. [Seeed power specifications, §4.1.4](https://files.seeedstudio.com/wiki/XIAO/Seeed-Studio-XIAO-Series-SOM-Datasheet.pdf#page=19) |

## Check the bare board over USB first

1. Plug the XIAO into the unlocked iPhone. On a new board, choose **Install firmware → First install** in MechMote, then tap **Cable connected**. With the USB connector at the top and the components facing you, press the small RESET switch to its left twice quickly.
2. Tap **Choose XIAO drive**, select the drive itself under **Browse → Locations**, then tap **Open**. Tap **Install MechMote firmware** and enter your chosen six-digit PIN twice. The drive disappears when the board restarts. Leave the board powered and follow the Bluetooth verification in the app.
3. Choose **Start live measurement**. Rest the board on a firm, nonconductive surface and tap the surface nearby. Look for a short change in vibration. A clap nearby should also register on the sound level. Once you have seen both channels respond, unplug USB for assembly.

For a sensor that already has a PIN, **Connect sensor** uses its existing registration and **Update** preserves it. Keep the PIN for the next phone you want to connect.

## Print the snap-fit case

Import both STLs in **millimetres at 100% scale**. The assembled case measures approximately **47.2 × 24.5 × 11.6 mm**. The base prints floor-down and the lid prints outer-face-down, with its retaining ribs pointing up. The STL files already have these orientations and the geometry is designed to print without supports.

A starting FDM profile is PETG, a 0.4 mm nozzle, 0.2 mm layers, three perimeters and 20% infill. With a 0.2 mm first layer and supports disabled, PrusaSlicer 2.9.8 produced 50 layers for the base and 28 for the lid. Check the snap fit on your first print. Clear stringing from the snap rails, USB opening, microphone port and RESET access hole. With USB unplugged, dry-fit the bare board on its two ledges and close the lid. It should close by hand, hold the board still and let the USB plug seat fully. A fingernail slot on the short end releases the lid.

## Wire the optional cell

For USB-only operation, leave the battery pads empty and go straight to assembly. The microphone and accelerometer need no external wiring.

[![Underside of the original Sense, USB at top. The right-hand callouts mark BAT− above BAT+.](sense-back-pinout.png)](sense-back-pinout.png)

*Underside of the original Sense. Select the diagram to zoom in. [Seeed Studio, CC BY-SA 4.0](credits.md).*

1. Unplug USB. Use a protected cell with factory-attached leads and a charge-current rating compatible with the board. Seeed documents approximately 50 mA and 100 mA charge-current settings. The pack's datasheet determines what it can accept. [Seeed charging guidance](https://wiki.seeedstudio.com/XIAO_BLE/#battery-charging-current)
2. Turn the board **underside up, USB connector at the top**. Locate the two rectangular pads just inside the right-hand row of edge contacts. The upper pad, nearer USB, is **BAT−**. The pad immediately below it is **BAT+**. Match the markings on your board to the manufacturer's annotated rear view. [Original Sense underside and battery pad diagram](https://files.seeedstudio.com/wiki/XIAO-BLE/XIAO_nRF52840_Sense_back_pinout.png)
3. Verify the lead polarity with the multimeter. Work on one lead at a time and keep the other insulated. Solder the negative lead to **BAT−** and the positive lead to **BAT+**. Solder to the board pads only. Insulate exposed joints and route the leads so pulling on the cable cannot lift a pad. The board becomes live as soon as the cell is connected.

## Assemble and mount

1. If using magnets, seat one in each pocket from inside the base. Secure each in place and cover its conductive top face with insulating tape. Check that neither moves and the tape lies flat. Only 0.6 mm of plastic separates the magnets from the mounting surface.
2. Place the board component-side up on the ledges, with USB-C facing the side cutout. If fitted, place the cell in the adjacent bay with its protected lead end facing the board. Secure it with thin mounting tape. Route the leads through the gap between the supports and under the board, clear of the snap rails. The cell should lie flat without compression.
3. Align the microphone opening and LED slot over the board. Press the lid edges until the snaps engage. If the lid meets resistance, reopen it and inspect the wire routing and component clearance. The USB plug should still seat fully. For later firmware updates, open the lid to reach RESET directly or use a blunt nonconductive tip through the RESET hole beside USB. Keep the microphone port clear.
4. With the machine off, secure the case flat against a **stationary housing**. Check retention by hand and route any USB cable clear of moving parts. Power the sensor and repeat the tap test before running the machine. For comparisons, mark the position and orientation and use the same attachment method each time. A shift in the mount can change the vibration reading.

When a cell is detected, the app estimates its charge from voltage. With USB power alone it can show USB without a percentage. Runtime depends on the cell and measurement activity and has not been measured for this build.

## Modify the enclosure

Open [enclosure.step](enclosure.step) in a CAD editor to inspect both solids in their assembled positions. For a parametric change, edit the dimensions in [enclosure.py](enclosure.py). With FreeCAD's command-line executable on your path, run this from the repository root to write a new pair of print-oriented STLs and the assembled STEP into a separate directory.

```sh
MECHMOTE_OUT=build/enclosure freecadcmd hardware/enclosure.py
```

The as-published STL files were checked as closed meshes. Rebuilding with FreeCAD 26.3 reproduced the two original CAD solids. The precise choice of triangles may vary by CAD version. [Case design license](LICENSE)
