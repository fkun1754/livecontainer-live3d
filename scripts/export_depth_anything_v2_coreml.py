#!/usr/bin/env python3
"""
Export HuggingFace depth-anything/Depth-Anything-V2-Small-hf to CoreML FP16 mlprogram
at fixed 518x294 (16:9 widescreen, exact ViT patch14 multiples: 37x14 x 21x14),
targeting Apple Neural Engine (iOS 16+).
"""
import argparse
import os
import sys
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
import coremltools as ct
from transformers import AutoModelForDepthEstimation


class DepthAnythingV2CoreMLWrapper(nn.Module):
    def __init__(self, hf_model, height: int, width: int):
        super().__init__()
        self.model = hf_model
        self.register_buffer("mean", torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1))
        self.register_buffer("std", torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1))

        # Pre-interpolate DINOv2 positional embeddings to exact fixed (H, W) patch grid
        # so the CoreML graph has zero bicubic/dynamic-shape ops and runs 100% on ANE!
        emb = self.model.backbone.embeddings
        patch_size = self.model.config.backbone_config.patch_size
        gh = height // patch_size
        gw = width // patch_size
        with torch.no_grad():
            dummy_tokens = torch.zeros(1, 1 + gh * gw, emb.position_embeddings.shape[-1])
            fixed_pos = emb.interpolate_pos_encoding(dummy_tokens, height, width).detach().clone()
        self.register_buffer("_fixed_pos_emb", fixed_pos)
        emb._fixed_pos_emb = fixed_pos

        def _static_pos_enc(*args, **kwargs):
            return emb._fixed_pos_emb

        emb.interpolate_pos_encoding = _static_pos_enc

    def forward(self, image: torch.Tensor) -> torch.Tensor:
        # image: [1, 3, H, W] in [0, 1] RGB (scaled by CoreML ImageType scale=1/255)
        x = (image - self.mean) / self.std
        out = self.model(pixel_values=x)
        # predicted_depth: [1, H, W] -> [1, 1, H, W]
        return out.predicted_depth.unsqueeze(1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model-id", default="depth-anything/Depth-Anything-V2-Small-hf")
    ap.add_argument("--height", type=int, default=294)
    ap.add_argument("--width", type=int, default=518)
    ap.add_argument("--output", default="build/DepthAnythingV2Small.mlpackage")
    args = ap.parse_args()

    assert args.height % 14 == 0 and args.width % 14 == 0, "Height and width must be multiples of 14"
    print(f"Loading {args.model_id} for fixed resolution {args.width}x{args.height} ...")

    hf_model = AutoModelForDepthEstimation.from_pretrained(args.model_id)
    hf_model.eval()
    wrapper = DepthAnythingV2CoreMLWrapper(hf_model, args.height, args.width).eval()

    example_input = torch.rand(1, 3, args.height, args.width, dtype=torch.float32)
    with torch.no_grad():
        ref_out = wrapper(example_input)
        print(f"PyTorch output shape: {tuple(ref_out.shape)}, range: [{ref_out.min().item():.4f}, {ref_out.max().item():.4f}]")
        traced = torch.jit.trace(wrapper, example_input, strict=False)

    print("Converting to CoreML mlprogram (FP16, iOS 16+ ANE) ...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[
            ct.ImageType(
                name="image",
                shape=example_input.shape,
                scale=1.0 / 255.0,
                color_layout=ct.colorlayout.RGB,
            )
        ],
        outputs=[ct.TensorType(name="depth", dtype=np.float16)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS16,
    )

    mlmodel.short_description = f"Depth Anything V2-Small FP16 ({args.width}x{args.height}) for Live3D ANE"
    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    mlmodel.save(args.output)
    print(f"Saved {args.output} successfully!")


if __name__ == "__main__":
    main()
