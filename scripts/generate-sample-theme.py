#!/usr/bin/env python3
"""Build the deterministic Farmyard example theme ZIP."""

import json
from pathlib import Path
from zipfile import ZipFile, ZipInfo


ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "themes" / "examples" / "farm-theme.zip"
PALETTE_KEYS = (
    "accent", "surface", "surface_secondary", "code", "worktree", "regenerable",
    "video", "media", "duplicates", "documents", "agent_data", "system", "other",
    "synced", "warning", "danger", "git_branch", "dock_accent",
)
LIGHT = (
    "457648", "FAF3E3", "F0E2C8", "315E49", "4E6E83", "7A7025", "8C4B5F",
    "6A5691", "8F502D", "68543B", "6F5080", "4F5B5D", "66644D", "326B51",
    "8B580F", "A02F2F", "3D7466", "865421",
)
DARK = (
    "A7C782", "242921", "30372B", "91C5A8", "9BC5D5", "DED087", "E6A6B4",
    "C4B1EA", "E2AF87", "DBC29B", "CEADD8", "B0BFAF", "C2C2A5", "8BCDA5",
    "F1BE73", "F29283", "96D1BC", "EBC286",
)
ICONS = {
    "app": '<path d="M4 12 12 4l8 8v8H4zM9 20v-6h6v6M9 14l6 6m0-6-6 6"/>',
    "scan": '<circle cx="10.5" cy="10.5" r="5.5"/><path d="m15 15 5 5M8 10.5h5m-2.5-2.5v5"/>',
    "rake": '<path d="m18 4-9 11M5 12l8 7M5 12l-2 3m5-.5-2 3m5-.5-2 3m4-1-2 3"/>',
    "sweep": '<path d="m18 3-7 9m-1-1 4 3-4 6-7-2 4-6zM8 15l-2 4m4-3-2 4"/>',
    "prune": '<circle cx="6" cy="17" r="3"/><circle cx="18" cy="17" r="3"/><path d="M8 15 19 4M16 15 5 4"/>',
    "dock": '<rect x="4" y="6" width="16" height="12" rx="3"/><path d="M8 14h.01M12 14h4M8 21h8"/>',
    "travel": '<rect x="4" y="8" width="16" height="12" rx="2"/><path d="M9 8V5h6v3M8 12v4m8-4v4"/>',
    "git_tree": '<path d="M7 7v9c5 0 10-2 10-7"/><circle cx="7" cy="5" r="2"/><circle cx="7" cy="18" r="2"/><circle cx="17" cy="7" r="2"/>',
    "video": '<rect x="3" y="5" width="18" height="14" rx="2"/><path d="m10 9 5 3-5 3zM6 8v1m0 6v1m12-8v1m0 6v1"/>',
    "awake": '<path d="M4 17h16M7 15a5 5 0 0 1 10 0M12 4v2M4 8l2 2m14-2-2 2"/>',
    "forkit": '<path d="M3 16v-4h7V6h4l2 6h4v4m-10 0h5M10 6V4"/><circle cx="6" cy="17" r="3"/><circle cx="18" cy="17" r="3"/>',
    "collector": '<path d="M3 10h18l-3 9H6zM8 10l2-5m6 5-2-5M9 13l1 3m5-3-1 3"/>',
}


def palette(colors):
    return {key: f"#{value}" for key, value in zip(PALETTE_KEYS, colors, strict=True)}


def render_icon(body):
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'
        '<g fill="none" stroke="#46734B" stroke-width="1.6" '
        f'stroke-linecap="round" stroke-linejoin="round">{body}</g></svg>\n'
    )


def write_entry(archive, name, content):
    entry = ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
    entry.create_system = 3
    entry.external_attr = 0o100644 << 16
    # Stored entries keep this tiny archive byte-identical across zlib versions.
    archive.writestr(entry, content.encode("utf-8"))


def main():
    theme = {
        "schema_version": 1,
        "id": "farmyard",
        "name": "Farmyard",
        "author": "CleanTree contributors",
        "version": "1.0.0",
        "license": "MIT OR Apache-2.0",
        "description": "Sage, straw, and hand-drawn farm tools for the CleanTree workspace.",
        "light": palette(LIGHT),
        "dark": palette(DARK),
        "copy": {
            "complexity_simple": "Simple",
            "complexity_explorer": "Fields",
            "complexity_advanced": "Full Barnyard Chaos",
            "verb_scan": "Survey the Fields",
            "verb_clean_bloat": "Rake the Yard",
            "verb_dedup": "Sweep Up Duplicates",
            "verb_prune_worktree": "Prune the Branch",
            "verb_offload": "Park in the Barn",
            "verb_wake": "Open the Barn",
            "verb_eject": "Unhitch the Trailer",
            "verb_travel_sync": "Pack the Travel Crate",
            "verb_forkit": "ForkIt onto a Tractor Plate",
            "collector_title": "Harvest Basket",
        },
        "icons": {name: f"asset:icons/{name}.svg" for name in ICONS},
    }
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(OUTPUT, "w") as archive:
        write_entry(archive, "theme.json", json.dumps(theme, indent=2, ensure_ascii=False) + "\n")
        for name, body in sorted(ICONS.items()):
            write_entry(archive, f"icons/{name}.svg", render_icon(body))
    print(OUTPUT.relative_to(ROOT))


if __name__ == "__main__":
    main()
