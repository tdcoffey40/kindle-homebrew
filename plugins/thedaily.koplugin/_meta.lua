local _ = require("gettext")
return {
    name = "thedaily",
    fullname = _("The Daily"),
    description = _([[Your morning paper for offline e-ink reading. "Get today's issue" downloads a nightly AI-curated edition from the daily-builder Worker (front page + full text + the 1440 digest split into stories); falls back to building on the device from your RSS/Atom feeds.]]),
}
