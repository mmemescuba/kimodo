"""Isolated text-to-motion preview batch. Requires an already working Kimodo environment."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

# Durations are seconds, and each prompt describes body motion, not cloth simulation.
CLIPS = {
    "zip_open": (5, "A standing person stabilizes the front of a jacket with the left hand and slowly pulls the zipper slider downward with the right hand from the upper chest to the waist then releases both hands"),
    "zip_close": (5, "A standing person holds the bottom of a jacket steady with the left hand and draws the zipper slider upward with the right hand to the upper chest then lowers both arms"),
    "jacket_one_arm": (6, "A standing person opens a jacket and reaches across the chest with the right hand to slide the left sleeve off the left shoulder and withdraw the left arm while the other sleeve stays on"),
    "jacket_remove": (7, "A standing person takes off an open jacket by sliding one arm out and then the other and gathers the jacket in both hands in front of the waist"),
    "sleeve_left": (5, "A standing person holds the left forearm forward and uses the right hand to fold the left sleeve cuff upward twice toward the elbow then relaxes both arms"),
    "sleeve_right": (5, "A standing person holds the right forearm forward and uses the left hand to fold the right sleeve cuff upward twice toward the elbow then relaxes both arms"),
    "waistband_adjust": (5, "A standing person grips the outer sides of a loose waistband with both hands bends the knees slightly and adjusts the waistband downward in several small steps then returns to a stable upright posture"),
    "cuff_adjust": (6, "A standing person crouches down and uses both hands to fold one trouser cuff upward above the ankle then stands up carefully"),
    "cap_turn": (5, "A standing person raises both hands to a cap on their head rotates the cap around to face backward then turns it forward and lowers the hands"),
    "cap_remove": (4, "A standing person grasps the brim of a cap with the right hand lifts it clear of the head and lowers it to chest height"),
    "boot_remove": (7, "A seated person bends forward braces one boot with both hands loosens it and pulls the foot out while maintaining balance"),
    "boot_put_on": (7, "A seated person holds a boot with both hands guides one foot into it presses the heel down and adjusts the upper boot"),
    "restricted_walk": (5, "A person walks forward with restricted knee separation taking short cautious steps while keeping balance with their arms"),
    "restricted_run_stumble": (5, "A person attempts to run with restricted stride length takes several short hurried steps stumbles forward and regains balance without falling"),
    "restricted_crouch": (5, "A person with restricted stride length lowers into a cautious crouch takes two short steps and returns upright"),
    "restricted_crawl": (6, "A person with restricted knee separation lowers onto hands and knees crawls forward slowly with short controlled steps then stops"),
    "backpack_front_climb": (7, "A person wearing a backpack against the chest reaches upward with both hands steps onto a ledge pulls the torso upward plants a foot and carefully stands on the raised surface"),
    "search_unconscious_npc": (7, "A person kneels beside a figure lying on the ground reaches toward the figure's jacket pockets and equipment pouch examines them and returns to a balanced kneeling posture"),
    "wall_brace": (5, "A person walks toward a wall raises both palms to brace against it leans slightly forward then pushes away and steps back"),
    "stone_pickup_throw": (6, "A person crouches picks up a small stone with one hand rises turns the torso throws the stone forward and recovers balance"),
    "running_jump_land": (6, "A person takes a short running approach jumps forward lands on both feet with bent knees and recovers into a stable standing pose"),
}

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--clip", choices=CLIPS, action="append", help="Repeat to select multiple clips; default is zip_open")
    p.add_argument("--all", action="store_true")
    p.add_argument("--output", type=Path, default=Path("preview_outputs"))
    p.add_argument("--model", default="Kimodo-SOMA-RP-v1.2")
    p.add_argument("--steps", type=int, default=40)
    p.add_argument("--seed", type=int, default=42)
    p.add_argument("--candidates", type=int, choices=(1, 2, 3), default=1)
    p.add_argument("--run", action="store_true", help="Actually invoke the installed Kimodo model; otherwise print plan")
    args = p.parse_args()
    if args.steps < 1 or args.seed < 0:
        p.error("steps must be positive and seed nonnegative")
    if args.all and args.clip:
        p.error("choose --all or --clip")
    env = os.environ.copy()
    env["TEXT_ENCODER_DEVICE"] = "cpu"
    names = list(CLIPS) if args.all else list(dict.fromkeys(args.clip or ["zip_open"]))
    jobs = []
    for name in names:
        duration, prompt = CLIPS[name]
        for i in range(args.candidates):
            seed = args.seed + i
            folder = args.output.resolve() / name / f"seed_{seed}_steps_{args.steps}"
            stem = folder / "motion"
            cmd = [sys.executable, "-m", "kimodo.scripts.generate", prompt,
                   "--model", args.model, "--duration", str(duration), "--diffusion_steps", str(args.steps),
                   "--seed", str(seed), "--num_samples", "1", "--output", str(stem),
                   "--bvh", "--bvh_standard_tpose"]
            jobs.append((folder, stem, cmd))
    if not args.run:
        print(json.dumps([cmd for _, _, cmd in jobs], indent=2))
        return 0
    # Fail early rather than repeatedly launch a missing or incompatible CLI.
    check = subprocess.run([sys.executable, "-m", "kimodo.scripts.generate", "--help"], env=env,
                           capture_output=True, text=True)
    if check.returncode:
        print(check.stderr, file=sys.stderr)
        return check.returncode
    if not all(flag in check.stdout for flag in ("--bvh", "--bvh_standard_tpose", "--diffusion_steps")):
        print("Installed Kimodo CLI does not support required options.", file=sys.stderr)
        return 2
    for folder, stem, cmd in jobs:
        if folder.exists():
            print(f"Refusing to overwrite existing run: {folder}", file=sys.stderr)
            return 2
    for folder, stem, cmd in jobs:
        folder.mkdir(parents=True, exist_ok=False)
        (folder / "request.json").write_text(json.dumps({"command": cmd, "text_encoder_device": "cpu"}, indent=2), encoding="utf-8")
        with (folder / "generation.log").open("w", encoding="utf-8") as log:
            result = subprocess.run(cmd, env=env, stdout=log, stderr=subprocess.STDOUT)
        files = [stem.with_suffix(".npz"), stem.with_suffix(".bvh")]
        ok = result.returncode == 0 and all(f.is_file() and f.stat().st_size > 0 for f in files)
        (folder / "result.json").write_text(json.dumps({"returncode": result.returncode, "outputs_present": ok, "visual_acceptance": "not_reviewed"}, indent=2), encoding="utf-8")
        print(f"{folder}: {'generated, visual QA pending' if ok else 'failed; see generation.log'}")
        if not ok:
            return result.returncode or 1
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
