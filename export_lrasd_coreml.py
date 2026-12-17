#!/usr/bin/env python3
"""
Exports MIT-licensed Junhua-Liao/LR-ASD (IJCV 2025, 94.45% mAP on AVA movies, 96.4% F1 on Columbia)
into an Apple Silicon Neural Engine CoreML package at:
    ~/Library/Caches/Mavlo/Models/LRASD.mlpackage

Mavlo automatically detects, compiles, and runs this model on the Apple Neural Engine
whenever Subtitles -> Position is set to "Speaker".
"""
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

def main():
    import torch
    import torch.nn as nn
    import coremltools as ct

    dest_dir = Path.home() / "Library" / "Caches" / "Mavlo" / "Models"
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest_pkg = dest_dir / "LRASD.mlpackage"
    dest_compiled = dest_dir / "LRASD.mlmodelc"

    work_dir = Path(tempfile.mkdtemp(prefix="mavlo_lrasd_"))
    try:
        repo_dir = work_dir / "LR-ASD"
        print("Cloning Junhua-Liao/LR-ASD (MIT License)...")
        subprocess.run(
            ["git", "clone", "--depth", "1", "https://github.com/Junhua-Liao/LR-ASD.git", str(repo_dir)],
            check=True,
        )

        sys.path.insert(0, str(repo_dir))
        from ASD import ASD

        weight_candidates = [
            repo_dir / "weight" / "finetuning_TalkSet.model",
            repo_dir / "weight" / "pretrain_AVA_CVPR.model",
            repo_dir / "weight" / "pretrain_AVA.model",
        ]
        weight_path = next((p for p in weight_candidates if p.exists()), None)
        if weight_path is None:
            raise FileNotFoundError(f"No pretrained LR-ASD weights found in {repo_dir / 'weight'}")

        print(f"Loading pretrained weights: {weight_path.name}")
        asd = ASD()
        asd.loadParameters(str(weight_path))
        asd.eval()
        asd.cpu()

        class LRASDCoreMLWrapper(nn.Module):
            def __init__(self, asd_module):
                super().__init__()
                self.model = asd_module.model
                self.fc = asd_module.lossAV.FC

            def forward(self, audio, visual):
                # audio:  [1, 100, 13] float32 (100 Hz 13-dim MFCC over 1.0 s)
                # visual: [1, 25, 112, 112] float32 (25 fps grayscale face crop 0..255)
                a_feat = self.model.forward_audio_frontend(audio)
                v_feat = self.model.forward_visual_frontend(visual)
                av_feat = self.model.forward_audio_visual_backend(a_feat, v_feat)
                logits = self.fc(av_feat)  # [T, 2]
                probs = torch.softmax(logits, dim=-1)[:, 1]  # [T] speaking probability
                return probs

        wrapper = LRASDCoreMLWrapper(asd).eval()
        dummy_audio = torch.zeros(1, 100, 13, dtype=torch.float32)
        dummy_visual = torch.zeros(1, 25, 112, 112, dtype=torch.float32)

        print("Tracing LR-ASD with TorchScript...")
        with torch.no_grad():
            traced = torch.jit.trace(wrapper, (dummy_audio, dummy_visual))

        print("Converting to Apple Neural Engine CoreML (.mlpackage)...")
        mlmodel = ct.convert(
            traced,
            inputs=[
                ct.TensorType(name="audio", shape=(1, 100, 13)),
                ct.TensorType(name="visual", shape=(1, 25, 112, 112)),
            ],
            outputs=[ct.TensorType(name="scores")],
            minimum_deployment_target=ct.target.macOS14,
            compute_precision=ct.precision.FLOAT16,
        )

        if dest_pkg.exists():
            shutil.rmtree(dest_pkg)
        if dest_compiled.exists():
            shutil.rmtree(dest_compiled)
        mlmodel.save(str(dest_pkg))
        print(f"\nSuccess! Installed CoreML LR-ASD model at:\n  {dest_pkg}")
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)

if __name__ == "__main__":
    main()