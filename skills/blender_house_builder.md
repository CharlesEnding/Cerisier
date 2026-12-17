# Skill: Building Houses from Floor Plans with Blender MCP (Sims House Builder)

## When to use

The user gives a floor plan image and asks you to model a house using Blender MCP tools. This skill covers the `sh` (Sims House Builder) addon.

---

## 1. API Discovery

Run once per session with `mcp_blender_execute_blender_code`:

```python
import sims_house_builder as sh
result = sh.api.api_help()
```

For any function you're unsure of:

```python
import sims_house_builder as sh
result = sh.api.api_help("add_opening_at")
```

---

## 2. Core Functions Reference

### Geometry

| Function | Signature | Notes |
|---|---|---|
| `add_wall` | `(x1, y1, x2, y2)` | Single wall segment. Auto-splits at crossings, merges collinear neighbours. |
| `add_room_rect` | `(x0, y0, x1, y1, name, category)` | **Four walls around a rectangle. Creates a named room.** |
| `add_polyline` | `(points, closed)` | Chain of walls. `closed=True` makes a room (for non-rectangular shapes). |
| `delete_wall` | `(wall_id)` | Removes wall + its doors/attachments. |
| `split_wall` | `(wall_id, u)` | Split at distance u from first node. |
| `move_wall` | `(wall_id, offset, side)` | Push/pull a whole straight run. |
| `move_corner` | `(node_id, x, y)` | Move one corner node. |

### Rooms

| Function | Signature | Notes |
|---|---|---|
| `list_rooms` | `()` | All rooms: uid, name, category, area, bounds, walls, openings. |
| `set_room` | `(uid, name, category)` | Name and/or categorise an existing room. |
| `set_room_cameras` | `(uid, pair)` | Choose camera pair for room. |
| `get_room_camera_names` | `(uid)` | Camera object names. |

Categories: `NONE LIVING KITCHEN DINING BEDROOM BATHROOM OFFICE HALLWAY OTHER`

### Openings (doors & windows)

| Function | Signature | Notes |
|---|---|---|
| `add_door_between` | `(room_a, room_b, style, u, width, height, sill)` | **Best for room-to-room doors.** Takes uid or name. Auto-finds longest shared wall. |
| `add_opening_at` | `(x, y, style, width, height, sill, tol)` | Place on wall at plan point (x,y). **Best for windows and exterior doors.** |
| `add_opening` | `(wall_id, style, u, width, height, sill)` | Needs wall_id. Prefer `add_opening_at`. |
| `add_window_band` | `(room, side, style, count)` | Evenly space windows along one room side. |
| `move_opening` | `(opening_id, u)` | Slide along wall. |
| `remove_opening` | `(opening_id)` | Delete. |
| `flip_opening` | `(opening_id, hinge_or_swing)` | Flip hinge/swing direction. |

Opening styles:

| Style | Default W | Default H | Sill | Use |
|---|---|---|---|---|
| `DOOR` | 0.9 | 2.05 | 0.0 | Room doors |
| `DOUBLE` | 1.6 | 2.1 | 0.0 | Double doors |
| `DOORWAY` | 1.0 | 2.1 | 0.0 | Open doorway (no panel) — corridors |
| `WIDE` | 1.8 | 2.1 | 0.0 | Wide opening — open-plan merges |
| `WINDOW` | 1.2 | 1.2 | 0.9 | Windows |

### Attachments

| Function | Signature | Notes |
|---|---|---|
| `add_wall_attachment` | `(wall_id, kit_id, side, u, z, rot)` | Switch, socket, picture, etc. |
| `add_floor_attachment` | `(kit_id, x, y, room_uid, rot)` | Rug, floor vent. |
| `add_ceiling_attachment` | `(kit_id, x, y, room_uid)` | Light, ceiling vent. |

### Materials & Mouldings

