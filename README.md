# BviNav

**Socially aware egocentric navigation for blind and visually impaired (BVI) pedestrians using consumer smart glasses.**

Thesis project by Braden Lewis. BviNav streams video from Ray-Ban Meta smart glasses (via the Meta Wearables
Device Access Toolkit) to an iPhone, detects sidewalk hazards on-device, and turns them into short spoken
Orientation & Mobility commands. Instead of treating nearby people only as obstacles, it uses how *other pedestrians*
move as a navigation cue.

> **Research prototype. Not a medical or safety device.** Do not rely on it as a mobility aid. Field validation with
> participants is still in progress.

## What it does

- **On-device hazard detection:** YOLOv8s-World (open vocabulary) running on the Apple Neural Engine with a custom
  28-class sidewalk vocabulary (construction barriers, bollards, bicycles, scooters, stairs, tree branches, ...).
- **Ground-plane map:** monocular distance from per-class height priors and a calibrated pinhole model, smoothed
  against walking-gait bounce, with short-term memory of obstacles that leave the narrow field of view.
- **Social navigation:**
  - pedestrians walking *around* an obstacle are used as evidence that the path is passable on that side;
  - several pedestrians *turning around* at an obstacle are used as evidence that the path is blocked;
  - **construction workers are distinguished from pedestrians** (hard-hat / safety-vest detection plus a hi-vis colour
    check) and are never used as flow evidence.
- **Spoken guidance:** short pace commands such as "Electric scooter, 5 meters. People are walking around it on the
  left. Move left one pace.", silent when the path is clear.
- **Walking directions:** voice destination entry, Apple Maps walking routes read out turn by turn, debounced
  off-route detection with rerouting, and rerouting around socially detected blockages.
- **Simulator and replay:** a procedural Social Force sidewalk simulator ("Gen World") with automated ground-truth
  auditing, and CSV session logging for offline replay.

## Repository layout

| Path | Purpose |
|---|---|
| `Sources/NavigationArbiter.swift` | detection filtering, tracking, ground-plane mapping, social inference, corridor planner |
| `Sources/RouteManager.swift` | voice destination, walking routes, off-route and blocked-path rerouting |
| `Sources/GuidanceSpeaker.swift` | single prioritized speech queue for hazard cues and route steps |
| `Sources/CameraManager.swift` | Meta glasses registration and video streaming |
| `Sources/ProceduralWorldEngine.swift` | Social Force simulator |
| `export_bvinav_yoloworld.py` | exports the Core ML model with the custom vocabulary |
| `project.yml` | XcodeGen project definition |

## Building

The Xcode project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) and the Core ML model is
exported by `export_bvinav_yoloworld.py` (the GitHub Actions workflow does both on a macOS runner; run it from the
Actions tab).

**Meta credentials are not stored in this repository.** `project.yml` defaults to Meta's Developer Mode placeholder
values. To use your own app registration, add these repository secrets: `META_APP_ID`, `META_CLIENT_TOKEN`,
`META_TEAM_ID`. With Developer Mode enabled in the Meta AI app, the placeholders work for personal testing.

## Privacy

The app logs GPS-derived movement to CSV files on the device for replay. These are excluded from version control;
do not commit session logs.

## License

Released under **AGPL-3.0** (see `LICENSE`), because the detector builds on
[Ultralytics YOLOv8-World](https://github.com/ultralytics/ultralytics), which is AGPL-3.0.
