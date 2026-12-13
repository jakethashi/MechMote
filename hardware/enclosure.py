"""Build the two printable shells for the MechMote snap-fit enclosure.

From the MechMote project directory, run with FreeCAD's command-line binary:

    MECHMOTE_OUT=build/enclosure freecadcmd hardware/enclosure.py

The two STLs are oriented for printing. enclosure.step contains the two parts
in their assembled positions. All dimensions below are in millimetres. The
origin is the inner floor corner. The board sits beside the cell, with its USB-C
connector facing the negative Y wall. Board features use the distance from the
USB edge (u) and the long edge on the reset-switch side (v).
"""
import os
from pathlib import Path

import MeshPart
import Part
from FreeCAD import Vector as V

# ---------------------------------------------------------------- parameters
# Board: outline from Seeed's KiCad file, thickness and USB height from Seeed's
# STEP model. Measure pcb_t on your own board before printing.
pcb_l, pcb_w = 20.955, 17.78
pcb_t = 1.25
usb_h = 3.21

# The reference protected cell measures 21 x 20 x 5 mm. Its 20 mm side
# runs across the depth of the cavity set by the board length.
bat_l, bat_t = 21.0, 5.0
bat_clear = 0.5       # air between the battery and the lid skirt above its edges

# Magnets: two blocks 19 x 9 x 2 mm, one at each end, long side across the box.
# Each sits in a pocket in the floor, closed from below by `skin`.
mag_l, mag_w, mag_h = 19.0, 9.0, 2.0
mag_fit = 0.3         # pocket is this much longer and wider than the magnet
skin = 0.6

# Shell
wall, lid_t = 1.6, 1.6
r_out, r_in = 3.0, 1.2
fit = 0.15            # gap between lid skirt and walls, per side
standoff = 2.0        # board underside above the floor (room for battery wires)
clamp_gap = 0.0       # lid ribs to board top; raise if the lid does not close
skirt_h, skirt_t = 1.7, 1.2
snap_h, snap_flat = 0.40, 0.30   # lid ridge; engagement = snap_h - fit

# Board features, (u, v) in mm
mic_uv, mic_d = (19.1, 14.3), 2.4
led_uv = (2.79, 14.605)          # RGB LED; the charge LED is at u = 0.64
reset_uv, reset_d = (1.905, 3.175), 2.0
ant_uv = (19.88, 7.09)

# ------------------------------------------------------------------- derived
pcb_x0, pcb_y0 = 0.2, 0.15
zone_w = pcb_w + 2 * pcb_x0                 # board bay width (X)
in_y = pcb_l + 2 * pcb_y0                   # cavity depth (Y)
div_t, wire_gap = 1.2, 3.0
bat_x0 = zone_w + div_t + wire_gap
in_x = bat_x0 + bat_l + 0.6
floor_t = skin + mag_h + 0.2
pcb_top = standoff + pcb_t
in_h = round(max(pcb_top + usb_h + 0.34, bat_t + bat_clear + skirt_h), 1)
cx = pcb_x0 + pcb_w / 2                     # USB centre line
z_usb = pcb_top + usb_h / 2
# Magnet pockets: clear of the battery pads under the board, and pushed towards
# the USB wall so that as little metal as possible lies under the antenna.
mag_px, mag_py = mag_w + mag_fit, mag_l + mag_fit
mag_x = (1.3 + mag_px / 2, in_x - 1.3 - mag_px / 2)
mag_y = 0.4 + mag_py / 2
stub_len = 5.0                              # leaves a gap for the battery wires
snap_x = (bat_x0 + 3.0, in_x - 4.0)
snap_z = in_h - 1.0


def uv(u, v):
    """Board (u, v) -> enclosure (x, y)."""
    return pcb_x0 + pcb_w - v, pcb_y0 + u


# ------------------------------------------------------------------- helpers
def box(x0, y0, z0, x1, y1, z1):
    return Part.makeBox(x1 - x0, y1 - y0, z1 - z0, V(x0, y0, z0))


