import json, os, sys

root = sys.argv[1]
PINK = "srgb:1.00000,0.41961,0.52941,1.00000"   # #FF6B87
DARK = "srgb:0.29020,0.08627,0.13333,1.00000"   # #4A1622

def group(*layers, shadow=0.5, translucency=0.3):
    return {
        "layers": [{"glass": True, "image-name": f"{name}.png", "name": name} for name in layers],
        "shadow": {"kind": "neutral", "opacity": shadow},
        "translucency": {"enabled": True, "value": translucency},
    }

for name in sorted(os.listdir(root)):
    if not name.endswith(".icon"):
        continue
    assets = os.listdir(os.path.join(root, name, "Assets"))
    # Front-most group first: face, then sticker disc, then the word.
    groups = [group("Face")]
    if "Sticker.png" in assets:
        groups.append(group("Sticker", translucency=0.05))
    groups.append(group("Word"))
    doc = {
        "fill-specializations": [{"value": {"solid": PINK}}, {"appearance": "dark", "value": {"solid": DARK}}],
        "groups": groups,
        "supported-platforms": {"squares": "shared"},
    }
    with open(os.path.join(root, name, "icon.json"), "w") as f:
        json.dump(doc, f, indent=2)
