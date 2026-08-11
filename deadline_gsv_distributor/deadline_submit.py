"""Deadline job submission for the GSV distributor.

Submits through the generic Deadline "CommandLine" plugin rather than
Deadline's Nuke-specific plugin, on purpose: the Nuke plugin builds its
render command server-side from a fixed set of PluginInfo fields
(SceneFile, WriteNode, Views, ...), and nothing in Deadline's public docs
confirms a passthrough for arbitrary extra Nuke command-line arguments --
which is what `--var` (the GSV override flag) needs. CommandLine just runs
the exact command line we build here, so correctness does not depend on
that undocumented behaviour.

This also has not been run against a real Deadline Repository/Client as
part of this change -- there was no farm available to test against. The
job/plugin `.job` file format and the `deadlinecommand <job_info>
<plugin_info>` invocation follow Deadline's own documented submission
pattern (the same one `SubmitNukeToDeadline.py` in a Deadline Repository
uses), but submit ONE test job by hand and confirm it appears correctly
in Deadline Monitor before wiring this into a farm-wide workflow.
"""

from __future__ import annotations

import os
import platform
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import List, Optional, Sequence


class DeadlineSubmissionError(RuntimeError):
    pass


def find_deadline_command() -> Path:
    deadline_path = os.environ.get("DEADLINE_PATH")
    if not deadline_path:
        raise DeadlineSubmissionError(
            "DEADLINE_PATH is not set in this session's environment. It "
            "is normally set by the Deadline Client installer -- confirm "
            "Deadline Client is installed on this workstation."
        )
    exe_name = (
        "deadlinecommand.exe" if platform.system() == "Windows" else "deadlinecommand"
    )
    exe_path = Path(deadline_path) / exe_name
    if not exe_path.is_file():
        raise DeadlineSubmissionError(
            "deadlinecommand not found at {}".format(exe_path)
        )
    return exe_path


@dataclass
class JobSpec:
    name: str
    batch_name: str
    executable: Path
    arguments: str
    frame_range: str
    chunk_size: int
    comment: str = ""
    pool: Optional[str] = None
    group: Optional[str] = None
    priority: Optional[int] = None
    output_directory: Optional[str] = None
    output_filename: Optional[str] = None
    extra_info: Optional[str] = None


def _write_job_info(job: JobSpec, path: Path) -> None:
    lines = [
        "Plugin=CommandLine",
        "Name={}".format(job.name),
        "BatchName={}".format(job.batch_name),
        "Frames={}".format(job.frame_range),
        "ChunkSize={}".format(job.chunk_size),
        "Comment={}".format(job.comment),
    ]
    if job.pool:
        lines.append("Pool={}".format(job.pool))
    if job.group:
        lines.append("Group={}".format(job.group))
    if job.priority is not None:
        lines.append("Priority={}".format(job.priority))
    if job.output_directory:
        lines.append("OutputDirectory0={}".format(job.output_directory))
    if job.output_filename:
        lines.append("OutputFilename0={}".format(job.output_filename))
    if job.extra_info:
        lines.append("ExtraInfo0={}".format(job.extra_info))
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def _write_plugin_info(job: JobSpec, path: Path) -> None:
    lines = [
        "Executable={}".format(job.executable),
        "Arguments={}".format(job.arguments),
        "Shell=default",
        "SingleFramesOnly=False",
        "StartupDirectory=",
    ]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def submit_job(job: JobSpec, deadline_command: Optional[Path] = None) -> str:
    """Submit one job, returning Deadline's raw stdout for inspection."""
    deadline_command = deadline_command or find_deadline_command()
    with tempfile.TemporaryDirectory(prefix="gsv_deadline_") as tmp_dir:
        tmp_path = Path(tmp_dir)
        job_info_path = tmp_path / "job_info.job"
        plugin_info_path = tmp_path / "plugin_info.job"
        _write_job_info(job, job_info_path)
        _write_plugin_info(job, plugin_info_path)
        result = subprocess.run(
            [str(deadline_command), str(job_info_path), str(plugin_info_path)],
            capture_output=True,
            text=True,
            check=False,
        )
    if result.returncode != 0:
        raise DeadlineSubmissionError(
            "deadlinecommand exited {}: {}".format(
                result.returncode, result.stderr or result.stdout
            )
        )
    return result.stdout


@dataclass
class SubmissionResult:
    job: JobSpec
    ok: bool
    detail: str  # deadlinecommand stdout on success, error message on failure


def submit_jobs(jobs: Sequence[JobSpec]) -> List[SubmissionResult]:
    """Submit every job, continuing past individual failures.

    One bad combo (e.g. a stale GSV option) should not silently cancel an
    otherwise-good batch, but a failure must never be swallowed either --
    every job gets a SubmissionResult, and the caller (distributor.py) is
    responsible for surfacing any ok=False entries to the user.
    """
    deadline_command = find_deadline_command()
    results: List[SubmissionResult] = []
    for job in jobs:
        try:
            output = submit_job(job, deadline_command=deadline_command)
            results.append(SubmissionResult(job=job, ok=True, detail=output))
        except DeadlineSubmissionError as exc:
            results.append(SubmissionResult(job=job, ok=False, detail=str(exc)))
    return results