def rbox(x0, y0, z0, x1, y1, z1, r):
    b = box(x0, y0, z0, x1, y1, z1)
    if r <= 0:
        return b
    vert = [e for e in b.Edges
            if abs(e.Vertexes[0].X - e.Vertexes[1].X) < 1e-6
            and abs(e.Vertexes[0].Y - e.Vertexes[1].Y) < 1e-6]
    return b.makeFillet(r, vert)


def chamfer_at_z(shape, z, c):
    edges = [e for e in shape.Edges if all(abs(p.Z - z) < 1e-6 for p in e.Vertexes)]
    return shape.makeChamfer(c, edges)


def cyl(x, y, z0, z1, r):
    return Part.makeCylinder(r, z1 - z0, V(x, y, z0))


def prism_x(yz, x0, x1):
    """Extrude a polygon given in (y, z) along X."""
    pts = [V(x0, y, z) for y, z in yz]
    face = Part.Face(Part.makePolygon(pts + [pts[0]]))
    return face.extrude(V(x1 - x0, 0, 0))


def vee(y_face, out, depth, flat, zc, x0, x1, root=0.1):
    """45-degree ridge or groove on a wall face at y_face, pointing along `out` (+1/-1)."""
    y_in, y_tip = y_face - out * root, y_face + out * depth
    half = flat / 2
    return prism_x([(y_in, zc - half - depth - root), (y_tip, zc - half),
                    (y_tip, zc + half), (y_in, zc + half + depth + root)], x0, x1)


# ---------------------------------------------------------------------- base
def make_base():
    shell = rbox(-wall, -wall, -floor_t, in_x + wall, in_y + wall, in_h, r_out)
    shell = chamfer_at_z(shell, -floor_t, 0.6)
    base = shell.cut(rbox(0, 0, 0, in_x, in_y, in_h + 1, r_in))

    # Board rests on a ledge along each long edge; the stubs also locate it sideways.
    solids = [box(-0.1, -0.1, -0.1, 1.0, in_y + 0.1, standoff)]
    for ya, yb in ((-0.1, stub_len), (in_y - stub_len, in_y + 0.1)):
        solids.append(box(zone_w - 1.0, ya, -0.1, zone_w + div_t, yb, standoff))
        solids.append(box(zone_w, ya, -0.1, zone_w + div_t, yb, pcb_top + 0.6))
    for s in solids:
        base = base.fuse(s)

    # Magnet pockets, open to the inside only.
    for mx in mag_x:
        base = base.cut(box(mx - mag_px / 2, mag_y - mag_py / 2, -(mag_h + 0.2),
                            mx + mag_px / 2, mag_y + mag_py / 2, 0.01))

    # USB-C: notch for the receptacle, shallow outer recess for the plug's moulding.
    base = base.cut(box(cx - 4.7, -wall - 1, pcb_top - 0.25, cx + 4.7, 0.2, in_h + 1))
    base = base.cut(usb_recess())

    # Snap grooves in the long walls, with a lead-in at the rim.
    for y_face, out in ((0.0, -1), (in_y, 1)):
        base = base.cut(vee(y_face, out, snap_h - fit + 0.1, snap_flat + 0.2,
                            snap_z, snap_x[0] - 0.5, snap_x[1] + 0.5))
        base = base.cut(prism_x([(y_face - out * 0.05, in_h - 0.35),
                                 (y_face + out * 0.3, in_h + 0.05),
                                 (y_face - out * 0.05, in_h + 0.05)],
                                snap_x[0] - 0.5, snap_x[1] + 0.5))
    return base.removeSplitter()


def usb_recess():
    return box(cx - 6.5, -wall - 1, z_usb - 3.6, cx + 6.5, -wall + 0.8, in_h + lid_t + 1)


