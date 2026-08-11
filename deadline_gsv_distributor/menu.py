"""Nuke auto-load entry point.

Install by putting the `deadline_gsv_distributor` folder on NUKE_PATH
(e.g. copy it into ~/.nuke, or add its parent folder via
`nuke.pluginAddPath()` in your existing init.py) so Nuke picks up this
menu.py automatically at startup.
"""

import nuke

from deadline_gsv_distributor import distributor

menu = nuke.menu("Nuke").addMenu("Render")
menu.addCommand(
    "Distribute GSV Options to Deadline...",
    distributor.launch,
)
