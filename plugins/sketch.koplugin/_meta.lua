local _ = require("gettext")
return {
    name = "sketch",
    fullname = _("Sketch"),
    description = _([[A finger-drawing notes pad for the Kindle.

Draw or handwrite with your FINGER on the full page (this device has no
stylus/pen). The toolbar floats over the bottom; tap "Hide" to write on the whole
screen, "Tools" to bring it back. Because e-ink refresh is slow, inking uses
fast/partial refresh and strokes look a little chunky and lag the finger slightly
— this is a hardware limitation, not a bug. Pick pen thickness, erase, undo, clear.

"To Text" sends the page to the AI to transcribe your handwriting, then lets you
edit it and save it as a real note under /mnt/us/documents/Notes. Sketches are also
saved as PNG to /mnt/us/documents/Sketches and the stroke vectors as JSON to
/mnt/us/apps/sketch so they can be reopened and drawn on again. The AI endpoint and
key are read from The Daily's config.lua.]]),
}
