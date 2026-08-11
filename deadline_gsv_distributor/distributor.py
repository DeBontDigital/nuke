"""Orchestration: read GSV options -> user selection (UI) -> build combos
-> evaluate output paths -> confirm -> submit to Deadline.

Entry point is `launch()`, meant to be wired to a Nuke menu item (see
menu.py). Everything here runs on Nuke's main thread -- GSV/node-graph
reads and writes are not thread-safe, so this must never be called from a
background thread (see nuke-scripting skill notes).
"""

from __future__ import annotations

from typing import Dict, List, Sequence, Tuple

import nuke

from . import deadline_submit, gsv_utils
from .combinations import (
    Combo,
    build_cartesian_combos,
    build_independent_combos,
    find_duplicate_output_paths,
)

DEFAULT_CHUNK_SIZE = 10
LARGE_BATCH_WARNING_THRESHOLD = 25


def selected_or_all_write_nodes() -> List["nuke.Node"]:
    selected = [n for n in nuke.selectedNodes() if n.Class() == "Write"]
    if selected:
        return selected
    return list(nuke.allNodes("Write"))


def _evaluate_output_path(write_node) -> str:
    try:
        return write_node["file"].evaluate()
    except Exception:
        return write_node["file"].value()


def evaluate_combo_output_path(gsv_knob, combo: Combo, write_node) -> str:
    """Temporarily apply a combo's GSV overrides to read the resulting
    output path, then restore the script's prior values.

    Main-thread only -- see module docstring.
    """
    previous = gsv_utils.apply_overrides(gsv_knob, combo.as_dict())
    try:
        return _evaluate_output_path(write_node)
    finally:
        gsv_utils.restore_overrides(gsv_knob, previous)


def build_combos(
    selections: Dict[Tuple[str, str], List[str]], mode: str
) -> List[Combo]:
    if mode == "independent":
        return build_independent_combos(selections)
    return build_cartesian_combos(selections)


def check_duplicate_outputs(
    gsv_knob, combos: Sequence[Combo], write_node
) -> Dict[str, List[Combo]]:
    combo_paths = [
        (combo, evaluate_combo_output_path(gsv_knob, combo, write_node))
        for combo in combos
    ]
    return find_duplicate_output_paths(combo_paths)


def build_job_specs(
    combos: Sequence[Combo],
    write_nodes: Sequence["nuke.Node"],
    executable,
    frame_range: str,
    chunk_size: int,
    script_path: str,
    pool: str = None,
    group: str = None,
    priority: int = None,
) -> List[deadline_submit.JobSpec]:
    if not script_path:
        raise ValueError("Script must be saved before submitting to Deadline.")
    write_names = ",".join(n.name() for n in write_nodes)
    script_name = nuke.script_name() or "untitled"
    specs = []
    for combo in combos:
        var_args = ",".join(
            "{}:{}".format(key[1], value) for key, value in combo.overrides
        )
        var_flag = "--var {} ".format(var_args) if var_args else ""
        arguments = '-t {}-F <STARTFRAME>-<ENDFRAME> -X {} "{}"'.format(
            var_flag, write_names, script_path
        )
        specs.append(
            deadline_submit.JobSpec(
                name="{}_{}".format(script_name, combo.label()),
                batch_name=script_name,
                executable=executable,
                arguments=arguments,
                frame_range=frame_range,
                chunk_size=chunk_size,
                pool=pool,
                group=group,
                priority=priority,
                extra_info=combo.label(),
            )
        )
    return specs


def launch():
    """Show the distributor dialog and act on the user's submission."""
    # Imported lazily so this module (and its logic above) stays importable
    # -- and testable -- without a Qt binding present.
    from . import ui

    try:
        gsv_knob = gsv_utils.get_gsv_knob()
        variables = gsv_utils.list_distributable_variables(gsv_knob)
    except gsv_utils.GsvNotAvailableError as exc:
        nuke.message(str(exc))
        return

    if not variables:
        nuke.message(
            "No distributable GSVs found. This tool only lists List-type "
            "GSV variables with 2 or more options (Root > GSV tab). "
            "Free-text variables and variables with a single option are "
            "not listed."
        )
        return

    write_nodes = selected_or_all_write_nodes()
    if not write_nodes:
        nuke.message("No Write nodes found in this script.")
        return

    dialog = ui.DistributorDialog(
        variables=variables,
        write_nodes=write_nodes,
        gsv_knob=gsv_knob,
    )
    dialog.exec_()
