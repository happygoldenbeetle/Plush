import json, sys, os

root = sys.argv[1]

def c(hexcode):
    h = hexcode.lstrip("#")
    r, g, b = (int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))
    return f"srgb:{r:.5f},{g:.5f},{b:.5f},1.00000"

def solid(x): return {"solid": c(x)}
def grad(top, bottom): return {"linear-gradient": [c(top), c(bottom)]}

def group(*layers, shadow=0.5, translucency=0.4):
    return {
        "layers": [{"glass": True, "image-name": f"{name}.png", "name": name} for name in layers],
        "shadow": {"kind": "neutral", "opacity": shadow},
        "translucency": {"enabled": True, "value": translucency},
    }

# Groups are listed front-most first.
icons = {
    "Wordmark": (solid("#FF3D8B"), solid("#660C32"), [group("Plush")]),
    "Monogram": (solid("#0B0B10"), solid("#0B0B10"), [group("P", translucency=0.2)]),
    "PillowPlay": (grad("#FF5C9D", "#A93BFF"), grad("#5A0F33", "#2E0A52"), [group("Play")]),
    "Trio": (solid("#141018"), solid("#141018"), [group("Right", "Middle", "Left", translucency=0.25)]),
    "Screens": (grad("#FF6FA8", "#E0105E"), grad("#5A0F33", "#3A0820"), [group("Front", translucency=0.05), group("Back", shadow=0.3)]),
    "HeartPlay": (grad("#FF7AB6", "#F0287A"), grad("#5A0F33", "#3A0820"), [group("Play"), group("Heart")]),
    "Ticket": (grad("#E8337F", "#8E1A9E"), grad("#4A0C2A", "#2A0A3A"), [group("Ticket")]),
}

for name, (light, dark, groups) in icons.items():
    doc = {
        "fill-specializations": [{"value": light}, {"appearance": "dark", "value": dark}],
        "groups": groups,
        "supported-platforms": {"squares": "shared"},
    }
    with open(os.path.join(root, f"{name}.icon", "icon.json"), "w") as f:
        json.dump(doc, f, indent=2)
    print("wrote", name)
