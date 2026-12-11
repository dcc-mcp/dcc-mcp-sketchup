---
name: sketchup-quantity-takeoff
description: >-
  Compute a read-only, auditable quantity takeoff from a live SketchUp model,
  grouped by tag and/or material with deterministic units. Use for bills of
  quantities and room-level material schedules; use sketchup-session for raw
  entity discovery and sketchup-materials for assignments. Never mutates.
license: MIT
compatibility: "SketchUp 2021+; external sidecar Python 3.9+; dcc-mcp-core 0.22.2+"
allowed-tools: Python
metadata:
  dcc-mcp:
    dcc: sketchup
    layer: domain
    version: "0.4.1"  # x-release-please-version
    stage: analysis
    search-hint: "SketchUp quantity takeoff BOQ area volume edge length counts by tag material inheritance units"
    tags: "sketchup,quantity-takeoff,boq,analysis,read-only"
    tools: tools.yaml
---

# SketchUp Quantity Takeoff

Read-only and repeatable. The whole model or an explicit selection set is
walked once; faces, edges, closed-shell volume, and component instances are
grouped by inherited tag/material and reported in one declared unit system.
Every row carries the contributing persistent IDs, and every result echoes the
rule version and calculation notes so a quantity can be audited. Entity and
row limits keep large models bounded, and truncation is reported explicitly.
