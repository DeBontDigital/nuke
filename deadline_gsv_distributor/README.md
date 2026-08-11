# GSV -> Deadline Distributor

Nuke 17 menu tool that reads the GSV (Graph Scope Variable) options defined
in a multishot script and submits one Deadline render job per selected
option or option combination, instead of switching GSVs by hand and
rendering one at a time.

## Description

- Lists every List-type GSV variable in the current script (Root > GSV tab)
  that has 2+ predefined options -- e.g. a `shot` variable with options
  `sh010`, `sh020`, `sh030`.
- Lets you tick "all options" or a specific selection per variable.
- Two combine modes:
  - **Cartesian**: crosses every ticked option of every ticked variable
    (e.g. 3 shots x 2 departments = 6 jobs).
  - **Independent**: one job per ticked option, varying exactly one
    variable at a time (3 shots + 2 departments = 5 jobs). Use this to
    avoid an accidental cross-product blowup.
- Shows a live job-count preview and warns above a configurable threshold
  before you submit.
- Optional pre-submission check that flags option combinations resolving
  to the same output file path (a likely mistake, e.g. a variable that
  isn't actually part of the output filename).
- Submits via Deadline's generic `CommandLine` plugin, running
  `nuke -t --var <name>:<value>,... -F <range> -X <write_nodes> <script>`
  per job, using Nuke 16+'s documented `--var` command-line flag to
  override GSV values at render time.

## Requirements

- Nuke 17.0 / 17.1 with GSVs defined in the script (Root > GSV tab).
- Deadline Client installed on the workstation, with `DEADLINE_PATH` set
  in the environment (set automatically by the Deadline Client installer).
- PySide6 (or PySide2 on older Nuke Qt builds) -- both come bundled with
  Nuke, nothing extra to install.

## Installation

Put the `deadline_gsv_distributor` folder somewhere on `NUKE_PATH`, e.g.:

- copy it into `~/.nuke`, or
- keep it in a shared plugins repo and add its parent folder in your
  existing `init.py`:

  ```python
  import nuke
  nuke.pluginAddPath("/path/to/parent/of/deadline_gsv_distributor")
  ```

`menu.py` registers **Render > Distribute GSV Options to Deadline...** in
the Nuke menu bar on startup.

## Verification status -- read before farm use

This tool was written against Foundry's public GSV Python API
documentation (`nuke.Gsv_Knob`) and Deadline's documented submission
pattern. **No Nuke 17 instance and no Deadline farm were available while
building it**, so two things are unverified and should be checked before
relying on this for real work:

1. **GSV API shape.** Run `scripts/verify_gsv_api.py` in the Script Editor
   on a real multishot script and compare its output against the
   assumptions documented at the top of `gsv_utils.py`. Pay particular
   attention to whether nested/named Variable Sets (as opposed to the
   default set) show up as expected, and whether `--var` on the Nuke
   command line actually overrides values in those non-default sets --
   that specific point could not be confirmed from public docs.
2. **Deadline submission.** Submit a single job by hand through the tool
   against a real Deadline Repository and confirm it appears correctly in
   Deadline Monitor (correct executable, arguments, frame range, chunking)
   before using it for a full shot list.

Pure logic that *was* verified without either of those: the option
combination/cartesian/duplicate-path logic in `combinations.py`, covered
by `tests/test_combinations.py` (`python3 -m unittest
deadline_gsv_distributor.tests.test_combinations`) and checked with Ruff.

## Known gaps / open questions

- Deadline **pool/group/priority** defaults are left blank (Deadline's own
  defaults apply) -- fill in Flow's actual farm pool/group names once
  confirmed, this tool does not assume any.
- No Flow window icon is set on the dialog -- Flow's branding asset for
  loose dialogs does not exist yet (see the `nuke-ui-style` skill). Add it
  via a shared `get_flow_icon()` helper once supplied, rather than each
  script inventing its own.
- Only List-type GSVs are treated as "distributable options". Nested
  `VariableGroup` scopes (per-shot subgraph overrides) are read if they
  show up in `gsv_knob.value()`, but whether `--var` can actually reach
  them at render time is the open question in "Verification status" above.