| Function | Signature | Notes |
|---|---|---|
| `paint_room_walls` | `(uid, material)` | Paint all walls facing a room. |
| `paint_floor` | `(uid, material)` | Room floor. |
| `paint_ceiling` | `(uid, material)` | Room ceiling. |
| `create_material` | `(name, color)` | Plain-colour material. |
| `ensure_starter_materials` | `()` | Create default "SH ..." materials if missing. |
| `set_moulding` | `(wall_id, side, slot, style)` | Baseboard / crown / bumper. |
| `set_room_mouldings` | `(uid, slot, style)` | Mouldings on all walls of a room. |

### House Management

| Function | Signature | Notes |
|---|---|---|
| `set_house_settings` | `(wall_height, wall_thickness, bumper_height, door_open, show_ceilings)` | All values in metres. |
| `get_house_summary` | `()` | Settings, counts, bounds, default materials. |
| `validate_house` | `()` | Find problems. Run before screenshotting. |
| `clear_house` | `()` | Delete everything (keeps kits). |
| `view_house` | `(angle, zoom)` | `angle`: `iso`, `iso2`, `top`, `front`. |
| `export_house_file` | `(path)` | Write build to .json. |
| `import_house_file` | `(path)` | Load build from .json. |
| `bake_house` | `()` | Convert to editable mesh objects. |

### Batch

```json
{
  "addon": "sh",
  "fn": "batch",
  "params": {
    "commands": [
      { "fn": "function_name", "args": { "param1": "value" } },
      { "fn": "another_function", "args": { "param1": "value" } }
    ]
  }
}
```

One rebuild at the end. Stops at first failure and undoes layout changes of the whole batch (materials, kits and objects created earlier are kept). Returns every result.

**Always use batch for multiple operations — never call functions one at a time.**

### Query Helpers

| Function | Signature | Notes |
|---|---|---|
| `find_wall_at` | `(x, y, tol)` | Wall passing through plan point. |
| `describe_wall_side` | `(wall_id, side)` | Which room faces that wall side. |
| `get_wall_run` | `(wall_id)` | Maximal straight stretch of walls. |
| `list_walls` | `()` | All walls with endpoints, orientation. |
| `list_openings` | `()` | All doors/windows. |
| `list_opening_styles` | `()` | Available door/window styles. |
| `list_materials` | `()` | Available materials. |
| `list_attachments` | `()` | All attachments. |
| `list_kits` | `()` | Attachment/door kits. |

---

## 3. Coordinate System

- **Origin (0,0)** = bottom-left corner of the building footprint.
- **X axis** = left to right (metres).
- **Y axis** = bottom to top (metres).
- All dimensions in **metres**.

---

## 4. The Room-Based Workflow (default method)

The unit of work is a room. You read rooms off the plan and create them with `add_room_rect`. The addon creates the four walls, names the room, and auto-merges shared walls between adjacent `add_room_rect` calls.

### Step A: Read the plan

Identify every room. For each one note:
- Its name or label
- Its type (bedroom, kitchen, bathroom, etc.)
- Its area in sqm if labelled
- Its position relative to other rooms (which rooms are adjacent, which share a wall)

Estimate the overall building dimensions from the plan (width × height in metres).

### Step B: Calculate room rectangles

Each room becomes a rectangle `(x0, y0, x1, y1)`. Place rooms on the grid so adjacent rooms share edges exactly.

**Wall thickness math:** default wall thickness is 0.15m. Each side of a room loses 0.15m of interior space, so the nominal rectangle must be **0.3m larger per dimension** than the interior area suggests.

Example: 10sqm room, 3m nominal width → interior width = 3 - 0.3 = 2.7m → interior height = 10 / 2.7 ≈ 3.7m → nominal height = 3.7 + 0.3 = 4.0m.

Round to clean numbers. Small mismatches (±0.2sqm) are fine.

### Step C: Build rooms in one batch

```json
{
  "addon": "sh",
  "fn": "batch",
  "params": {
    "commands": [
      { "fn": "set_house_settings", "args": { "wall_height": 2.7, "wall_thickness": 0.15 } },
      { "fn": "add_room_rect", "args": { "x0": 0, "y0": 0, "x1": 3, "y1": 3.2, "name": "BR", "category": "BEDROOM" } },
      { "fn": "add_room_rect", "args": { "x0": 3, "y0": 0, "x1": 7, "y1": 4.5, "name": "LIV", "category": "LIVING" } },
      { "fn": "add_room_rect", "args": { "x0": 7, "y0": 0, "x1": 12, "y1": 3.2, "name": "BATH", "category": "BATHROOM" } }
    ]
  }
}
```