# ----------------------------------------------------------------------- lid
def make_lid():
    top = in_h + lid_t
    lid = rbox(-wall, -wall, in_h, in_x + wall, in_y + wall, top, r_out)
    lid = chamfer_at_z(lid, top, 0.5)

    z_sk = in_h - skirt_h
    skirt = rbox(fit, fit, z_sk, in_x - fit, in_y - fit, in_h + 0.1, r_in - fit)
    skirt = skirt.cut(box(fit + skirt_t, fit + skirt_t, z_sk - 1,
                          in_x - fit - skirt_t, in_y - fit - skirt_t, in_h + 1))
    ax, _ = uv(*ant_uv)
    skirt = skirt.cut(box(cx - 5.4, -1, z_sk - 1, cx + 5.4, fit + skirt_t + 0.3, in_h))   # USB
    skirt = skirt.cut(box(ax - 3.2, in_y - fit - skirt_t - 0.3, z_sk - 1, ax + 3.2, in_y + 1, in_h))  # antenna
    lid = lid.fuse(skirt)

    # Ribs that hold the board down on its ledges (they touch the edge pads only).
    z_hold = pcb_top + clamp_gap
    lid = lid.fuse(box(fit, 4.0, z_hold, fit + skirt_t, 17.0, z_sk + 0.1))
    x_rib = zone_w - 0.15
    y_sk = fit + skirt_t - 0.1                      # ribs grow out of the skirt
    for ya, yb in ((y_sk, stub_len), (in_y - stub_len, in_y - y_sk)):
        lid = lid.fuse(box(x_rib - 1.2, ya, z_hold, x_rib, yb, in_h + 0.1))

    # Tab that closes the USB notch above the connector.
    z_tab = pcb_top + usb_h + 0.3
    if in_h - z_tab >= 0.3:
        lid = lid.fuse(box(cx - 4.55, -wall + 0.8, z_tab, cx + 4.55, 0.0, in_h + 0.1))

    # Snap ridges on the skirt.
    for y_face, out in ((fit, -1), (in_y - fit, 1)):
        lid = lid.fuse(vee(y_face, out, snap_h, snap_flat, snap_z, snap_x[0], snap_x[1]))

    # Openings: microphone port, LED slot, reset pin-hole, USB plug recess, pry slot.
    mx, my = uv(*mic_uv)
    lx, ly = uv(*led_uv)
    rx, ry = uv(*reset_uv)
    z0, z1 = in_h - skirt_h - 0.5, top + 1
    cuts = [cyl(mx, my, z0, z1, mic_d / 2),
            cyl(rx, ry, z0, z1, reset_d / 2),
            box(lx - 0.9, 1.3, z0, lx + 0.9, ly + 0.9, z1),
            cyl(lx, 1.3, z0, z1, 0.9), cyl(lx, ly + 0.9, z0, z1, 0.9),
            usb_recess(),
            box(in_x + wall - 0.9, in_y / 2 - 4, in_h - 0.01, in_x + wall + 1, in_y / 2 + 4, in_h + 0.7)]
    for c in cuts:
        lid = lid.cut(c)
    return lid.removeSplitter()


def export_enclosure(output):
    base, lid = make_base(), make_lid()
    for name, shell in (("base", base), ("lid", lid)):
        if not shell.isValid() or len(shell.Solids) != 1:
            raise ValueError(f"{name} must be a single valid solid")
    if base.common(lid).Volume > 1e-4:
        raise ValueError("The assembled base and lid overlap")

    # The lid turns over about Y to put its flat outside face on the print bed.
    base_print = base.translated(V(wall, wall, floor_t))
    lid_print = lid.translated(V(wall, wall, -in_h - lid_t)).mirror(V(0, 0, 0), V(0, 0, 1))
    lid_print = lid_print.mirror(V(0, 0, 0), V(1, 0, 0)).translated(V(in_x + 2 * wall, 0, 0))

    output.mkdir(parents=True, exist_ok=True)
    for name, shell in (("base", base_print), ("lid", lid_print)):
        mesh = MeshPart.meshFromShape(Shape=shell, LinearDeflection=0.01,
                                      AngularDeflection=0.08, Relative=False)
        if not mesh.isSolid() or mesh.hasNonManifolds() or mesh.hasSelfIntersections():
            raise ValueError(f"{name} has an invalid printable mesh")
        path = output / f"{name}.stl"
        mesh.write(str(path))
        print(f"{path}: {mesh.CountFacets} triangles")

    assembled = Part.makeCompound([base, lid])
    assembled.exportStep(str(output / "enclosure.step"))
    size = assembled.BoundBox
    print(f"Assembled: {size.XLength:.3f} x {size.YLength:.3f} x {size.ZLength:.3f} mm")


export_enclosure(Path(os.environ.get("MECHMOTE_OUT", "build/enclosure")))
