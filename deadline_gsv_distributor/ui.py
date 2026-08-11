"""PySide dialog for the GSV -> Deadline distributor.

Kept separate from distributor.py (business logic) per Flow's coding
guidelines. Native Nuke look throughout: standard Qt widgets, no custom
stylesheet, no custom fonts. No window icon is set -- Flow does not yet
have a shared branding asset for loose dialogs (see the nuke-ui-style
skill); add one via a shared `get_flow_icon()` helper once that asset
exists, rather than inventing a placeholder here.
"""

from __future__ import annotations

from pathlib import Path
from typing import Dict, List, Tuple

import nuke

try:
    from PySide6 import QtCore, QtWidgets
except ImportError:  # Nuke versions before the Qt6 migration
    from PySide2 import QtCore, QtWidgets

from . import deadline_submit, distributor
from .combinations import DistributableVariable

LARGE_BATCH_WARNING_THRESHOLD = distributor.LARGE_BATCH_WARNING_THRESHOLD


class VariableRow(QtWidgets.QGroupBox):
    """One distributable GSV variable with a checkbox per option."""

    selectionChanged = QtCore.Signal()

    def __init__(self, variable: DistributableVariable, parent=None):
        title = "{} ({})".format(variable.variable_name, variable.set_name)
        super().__init__(title, parent)
        self.variable = variable
        self._checkboxes: Dict[str, QtWidgets.QCheckBox] = {}

        layout = QtWidgets.QVBoxLayout(self)

        button_row = QtWidgets.QHBoxLayout()
        select_all = QtWidgets.QPushButton("Select all")
        select_none = QtWidgets.QPushButton("Select none")
        select_all.clicked.connect(lambda: self._set_all(True))
        select_none.clicked.connect(lambda: self._set_all(False))
        button_row.addWidget(select_all)
        button_row.addWidget(select_none)
        button_row.addStretch()
        layout.addLayout(button_row)

        for option in variable.options:
            checkbox = QtWidgets.QCheckBox(option)
            checkbox.setChecked(option == variable.current_value)
            checkbox.stateChanged.connect(self.selectionChanged.emit)
            layout.addWidget(checkbox)
            self._checkboxes[option] = checkbox

    def _set_all(self, checked: bool) -> None:
        for checkbox in self._checkboxes.values():
            checkbox.setChecked(checked)

    def selected_options(self) -> List[str]:
        return [option for option, box in self._checkboxes.items() if box.isChecked()]


