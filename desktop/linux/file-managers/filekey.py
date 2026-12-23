"""FileKey in the right-click menu of GNOME Files and of Caja. Each loads this from a folder of its own."""

import subprocess
from pathlib import Path

from gi.repository import GObject

if Path(__file__).resolve().parent.parent.name == "caja-python":
    from gi.repository import Caja as FileManager
else:
    from gi.repository import Nautilus as FileManager


class FileKey(GObject.GObject, FileManager.MenuProvider):
    def get_file_items(self, *given):
        # Some versions give their window first. The files come last in all of them.
        files = given[-1]
        paths = [file.get_location().get_path() for file in files]
        if not paths or None in paths:
            return []
        is_locked = all(path.lower().endswith(".filekey") for path in paths) and not any(file.is_directory() for file in files)
        name, option = ("Decrypt", "--decrypt") if is_locked else ("Encrypt", "--encrypt")
        item = FileManager.MenuItem(name=f"FileKey::{name}", label=f"{name} with FileKey", icon="app.filekey.FileKey")
        item.connect("activate", lambda *_: subprocess.Popen(["filekey", option, "--", *paths], start_new_session=True))
        return [item]
