local _ = require("gettext")
return {
    name = "overleaf",
    fullname = _("Overleaf"),
    version = "0.1.1", -- as in ol/version.lua; plugin stores read it here
    description = _([[Read your Overleaf projects as PDFs, and send the notes you make back as comments or suggested edits.]]),
}