class DistributorDialog(QtWidgets.QDialog):
    def __init__(
        self, variables: List[DistributableVariable], write_nodes, gsv_knob, parent=None
    ):
        super().__init__(parent)
        self.setWindowTitle("Distribute GSV Options to Deadline")
        self.gsv_knob = gsv_knob
        self.write_nodes = write_nodes
        self.variable_rows: List[VariableRow] = []

        root_layout = QtWidgets.QVBoxLayout(self)

        variables_box = QtWidgets.QGroupBox("Distributable GSV variables")
        variables_layout = QtWidgets.QVBoxLayout(variables_box)
        for variable in variables:
            row = VariableRow(variable)
            row.selectionChanged.connect(self._update_job_count)
            variables_layout.addWidget(row)
            self.variable_rows.append(row)
        root_layout.addWidget(variables_box)

        mode_row = QtWidgets.QHBoxLayout()
        mode_row.addWidget(QtWidgets.QLabel("Combine mode:"))
        self.cartesian_radio = QtWidgets.QRadioButton(
            "Cartesian (cross every ticked variable)"
        )
        self.independent_radio = QtWidgets.QRadioButton(
            "Independent (one job per ticked option)"
        )
        self.cartesian_radio.setChecked(True)
        self.cartesian_radio.toggled.connect(self._update_job_count)
        mode_row.addWidget(self.cartesian_radio)
        mode_row.addWidget(self.independent_radio)
        mode_row.addStretch()
        root_layout.addLayout(mode_row)

        form = QtWidgets.QFormLayout()
        self.write_nodes_label = QtWidgets.QLabel(
            ", ".join(n.name() for n in write_nodes)
        )
        self.write_nodes_label.setWordWrap(True)
        form.addRow("Write node(s) to render (-X):", self.write_nodes_label)

        first = int(nuke.root()["first_frame"].value())
        last = int(nuke.root()["last_frame"].value())
        self.frame_range_edit = QtWidgets.QLineEdit("{}-{}".format(first, last))
        form.addRow("Frame range:", self.frame_range_edit)

        self.chunk_size_spin = QtWidgets.QSpinBox()
        self.chunk_size_spin.setRange(1, 10000)
        self.chunk_size_spin.setValue(distributor.DEFAULT_CHUNK_SIZE)
        form.addRow("Chunk size:", self.chunk_size_spin)

        executable_default = nuke.env.get("ExecutablePath", "")
        self.executable_edit = QtWidgets.QLineEdit(executable_default)
        self.executable_edit.setToolTip(
            "Defaults to this session's Nuke executable. Confirm this path "
            "resolves identically on farm render nodes (drive-letter "
            "mappings can differ between workstations and render nodes) "
            "before relying on the default."
        )
        form.addRow("Nuke executable:", self.executable_edit)

        self.pool_edit = QtWidgets.QLineEdit()
        self.pool_edit.setPlaceholderText("leave blank for Deadline's default pool")
        form.addRow("Deadline pool:", self.pool_edit)

        self.group_edit = QtWidgets.QLineEdit()
        self.group_edit.setPlaceholderText("leave blank for Deadline's default group")
        form.addRow("Deadline group:", self.group_edit)

        self.priority_spin = QtWidgets.QSpinBox()
        self.priority_spin.setRange(0, 100)
        self.priority_spin.setValue(50)
        form.addRow("Priority:", self.priority_spin)

        root_layout.addLayout(form)

        self.job_count_label = QtWidgets.QLabel()
        root_layout.addWidget(self.job_count_label)

        button_row = QtWidgets.QHBoxLayout()
        self.check_duplicates_button = QtWidgets.QPushButton(
            "Check for duplicate output paths"
        )
        self.check_duplicates_button.clicked.connect(self._check_duplicates)
        button_row.addWidget(self.check_duplicates_button)
        button_row.addStretch()
        self.submit_button = QtWidgets.QPushButton("Submit to Deadline")
        self.submit_button.clicked.connect(self._submit)
        cancel_button = QtWidgets.QPushButton("Cancel")
        cancel_button.clicked.connect(self.reject)
        button_row.addWidget(cancel_button)
        button_row.addWidget(self.submit_button)
        root_layout.addLayout(button_row)

        self._update_job_count()

    def _mode(self) -> str:
        return "cartesian" if self.cartesian_radio.isChecked() else "independent"

    def _selections(self) -> Dict[Tuple[str, str], List[str]]:
        selections = {}
        for row in self.variable_rows:
            options = row.selected_options()
            if options:
                selections[row.variable.key] = options
        return selections

    def _combos(self):
        return distributor.build_combos(self._selections(), self._mode())

    def _update_job_count(self) -> None:
        count = len(self._combos())
        text = "{} job(s) will be submitted.".format(count)
        if count >= LARGE_BATCH_WARNING_THRESHOLD:
            text += " That is a large batch -- double check your selection."
        self.job_count_label.setText(text)

    def _check_duplicates(self) -> None:
        combos = self._combos()
        if len(combos) > 200:
            nuke.message(
                "Too many combos ({}) to preview output paths safely -- "
                "narrow your selection first.".format(len(combos))
            )
            return
        write_node = self.write_nodes[0]
        duplicates = distributor.check_duplicate_outputs(
            self.gsv_knob, combos, write_node
        )
        if not duplicates:
            nuke.message(
                "No duplicate output paths found for '{}' across {} combo(s).".format(
                    write_node.name(), len(combos)
                )
            )
            return
        lines = ["Duplicate output paths found on '{}':".format(write_node.name())]
        for path, combos_for_path in duplicates.items():
            labels = ", ".join(c.label() for c in combos_for_path)
            lines.append("  {} <- {}".format(path, labels))
        nuke.message("\n".join(lines))

    def _submit(self) -> None:
        combos = self._combos()
        if not combos:
            nuke.message("Nothing to submit -- no options are ticked.")
            return

        script_path = nuke.root().name()
        if not script_path or script_path == "Root":
            nuke.message("Save the script before submitting to Deadline.")
            return

        confirmed = nuke.ask(
            "Submit {} job(s) to Deadline?\n\nMode: {}\nFrame range: {}".format(
                len(combos), self._mode(), self.frame_range_edit.text()
            )
        )
        if not confirmed:
            return

        try:
            job_specs = distributor.build_job_specs(
                combos=combos,
                write_nodes=self.write_nodes,
                executable=Path(self.executable_edit.text()),
                frame_range=self.frame_range_edit.text(),
                chunk_size=self.chunk_size_spin.value(),
                script_path=script_path,
                pool=self.pool_edit.text() or None,
                group=self.group_edit.text() or None,
                priority=self.priority_spin.value(),
            )
            results = deadline_submit.submit_jobs(job_specs)
        except deadline_submit.DeadlineSubmissionError as exc:
            nuke.message("Deadline submission failed:\n{}".format(exc))
            return
        except ValueError as exc:
            nuke.message(str(exc))
            return

        failures = [r for r in results if not r.ok]
        successes = [r for r in results if r.ok]
        summary = ["Submitted {}/{} job(s).".format(len(successes), len(results))]
        if failures:
            summary.append("Failures:")
            for result in failures:
                summary.append("  {}: {}".format(result.job.name, result.detail))
        nuke.message("\n".join(summary))

        if not failures:
            self.accept()
