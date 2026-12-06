"""The Controller app's action table covers every backend incident code (IOS-38)."""
from __future__ import annotations

import re
from pathlib import Path

from trail_simulator.observatory.catalogue import CATALOGUE

TABLE = (
    Path(__file__).resolve().parent.parent
    / "controller-ios/ControllerApp/ControllerApp/Models/NoticeAction.swift"
)


def test_every_catalogue_code_has_an_app_row():
    literals = set(re.findall(r'"([a-z_]+(?:\.[a-z_]+)?)"\s*:', TABLE.read_text()))
    missing = sorted(set(CATALOGUE) - literals)
    assert not missing, f"the app's ActionTable has no row for: {missing}"
