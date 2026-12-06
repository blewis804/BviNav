from pathlib import Path
import shutil
from ultralytics import YOLO

# BviNav sidewalk vocabulary: 28 hazard classes + 2 PPE attribute classes
BVINAV_SIDEWALK_CLASSES = [
    # 1. Dynamic Agents (2)
    "person",
    "dog",

    # 2. Construction & Sidewalk Closures (7)
    "construction barrel",
    "traffic cone",
    "construction barrier",
    "metal gate",
    "fence",
    "a-frame sign",
    "barrel",

    # 3. Street Furniture & Utilities (7)
    "fire hydrant",
    "trash can",
    "bench",
    "bollard",
    "utility pole",
    "planter",
    "table",

    # 4. Cafe & Sidewalk Clutter (3)
    "chair",
    "box",
    "outdoor table",

    # 5. Wheeled & Micromobility (4)
    "bicycle",
    "electric scooter",
    "stroller",
    "wheelchair",

    # 6. Elevation, Surface & Structural Hazards (4)
    "stairs",
    "pothole",
    "brick wall",
    "wall",

    # 7. Overhead Sidewalk Hazards (1)
    "tree branch",

    # 8. PPE attribute classes (2) - NOT obstacles. NavigationArbiter uses them only to tell construction
    #    workers from ordinary pedestrians (workers are excluded from social-flow evidence).
    "hard hat",
    "safety vest",
]


def main():
    assert len(BVINAV_SIDEWALK_CLASSES) == len(set(BVINAV_SIDEWALK_CLASSES)), "Duplicate class found!"

    model = YOLO("yolov8s-worldv2.pt")
    model.set_classes(BVINAV_SIDEWALK_CLASSES)

    exported_path = Path(
        model.export(
            format="coreml",
            imgsz=640,
            nms=True,
            conf=0.03,
            iou=0.45,
        )
    )

    target_path = Path("Sources/yolov8s-worldv2.mlpackage")
    if target_path.exists():
        shutil.rmtree(target_path)

    shutil.move(str(exported_path), str(target_path))

    pt_file = Path("yolov8s-worldv2.pt")
    if pt_file.exists():
        pt_file.unlink()

    print(f"Exported {len(BVINAV_SIDEWALK_CLASSES)}-class CoreML model -> {target_path}")

    # Sanity check (non-fatal): report how many class slots the exported model really has.
    # If this prints more than 28, the extra slots are padding; the app ignores numeric labels.
    try:
        import coremltools as ct
        spec = ct.models.MLModel(str(target_path)).get_spec()
        for out in spec.description.output:
            print("model output:", out.name, "-", out.shortDescription)
        print("expected class count:", len(BVINAV_SIDEWALK_CLASSES))
    except Exception as exc:  # never fail the build because of the check
        print("class-count sanity check skipped:", exc)


if __name__ == "__main__":
    main()