Adjacent rooms share edges. The system merges the shared walls automatically.

### Step D: Add doors

```json
{
  "fn": "add_door_between",
  "args": { "room_a": "BR", "room_b": "LIV", "style": "DOOR" }
}
```

Use room names or uids. The function finds the longest shared wall and places the door at its centre (or at `u` if you want a specific position).

Rules of thumb:
- Every room needs at least one door to connect to the rest of the house.
- Use `DOORWAY` style for corridors and hallways (no door panel needed).
- Use `WIDE` style for open-plan connections (living-dining merges, kitchen open to living).
- Front entrance: use `add_opening_at` on the exterior wall.

### Step E: Add windows

Use `add_opening_at` on exterior walls. Pick a point (x, y) that lies on the wall of the room you want the window in.

```json
{ "fn": "add_opening_at", "args": { "x": 0, "y": 1.6, "style": "WINDOW", "width": 1.2, "height": 1.2, "sill": 0.9 } }
```

For multiple windows on one wall, use `add_window_band`.

### Step F: Validate and view

```
validate_house → must return valid: true, issues: []
view_house { "angle": "top", "zoom": 1.2 }
screenshot (mode: "window", window: "Blender", output_path: "/tmp/cerisier/house.png")
```

### Step G: Export

```
export_house_file { "path": "/tmp/cerisier/house.json" }
```

---

## 5. Non-Rectangular Rooms

Most rooms are rectangular and `add_room_rect` handles them. For L-shaped, T-shaped, or other non-rectangular rooms:

- Use `add_polyline` with `closed=True` and a list of `[x, y]` points tracing the room outline.
- Or decompose the shape into two rectangles that overlap on a shared wall and accept the extra wall segment in the interior.

---

## 6. Screenshot Strategy

**Never** call `mcp_blender_get_screenshot_of_area_as_image` or `mcp_blender_get_screenshot_of_window_as_image` — they return base64 images that will blow up your context.

Instead:
1. `screenshot { "mode": "window", "window": "Blender", "output_path": "/tmp/cerisier/house.png" }` — saves to file
2. `mcp_blender_get_screenshot_of_window_as_json` — layout info without image data
3. `mcp_blender_render_thumbnail_to_path` — render to file

If the user needs to see the image, save to file and provide a `write_file` download link.

---

## 7. Common Mistakes

1. **Over-planning the layout.** Read the image, commit to room dimensions, build. Iterate after seeing the result.

2. **Forgetting wall thickness.** Nominal rectangles must be 0.3m larger per dimension than the interior area suggests (0.15m per side).

3. **Building walls manually instead of using `add_room_rect`.** One `add_room_rect` call per room creates all four walls, names the room, and merges shared walls. Don't call `add_wall` for every segment.

4. **Calling functions individually instead of batch.** Put everything in a batch. One rebuild, atomic, clean.

5. **Adding too many doors.** Usually one door per room is enough. Use `DOORWAY` for corridors, `WIDE` for open-plan merges.

6. **Not checking `list_rooms` after building.** Verify the rooms that were created match what you intended before adding doors.

---

## 8. Workflow Checklist

```
□ sh.api.api_help() — get API overview
□ get_house_summary — check current state
□ Read the floor plan image:
  □ Identify every room, its type, its area, its position
  □ Estimate building dimensions
  □ Calculate room rectangles with wall thickness accounted for
□ batch: set_house_settings + add_room_rect for every room
□ list_rooms — verify rooms match the plan
□ batch: add_door_between for all room connections
□ batch: add_opening_at for windows and exterior doors
□ validate_house — must return valid: true
□ view_house { "angle": "top" }
□ screenshot to file
□ export_house_file
```
