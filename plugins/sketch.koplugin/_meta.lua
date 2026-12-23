local _ = require("gettext")
return {
    name = "sketch",
    fullname = _("Sketch"),
    description = _([[A finger-drawing sketch pad for the Kindle.

Draw with your FINGER on a full-screen canvas (this device has no stylus/pen).
Because e-ink refresh is slow, inking uses fast/partial refresh and strokes will
look a little chunky and lag the finger slightly — this is a hardware limitation,
not a bug. Pick pen thickness, erase, undo, clear, and save.

Sketches are saved as PNG to /mnt/us/documents/Sketches and the stroke vectors as
JSON to /mnt/us/apps/sketch so they can be reopened and drawn on again.]]),
}
